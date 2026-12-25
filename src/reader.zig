const std = @import("std");
const Allocator = std.mem.Allocator;
const Scanner = std.json.Scanner;

/// Reads JSON text into `T` and collects every problem with its path.
/// Separate values are read by `std.json`, so types with `jsonParse` are supported.
pub const Reader = struct {
    /// Owns the result, paths and problems. The result may also point into the text.
    arena: Allocator,
    options: Options,
    text: []const u8,
    scanner: Scanner,
    /// Where the input of `scanner` starts in `text`
    base: usize = 0,
    /// Offset of the last value in `text`
    value_start: usize = 0,
    problems: std.ArrayList(Problem) = .empty,

    pub const Options = struct {
        ignore_unknown_fields: bool,
        /// Values must have the JSON type of the field. Otherwise the rules of `std.json` are used,
        /// they accept `"80"` as a number.
        strict_types: bool,
    };

    pub const Problem = struct {
        path: []const Segment,
        /// `null` if there is no value, e.g. for a missing field
        position: ?Position,
        message: []const u8,
        /// JSON object for a client: `type`, `path`, `message` and fields of the type
        json: []const u8,

        /// Path as text: `shop.items[0].name`
        pub fn writeLocation(self: Problem, writer: *std.Io.Writer) !void {
            for (self.path, 0..) |segment, i| switch (segment) {
                .key => |key| try writer.print("{s}{s}", .{ if (i == 0) "" else ".", key }),
                .index => |index| try writer.print("[{d}]", .{index}),
            };
        }
    };

    pub const Segment = union(enum) {
        key: []const u8,
        index: usize,

        pub fn jsonStringify(self: Segment, json: anytype) !void {
            switch (self) {
                .key => |key| try json.write(key),
                .index => |index| try json.print("\"{d}\"", .{index}),
            }
        }
    };

    /// Both numbers start from 1, the column is counted in bytes
    pub const Position = struct { line: usize, column: usize };

    /// A client controls the number of problems, so the response has to be limited
    pub const max_problems = 20;

    const ReadError = error{ Invalid, Syntax };

    const Path = struct {
        parent: ?*const Path = null,
        /// `null` for the root
        segment: ?Segment = null,
    };

    /// Collects problems of a value that is already read: `pub fn check(self: T, problems: *Problems) void`
    pub const Problems = struct {
        reader: *Reader,
        path: *const Path,
        offset: usize,
        is_empty: bool = true,

        /// `path` is a tuple of keys and indexes inside of the checked value, `.{}` is the value itself.
        /// `problem` is a struct with `type`, `message` and any other fields for the client.
        pub fn add(self: *Problems, path: anytype, problem: anytype) void {
            self.is_empty = false;

            var nodes: [path.len + 1]Path = undefined;
            nodes[0] = self.path.*;
            inline for (path, 1..) |segment, i| {
                nodes[i] = .{ .parent = &nodes[i - 1], .segment = self.segmentOf(segment) };
            }

            self.reader.addProblem(&nodes[path.len], self.offset, problem);
        }

        /// Calls `check` with problems of the item at `index`
        pub fn checkItem(self: *Problems, index: usize, item: anytype, comptime check: anytype) void {
            const item_path: Path = .{ .parent = self.path, .segment = .{ .index = index } };
            var problems: Problems = .{ .reader = self.reader, .path = &item_path, .offset = self.offset };
            check(item, &problems);
            self.is_empty = self.is_empty and problems.is_empty;
        }

        fn segmentOf(self: *Problems, value: anytype) Segment {
            return switch (@typeInfo(@TypeOf(value))) {
                .int, .comptime_int => .{ .index = value },
                else => .{ .key = self.reader.arena.dupe(u8, value) catch @panic("OOM") },
            };
        }
    };

    pub fn init(arena: Allocator, text: []const u8, options: Options) Reader {
        return .{ .arena = arena, .options = options, .text = text, .scanner = .initCompleteInput(arena, text) };
    }

    /// `problems` has at least one item after `error.Invalid`
    pub fn parse(self: *Reader, comptime T: type) error{Invalid}!T {
        return self.parseDocument(T, &.{}) catch |err| self.finish(err);
    }

    /// Reads only the value at `key_path`, keys are separated with `.`
    pub fn parseAt(self: *Reader, comptime T: type, key_path: []const u8) error{Invalid}!T {
        return self.parseSection(T, key_path) catch |err| self.finish(err);
    }

    fn finish(self: *Reader, err: ReadError) error{Invalid} {
        if (err == error.Syntax) {
            self.problems.clearRetainingCapacity();
            self.addSyntaxProblem();
        }

        return error.Invalid;
    }

    fn parseSection(self: *Reader, comptime T: type, key_path: []const u8) ReadError!T {
        var path: *const Path = &.{};
        var found = true;

        var keys = std.mem.splitScalar(u8, key_path, '.');
        while (keys.next()) |key| {
            const node = self.arena.create(Path) catch @panic("OOM");
            node.* = .{ .parent = path, .segment = .{ .key = key } };
            path = node;

            found = found and try self.enter(key, path);
        }

        if (found) return self.parseDocument(T, path);
        if (@typeInfo(T) == .optional) return null;

        self.addProblem(path, null, required);
        return error.Invalid;
    }

    /// Leaves only the value of `key` in the scanner, `false` if there is no such key
    fn enter(self: *Reader, key: []const u8, path: *const Path) ReadError!bool {
        if (try self.peek() != .object_begin) return false;
        _ = self.scanner.next() catch |err| return syntaxError(err);

        var value: ?[]const u8 = null;
        var value_base: usize = undefined;
        while (try self.peek() != .object_end) {
            const matches = std.mem.eql(u8, try self.readKey(), key);
            _ = try self.peekValue();
            if (matches and value != null) return self.skip(path, duplicate);

            const raw = try self.takeValue();
            if (matches) {
                value = raw;
                value_base = self.value_start;
            }
        }

        self.scanner = .initCompleteInput(self.arena, value orelse return false);
        self.base = value_base;
        return true;
    }

    fn parseDocument(self: *Reader, comptime T: type, path: *const Path) ReadError!T {
        const result = self.read(T, path);
        if (result) |_| {} else |err| {
            if (err == error.Syntax) return err;
        }

        const end = self.scanner.next() catch |err| return syntaxError(err);
        return if (end == .end_of_document) result else error.Syntax;
    }

    fn addSyntaxProblem(self: *Reader) void {
        if (std.mem.trim(u8, self.text, " \t\r\n").len == 0) {
            return self.addProblem(&.{}, null, .{ .type = "EmptyBody", .message = "request body is empty" });
        }

        const position = self.positionOf(self.base + self.scanner.cursor);
        self.addProblem(&.{}, null, .{
            .type = "InvalidJson",
            .message = self.print("invalid JSON at line {d}, column {d}", .{ position.line, position.column }),
            .line = position.line,
            .column = position.column,
        });
    }

    fn positionOf(self: *const Reader, offset: usize) Position {
        const before = self.text[0..offset];
        const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |index| index + 1 else 0;
        return .{ .line = std.mem.count(u8, before, "\n") + 1, .column = offset - line_start + 1 };
    }

    fn read(self: *Reader, comptime T: type, path: *const Path) ReadError!T {
        switch (@typeInfo(T)) {
            .optional => |optional| {
                if (try self.peek() != .null) return try self.read(optional.child, path);
                self.scanner.skipValue() catch |err| return syntaxError(err);
                return null;
            },
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.child != u8 and ptr.sentinel() == null) {
                    return self.readSlice(ptr.child, path);
                }
            },
            .@"struct" => |info| {
                if (!info.is_tuple and !@hasDecl(T, "jsonParse")) {
                    return self.readChecked(T, path);
                }
            },
            else => {},
        }

        return self.readValue(T, path);
    }

    fn readChecked(self: *Reader, comptime T: type, path: *const Path) ReadError!T {
        _ = try self.peekValue();
        const start = self.value_start;

        const value: T = if (@hasDecl(T, "WrappedJson"))
            .{ .value = try self.read(T.WrappedJson, path) }
        else
            try self.readStruct(T, path);

        if (@hasDecl(T, "check")) {
            var problems: Problems = .{ .reader = self, .path = path, .offset = start };
            value.check(&problems);
            if (!problems.is_empty) return error.Invalid;
        }

        return value;
    }

    fn readValue(self: *Reader, comptime T: type, path: *const Path) ReadError!T {
        comptime assertNoChecks(T, T);

        const kind: Kind = .of(try self.peekValue());
        const raw = try self.takeValue();

        if (self.options.strict_types) {
            if (comptime Kind.expectedBy(RawType(T))) |expected| {
                if (!expected.accepts(kind)) return self.unexpected(path, expected, kind);
            }
        }

        return std.json.parseFromSliceLeaky(T, self.arena, raw, self.parseOptions()) catch |err| {
            if (err == error.OutOfMemory) @panic("OOM");

            return self.failValue(T, path, raw, kind, err);
        };
    }

    fn parseOptions(self: *const Reader) std.json.ParseOptions {
        return .{ .ignore_unknown_fields = self.options.ignore_unknown_fields };
    }

    fn failValue(self: *Reader, comptime T: type, path: *const Path, raw: []const u8, got: Kind, err: anyerror) ReadError {
        if (comptime hasJsonParse(T)) {
            if (@hasDecl(T, "Raw")) {
                if (std.json.parseFromSliceLeaky(T.Raw, self.arena, raw, self.parseOptions())) |_| {} else |raw_err| {
                    if (comptime hasJsonParse(T.Raw)) return self.failValue(T.Raw, path, raw, got, raw_err);
                    if (isWrongType(T.Raw, raw_err)) return self.unexpected(path, comptime Kind.expectedBy(T.Raw).?, got);
                }
            }

            if (@hasDecl(T, "problem")) return self.fail(path, T.problem);
        } else if (comptime Kind.expectedBy(T)) |expected| {
            if (isWrongType(T, err)) return self.unexpected(path, expected, got);

            switch (@typeInfo(T)) {
                .int => return self.fail(path, comptime rangeProblem(T, std.math.minInt(T), std.math.maxInt(T))),
                .@"enum" => |info| return self.fail(path, .{
                    .type = "InvalidOption",
                    .message = comptime "expected " ++ enumNames(T),
                    .options = info.field_names,
                }),
                else => {},
            }
        }

        return self.fail(path, .{ .type = "InvalidValue", .message = self.print("is invalid: {t}", .{err}) });
    }

    fn readSlice(self: *Reader, comptime T: type, path: *const Path) ReadError![]T {
        try self.begin(.array_begin, path, .array);

        var items: std.ArrayList(T) = .empty;
        var valid = true;
        var index: usize = 0;
        while (try self.peek() != .array_end) : (index += 1) {
            const item_path: Path = .{
                .parent = path,
                .segment = .{ .index = index },
            };

            if (self.read(T, &item_path)) |item| {
                items.append(self.arena, item) catch @panic("OOM");
            } else |err| {
                if (err == error.Syntax) return err;
                valid = false;
            }
        }

        _ = self.scanner.next() catch |err| return syntaxError(err);
        return if (valid) items.items else error.Invalid;
    }

    fn readStruct(self: *Reader, comptime T: type, path: *const Path) ReadError!T {
        try self.begin(.object_begin, path, .object);

        const info = @typeInfo(T).@"struct";
        var result: T = undefined;
        var seen: [info.field_names.len]bool = @splat(false);
        var valid = true;

        while (try self.peek() != .object_end) {
            const key = try self.readKey();
            const field_path: Path = .{
                .parent = path,
                .segment = .{ .key = key },
            };

            self.readField(T, &result, &seen, key, &field_path) catch |err| {
                if (err == error.Syntax) return err;
                valid = false;
            };
        }

        _ = self.scanner.next() catch |err| return syntaxError(err);

        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, i| {
            if (!seen[i]) {
                if (comptime attrs.defaultValue(Field)) |default| {
                    @field(result, name) = default;
                } else {
                    self.addProblem(&.{ .parent = path, .segment = .{ .key = name } }, null, required);
                    valid = false;
                }
            }
        }

        return if (valid) result else error.Invalid;
    }

    fn readField(self: *Reader, comptime T: type, result: *T, seen: []bool, key: []const u8, path: *const Path) ReadError!void {
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
            if (std.mem.eql(u8, name, key)) {
                if (seen[i]) return self.skip(path, duplicate);

                seen[i] = true;
                @field(result, name) = try self.read(Field, path);
                return;
            }
        }

        if (self.options.ignore_unknown_fields) {
            _ = try self.peekValue();
            _ = try self.takeValue();
            return;
        }

        return self.skip(path, .{ .type = "UnknownField", .message = "is unknown" });
    }

    fn readKey(self: *Reader) ReadError![]const u8 {
        const token = self.scanner.nextAlloc(self.arena, .alloc_if_needed) catch |err| return syntaxError(err);
        return switch (token) {
            .string, .allocated_string => |key| key,
            else => error.Syntax,
        };
    }

    fn begin(self: *Reader, token: std.json.TokenType, path: *const Path, expected: Kind) ReadError!void {
        const kind = try self.peekValue();
        if (kind != token) {
            _ = try self.takeValue();
            return self.unexpected(path, expected, .of(kind));
        }

        _ = self.scanner.next() catch |err| return syntaxError(err);
    }

    fn peek(self: *Reader) ReadError!std.json.TokenType {
        return self.scanner.peekNextTokenType() catch |err| syntaxError(err);
    }

    /// Moves the scanner to the value
    fn peekValue(self: *Reader) ReadError!std.json.TokenType {
        const token = try self.peek();
        self.value_start = self.base + self.scanner.cursor;
        return token;
    }

    /// Text of the whole value, must follow `peekValue`
    fn takeValue(self: *Reader) ReadError![]const u8 {
        const start = self.scanner.cursor;
        self.scanner.skipValue() catch |err| return syntaxError(err);
        return self.scanner.input[start..self.scanner.cursor];
    }

    fn skip(self: *Reader, path: *const Path, problem: anytype) ReadError {
        _ = try self.peekValue();
        _ = try self.takeValue();
        return self.fail(path, problem);
    }

    fn unexpected(self: *Reader, path: *const Path, expected: Kind, got: Kind) ReadError {
        return self.fail(path, .{
            .type = "InvalidType",
            .message = self.print("expected {s}, got {s}", .{ expected.withArticle(), got.withArticle() }),
            .expected = expected,
            .got = got,
        });
    }

    fn fail(self: *Reader, path: *const Path, problem: anytype) ReadError {
        self.addProblem(path, self.value_start, problem);
        return error.Invalid;
    }

    /// `problem` is a struct with `type`, `message` and any other fields for the client
    fn addProblem(self: *Reader, path: *const Path, offset: ?usize, problem: anytype) void {
        if (self.problems.items.len == max_problems) return;

        var segments: std.ArrayList(Segment) = .empty;
        var current: ?*const Path = path;
        while (current) |node| : (current = node.parent) {
            segments.append(self.arena, node.segment orelse break) catch @panic("OOM");
        }
        std.mem.reverse(Segment, segments.items);

        self.problems.append(self.arena, .{
            .path = segments.items,
            .position = if (offset) |value| self.positionOf(value) else null,
            .message = self.arena.dupe(u8, problem.message) catch @panic("OOM"),
            .json = self.dump(segments.items, problem),
        }) catch @panic("OOM");
    }

    fn dump(self: *Reader, path: []const Segment, problem: anytype) []const u8 {
        if (@hasField(@TypeOf(problem), "path")) @compileError("`path` of a problem is set by the validator");

        var out: std.Io.Writer.Allocating = .init(self.arena);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        writeProblem(&json, path, problem) catch @panic("OOM");
        return out.written();
    }

    fn writeProblem(json: *std.json.Stringify, path: []const Segment, problem: anytype) !void {
        try json.beginObject();
        try json.objectField("type");
        try json.write(problem.type);
        try json.objectField("path");
        try json.write(path);

        inline for (@typeInfo(@TypeOf(problem)).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "type")) {
                try json.objectField(name);
                try json.write(@field(problem, name));
            }
        }

        try json.endObject();
    }

    fn print(self: *Reader, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena, format, args) catch @panic("OOM");
    }
};

const required = .{ .type = "Required", .message = "is required" };
const duplicate = .{ .type = "DuplicateField", .message = "is duplicated" };

fn syntaxError(err: anyerror) error{Syntax} {
    if (err == error.OutOfMemory) @panic("OOM");
    return error.Syntax;
}

/// JSON type names for the client
pub const Kind = enum {
    null,
    boolean,
    integer,
    number,
    string,
    array,
    object,

    fn of(token: std.json.TokenType) Kind {
        return switch (token) {
            .null => .null,
            .true, .false => .boolean,
            .number => .number,
            .string => .string,
            .array_begin => .array,
            .object_begin => .object,
            .array_end, .object_end, .end_of_document => unreachable,
        };
    }

    pub fn expectedBy(comptime T: type) ?Kind {
        return switch (@typeInfo(T)) {
            .bool => .boolean,
            .int => .integer,
            .float => .number,
            .@"enum" => .string,
            .pointer => |ptr| if (ptr.size == .slice and ptr.child == u8) .string else null,
            else => null,
        };
    }

    fn accepts(self: Kind, got: Kind) bool {
        return self == got or self == .integer and got == .number;
    }

    fn withArticle(self: Kind) []const u8 {
        return switch (self) {
            .null => "null",
            .boolean => "a boolean",
            .integer => "an integer",
            .number => "a number",
            .string => "a string",
            .array => "an array",
            .object => "an object",
        };
    }
};

/// Tells a value of another type from a value that is only not allowed
fn isWrongType(comptime T: type, err: anyerror) bool {
    return switch (@typeInfo(T)) {
        .int => err != error.Overflow,
        .@"enum" => err == error.UnexpectedToken,
        else => comptime Kind.expectedBy(T) != null,
    };
}

fn RawType(comptime T: type) type {
    if (!hasJsonParse(T)) return T;
    return if (@hasDecl(T, "Raw")) RawType(T.Raw) else void;
}

/// `std.json` reads the whole `T` and would silently skip checks inside of it
fn assertNoChecks(comptime Root: type, comptime T: type) void {
    if (hasJsonParse(T)) return;

    switch (@typeInfo(T)) {
        .optional => |optional| assertNoChecks(Root, optional.child),
        .array => |array| assertNoChecks(Root, array.child),
        .@"union" => |info| for (info.field_types) |Field| assertNoChecks(Root, Field),
        .@"struct" => |info| {
            if (@hasDecl(T, "check") or @hasDecl(T, "WrappedJson")) {
                @compileError("'" ++ @typeName(T) ++ "' can not be checked inside of '" ++ @typeName(Root) ++ "', use a struct or a slice");
            }
            for (info.field_types) |Field| assertNoChecks(Root, Field);
        },
        else => {},
    }
}

pub fn hasJsonParse(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "jsonParse"),
        else => false,
    };
}

pub fn RangeProblem(comptime T: type) type {
    return struct { type: []const u8 = "OutOfRange", message: []const u8, min: T, max: T };
}

pub fn rangeProblem(comptime T: type, comptime min: T, comptime max: T) RangeProblem(T) {
    const noun = if (@typeInfo(T) == .int) "an integer" else "a number";
    return .{
        .message = std.fmt.comptimePrint("expected {s} from {d} to {d}", .{ noun, min, max }),
        .min = min,
        .max = max,
    };
}

fn enumNames(comptime T: type) []const u8 {
    var result: []const u8 = "one of ";
    for (@typeInfo(T).@"enum".field_names, 0..) |name, i| {
        result = result ++ (if (i == 0) "" else ", ") ++ "`" ++ name ++ "`";
    }

    return result;
}
