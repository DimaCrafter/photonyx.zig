const std = @import("std");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

pub const Pair = struct { name: []const u8, value: []const u8 };

/// Makes a JSON object for `Reader` from the parameters that `T` has.
/// Numbers stay strings, `Reader` accepts them.
pub fn toJson(comptime T: type, arena: Allocator, pairs: []const Pair) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    // Writing to memory has no other errors
    writeObject(T, &json, pairs) catch return error.OutOfMemory;
    return out.written();
}

fn writeObject(comptime T: type, json: *Stringify, pairs: []const Pair) !void {
    if (@typeInfo(T) != .@"struct") {
        @compileError("Query parameters must be described by a struct, got '" ++ @typeName(T) ++ "'");
    }

    const info = @typeInfo(T).@"struct";
    try json.beginObject();
    inline for (info.field_names, info.field_types) |name, Field| {
        try writeField(Field, name, json, pairs);
    }
    try json.endObject();
}

fn writeField(comptime Field: type, comptime name: []const u8, json: *Stringify, pairs: []const Pair) !void {
    const Value = RawType(Field);
    const Item = ItemOf(Value);
    comptime checkScalar(name, Item orelse Value);

    var is_open = false;
    for (pairs) |pair| {
        if (!std.mem.eql(u8, pair.name, name)) continue;

        // A repeated key is reported by `Reader` as a duplicate
        if (Item == null or !is_open) try json.objectField(name);
        if (Item != null and !is_open) try json.beginArray();
        is_open = true;

        try writeScalar(Item orelse Value, json, pair.value);
    }

    if (Item != null and is_open) try json.endArray();
}

fn writeScalar(comptime T: type, json: *Stringify, value: []const u8) !void {
    if (T == bool) {
        if (std.mem.eql(u8, value, "true")) return json.write(true);
        if (std.mem.eql(u8, value, "false")) return json.write(false);
    }

    try json.write(value);
}

/// Type of the JSON value that `T` is read from
fn RawType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |optional| RawType(optional.child),
        .@"struct", .@"union", .@"enum" => {
            if (@hasDecl(T, "WrappedJson")) return RawType(T.WrappedJson);
            return if (@hasDecl(T, "jsonParse") and @hasDecl(T, "Raw")) RawType(T.Raw) else T;
        },
        else => T,
    };
}

/// `null` if `T` is not a list
fn ItemOf(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) RawType(ptr.child) else null,
        else => null,
    };
}

fn checkScalar(comptime name: []const u8, comptime T: type) void {
    const supported = switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => true,
        .pointer => |ptr| ptr.size == .slice and ptr.child == u8,
        .@"struct", .@"union" => @hasDecl(T, "jsonParse"),
        else => false,
    };

    if (!supported) {
        @compileError("Query parameter `" ++ name ++ "` can not have the type '" ++ @typeName(T) ++ "'");
    }
}
