const std = @import("std");
const Allocator = std.mem.Allocator;

const Json = @import("./json.zig").Json;
const Error = @import("./error.zig").Error;

/// Reads a JSON tree into `T` and collects every problem with its path
pub const Reader = struct {
    /// Owns slices of the result, paths and problems
    arena: Allocator,
    problems: std.ArrayList(Problem) = .empty,

    pub const Problem = struct { path: []const u8, message: []const u8 };
    const ReadError = error{Invalid};

    pub fn read(self: *Reader, comptime T: type, json: *const Json, path: []const u8) ReadError!T {
        if (T == [:0]const u8) {
            const text = try self.read([]const u8, json, path);
            return self.arena.dupeSentinel(u8, text, 0) catch @panic("OOM");
        }

        if (T == []const u8) {
            return json.as(T) catch self.unexpected(path, json, "a string");
        }

        switch (@typeInfo(T)) {
            .bool => return json.as(T) catch self.unexpected(path, json, "a boolean"),
            .float => return json.as(T) catch self.unexpected(path, json, "a number"),
            .int => return json.as(T) catch |err| {
                const expected = std.fmt.comptimePrint("an integer from {d} to {d}", .{ std.math.minInt(T), std.math.maxInt(T) });
                if (err == error.InvalidNumber) {
                    return self.fail(path, "expected " ++ expected, .{});
                }

                return self.unexpected(path, json, expected);
            },
            .@"enum" => return json.as(T) catch |err| {
                const expected = comptime enumNames(T);
                if (err == error.InvalidEnumString) {
                    return self.fail(path, "expected " ++ expected, .{});
                }

                return self.unexpected(path, json, expected);
            },
            .optional => |optional| {
                if (json.kind() == .null) return null;
                return try self.read(optional.child, json, path);
            },
            .pointer => |ptr| {
                if (ptr.size == .slice and ptr.sentinel() == null) {
                    return self.readSlice(ptr.child, json, path);
                }
            },
            .@"struct" => {
                if (!@hasDecl(T, "jsonParse")) {
                    return self.readStruct(T, json, path);
                }
            },
            else => {},
        }

        @compileError("`p.config.load` can not read '" ++ @typeName(T) ++ "', use `p.config.parse`");
    }

    fn readSlice(self: *Reader, comptime T: type, json: *const Json, path: []const u8) ReadError![]const T {
        if (json.kind() != .array) {
            return self.unexpected(path, json, "an array");
        }

        const items = self.arena.alloc(T, json.len()) catch @panic("OOM");
        var valid = true;
        for (items, 0..) |*item, i| {
            const item_path = self.print("{s}[{d}]", .{ path, i });
            if (self.read(T, json.at(i).?, item_path)) |value| {
                item.* = value;
            } else |_| {
                valid = false;
            }
        }

        return if (valid) items else error.Invalid;
    }

    fn readStruct(self: *Reader, comptime T: type, json: *const Json, path: []const u8) ReadError!T {
        if (json.kind() != .object) {
            return self.unexpected(path, json, "an object");
        }

        const info = @typeInfo(T).@"struct";
        var result: T = undefined;
        var valid = true;

        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            const field_path = self.print("{s}.{s}", .{ path, name });
            if (json.get(name)) |value| {
                if (self.read(Field, value, field_path)) |field| {
                    @field(result, name) = field;
                } else |_| {
                    valid = false;
                }
            } else if (comptime attrs.defaultValue(Field)) |default| {
                @field(result, name) = default;
            } else {
                self.addProblem(field_path, "is required", .{});
                valid = false;
            }
        }

        return if (valid) result else error.Invalid;
    }

    /// Values are not shown: a config contains secrets
    fn unexpected(self: *Reader, path: []const u8, json: *const Json, comptime expected: []const u8) ReadError {
        const got = switch (json.kind()) {
            .null => "null",
            .bool => "a boolean",
            .number => "a number",
            .string => "a string",
            .array => "an array",
            .object => "an object",
        };

        return self.fail(path, "expected " ++ expected ++ ", got {s}", .{got});
    }

    fn fail(self: *Reader, path: []const u8, comptime format: []const u8, args: anytype) ReadError {
        self.addProblem(path, format, args);
        return error.Invalid;
    }

    pub fn addProblem(self: *Reader, path: []const u8, comptime format: []const u8, args: anytype) void {
        const problem: Problem = .{ .path = path, .message = self.print(format, args) };
        self.problems.append(self.arena, problem) catch @panic("OOM");
    }

    fn print(self: *Reader, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena, format, args) catch @panic("OOM");
    }

    pub fn intoError(self: *const Reader, allocator: Allocator) Error {
        const problems = self.problems.items;
        if (problems.len == 1) {
            return Error.init(allocator, "`{s}`: {s}", .{ problems[0].path, problems[0].message });
        }

        var result = Error.init(allocator, "{d} invalid values", .{problems.len});
        for (problems) |problem| {
            const line = std.fmt.allocPrint(allocator, "`{s}`: {s}", .{ problem.path, problem.message }) catch @panic("OOM");
            defer allocator.free(line);
            result = result.detail(line);
        }

        return result;
    }
};

fn enumNames(comptime T: type) []const u8 {
    var result: []const u8 = "one of ";
    for (@typeInfo(T).@"enum".field_names, 0..) |name, i| {
        result = result ++ (if (i == 0) "" else ", ") ++ "`" ++ name ++ "`";
    }

    return result;
}
