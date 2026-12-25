const std = @import("std");
const Allocator = std.mem.Allocator;
const Type = std.builtin.Type;
// Possible innerParse errors: BufferUnderrun, DuplicateField, InvalidCharacter, InvalidEnumTag, InvalidNumber, LengthMismatch, MissingField, OutOfMemory, Overflow, SyntaxError, UnexpectedEndOfInput, UnexpectedToken, UnknownField, ValueTooLong

const common = @import("../common.zig");
const Slice = common.Slice;

const errors = @import("error.zig");
pub const ValidationError = errors.ValidationError;
const reader = @import("../reader.zig");
const ParsedUrl = @import("../url.zig").Url;

pub fn Range(comptime T: type, min: T, max: T) type {
    if (min > max) {
        @compileLog(min, max);
        @compileError("range min > max");
    }

    return struct {
        pub const Raw = T;
        pub const problem = reader.rangeProblem(T, min, max);

        value: T,
        pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse(T, allocator, source, options);
            if (value < min or value > max) {
                return error.Overflow;
            }

            return .{ .value = value };
        }
    };
}

extern "C" fn validation_check_email(input: Slice(u8)) callconv(.c) bool;

pub const Email = struct {
    const T = []const u8;
    pub const Raw = T;
    pub const problem = .{ .type = "InvalidEmail", .message = "expected an email address" };

    value: T,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const value = try std.json.innerParse(T, allocator, source, options);
        if (!validation_check_email(Slice(u8).fromNative(value))) {
            return error.SyntaxError;
        }

        return .{ .value = value };
    }
};

pub const StringOptions = struct {
    /// Limits are in bytes, both are inclusive
    min: usize = 0,
    max: ?usize = null,
    /// Strips ASCII whitespace before the length is checked
    trim: bool = false,
};

/// `[:0]const u8`
pub fn String(comptime options: StringOptions) type {
    const T = [:0]const u8;

    if (options.max) |max| {
        if (options.min > max) @compileError("string length min > max");
    }

    return struct {
        pub const Raw = T;
        pub const problem = lengthProblem(options.min, options.max);

        value: T,
        pub fn jsonParse(allocator: Allocator, source: anytype, parse_options: std.json.ParseOptions) !@This() {
            const raw = try std.json.innerParse(T, allocator, source, parse_options);
            const value = if (options.trim) try trimmed(allocator, raw) else raw;
            if (value.len < options.min or value.len > options.max orelse std.math.maxInt(usize)) {
                return error.LengthMismatch;
            }

            return .{ .value = value };
        }
    };
}

fn trimmed(allocator: Allocator, text: [:0]const u8) Allocator.Error![:0]const u8 {
    const start = text[text.len - std.mem.trimStart(u8, text, &std.ascii.whitespace).len ..];
    const value = std.mem.trimEnd(u8, start, &std.ascii.whitespace);
    return if (value.len == start.len) start else allocator.dupeSentinel(u8, value, 0);
}

/// A missing limit is left out of the response
fn lengthProblem(comptime min: usize, comptime max: ?usize) LengthProblem(min, max) {
    const expected = "expected a string of ";
    const limit = max orelse return .{
        .message = std.fmt.comptimePrint(expected ++ "at least {d} bytes", .{min}),
        .minLength = min,
    };
    if (min == 0) return .{
        .message = std.fmt.comptimePrint(expected ++ "at most {d} bytes", .{limit}),
        .maxLength = limit,
    };

    return .{
        .message = if (min == limit)
            std.fmt.comptimePrint(expected ++ "exactly {d} bytes", .{min})
        else
            std.fmt.comptimePrint(expected ++ "{d} to {d} bytes", .{ min, limit }),
        .minLength = min,
        .maxLength = limit,
    };
}

fn LengthProblem(comptime min: usize, comptime max: ?usize) type {
    if (max == null) return struct { type: []const u8 = "InvalidLength", message: []const u8, minLength: usize };
    if (min == 0) return struct { type: []const u8 = "InvalidLength", message: []const u8, maxLength: usize };
    return struct { type: []const u8 = "InvalidLength", message: []const u8, minLength: usize, maxLength: usize };
}

/// `value` is the text, `url` has its parts
pub fn Url(comptime options: ParsedUrl.Options) type {
    const T = [:0]const u8;

    var schemes: []const u8 = "";
    for (options.schemes, 0..) |scheme, i| {
        schemes = schemes ++ (if (i == 0) "" else ", ") ++ "`" ++ scheme ++ "`";
    }
    const message = "expected an absolute URL with the scheme " ++ schemes ++ (if (options.login) "" else " and without a login");

    return struct {
        pub const Raw = T;
        pub const problem = .{
            .type = "InvalidUrl",
            .message = message,
            .schemes = options.schemes,
            .maxLength = options.max,
        };

        value: T,
        url: ParsedUrl,

        pub fn jsonParse(allocator: Allocator, source: anytype, parse_options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse(T, allocator, source, parse_options);
            const url = ParsedUrl.parse(value, options) catch return error.InvalidCharacter;
            return .{ .value = value, .url = url };
        }
    };
}

/// One of the listed numbers or strings. For names known at compile time use an enum.
pub fn OneOf(comptime T: type, comptime options: []const T) type {
    const is_string = T == []const u8;
    if (!is_string and @typeInfo(T) != .int) {
        @compileError("Expected an integer type or '[]const u8', got '" ++ @typeName(T) ++ "'");
    }

    // A list of `u8` would be written to JSON as a string
    const Shown = if (T == u8) u16 else T;
    const shown: [options.len]Shown = blk: {
        var list: [options.len]Shown = undefined;
        for (&list, options) |*item, option| item.* = option;
        break :blk list;
    };

    return struct {
        pub const Raw = T;
        pub const problem = .{
            .type = "InvalidOption",
            .message = optionsMessage(T, options),
            .options = @as([]const Shown, &shown),
        };

        value: T,
        pub fn jsonParse(allocator: Allocator, source: anytype, parse_options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse(T, allocator, source, parse_options);
            for (options) |option| {
                const matches = if (is_string) std.mem.eql(u8, option, value) else option == value;
                if (matches) return .{ .value = value };
            }

            return error.InvalidCharacter;
        }
    };
}

fn optionsMessage(comptime T: type, comptime options: []const T) []const u8 {
    var result: []const u8 = "expected one of ";
    for (options, 0..) |option, i| {
        const format = if (T == []const u8) "`{s}`" else "{d}";
        result = result ++ (if (i == 0) "" else ", ") ++ std.fmt.comptimePrint(format, .{option});
    }

    return result;
}

/// A value for which `isValid` returns `true`.
/// `Raw` is a simple type or another wrapper: then the wrapper goes first and `isValid` takes its `value`.
/// `description` is a struct with `type`, `message` and any other fields for the client.
pub fn Check(comptime RawT: type, comptime isValid: fn (Unwrapped(RawT)) bool, comptime description: anytype) type {
    if (!reader.hasJsonParse(RawT) and reader.Kind.expectedBy(RawT) == null) {
        @compileError("`Check` takes a simple type or a wrapper, got '" ++ @typeName(RawT) ++ "'. Lists are checked by `CheckItems`, structs by their own `check`");
    }

    return struct {
        pub const Raw = RawT;
        pub const problem = description;

        value: Unwrapped(RawT),
        pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const value = unwrap(try std.json.innerParse(RawT, allocator, source, options));
            return if (isValid(value)) .{ .value = value } else error.InvalidCharacter;
        }
    };
}

fn isWrapper(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "jsonParse") and @hasField(T, "value");
}

fn Unwrapped(comptime T: type) type {
    return if (isWrapper(T)) @FieldType(T, "value") else T;
}

fn unwrap(value: anytype) Unwrapped(@TypeOf(value)) {
    return if (comptime isWrapper(@TypeOf(value))) value.value else value;
}

/// Collects problems in `check` functions
pub const Problems = reader.Reader.Problems;

/// Calls `checkItem` for every item, paths in it are relative to the item.
/// `List` is the type of the list, for example `[]const u16`.
pub fn CheckItems(comptime List: type, comptime checkItem: fn (std.meta.Elem(List), *Problems) void) type {
    assertList(List);

    return struct {
        pub const WrappedJson = List;

        value: List,

        pub fn check(self: @This(), problems: *Problems) void {
            for (self.value, 0..) |item, i| problems.checkItem(i, item, checkItem);
        }
    };
}

/// A list of numbers, strings, enums or wrappers of them without repeats
pub fn Unique(comptime Item: type) type {
    const List = []const Item;
    assertList(List);

    return struct {
        pub const WrappedJson = List;

        value: List,

        pub fn check(self: @This(), problems: *Problems) void {
            var seen: KeySet(Item) = .empty;
            for (self.value, 0..) |item, i| {
                if (isRepeated(Item, &seen, problems, item)) problems.add(.{i}, duplicate);
            }
        }
    };
}

/// A list of structs with different values of `field`
pub fn UniqueBy(comptime Item: type, comptime field: std.meta.FieldEnum(Item)) type {
    const name = @tagName(field);
    const Key = @FieldType(Item, name);

    return struct {
        pub const WrappedJson = []const Item;

        value: []const Item,

        pub fn check(self: @This(), problems: *Problems) void {
            var seen: KeySet(Key) = .empty;
            for (self.value, 0..) |item, i| {
                if (isRepeated(Key, &seen, problems, @field(item, name))) problems.add(.{ i, name }, duplicate);
            }
        }
    };
}

const duplicate = .{ .type = "DuplicateValue", .message = "is repeated" };

fn assertList(comptime T: type) void {
    const is_list = @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice;
    if (!is_list or @typeInfo(T).pointer.child == u8) {
        @compileError("Expected a list, got '" ++ @typeName(T) ++ "'");
    }
}

// A client controls the length of a list, so items are not compared with each other
fn KeySet(comptime Item: type) type {
    const Key = Unwrapped(Item);
    if (Key == []const u8 or Key == [:0]const u8) return std.StringHashMapUnmanaged(void);

    return switch (@typeInfo(Key)) {
        .int, .@"enum" => std.AutoHashMapUnmanaged(Key, void),
        else => @compileError("Unable to find repeats of '" ++ @typeName(Item) ++ "'"),
    };
}

fn isRepeated(comptime Item: type, seen: *KeySet(Item), problems: *Problems, item: Item) bool {
    const entry = seen.getOrPut(problems.reader.arena, unwrap(item)) catch @panic("OOM");
    return entry.found_existing;
}
