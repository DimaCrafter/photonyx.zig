const std = @import("std");

const common = @import("../common.zig");
const Slice = common.Slice;
const Time = @import("../time.zig").Time;
const Column = @import("index.zig").Column;

/// `FieldValue` in photonyx/bindings, the order of kinds must match
pub const FieldValue = extern struct {
    kind: Kind,
    data: Data = .{ .int = 0 },

    pub const Kind = enum(u8) { null, now, int, uint, float, bool, str, datetime };

    pub const Data = extern union {
        int: i64,
        uint: u64,
        float: f64,
        bool: bool,
        str: Slice(u8),
        datetime: i64,
    };

    pub fn from(value: anytype) FieldValue {
        const V = @TypeOf(value);
        if (V == Time) {
            if (value.micros == Time.db_now.micros) return .{ .kind = .now };
            return .{ .kind = .datetime, .data = .{ .datetime = value.micros } };
        }

        switch (@typeInfo(V)) {
            .null => return .{ .kind = .null },
            .optional => return if (value) |inner| from(inner) else .{ .kind = .null },
            .@"enum", .enum_literal => return from(@as([]const u8, @tagName(value))),
            .int => |int_meta| {
                if (int_meta.signedness == .signed) return .{ .kind = .int, .data = .{ .int = value } };
                return .{ .kind = .uint, .data = .{ .uint = value } };
            },
            .comptime_int => {
                if (value < 0) return .{ .kind = .int, .data = .{ .int = value } };
                return .{ .kind = .uint, .data = .{ .uint = value } };
            },
            .float, .comptime_float => return .{ .kind = .float, .data = .{ .float = value } },
            .bool => return .{ .kind = .bool, .data = .{ .bool = value } },
            .pointer => if (comptime isString(V)) return .{ .kind = .str, .data = .{ .str = .fromNative(value) } },
            else => {},
        }

        @compileError("Unsupported database value type: " ++ @typeName(V));
    }
};

pub fn isString(comptime V: type) bool {
    const pointer = switch (@typeInfo(V)) {
        .pointer => |pointer| pointer,
        else => return false,
    };

    return switch (pointer.size) {
        .slice => pointer.child == u8,
        .one => @typeInfo(pointer.child) == .array and @typeInfo(pointer.child).array.child == u8,
        else => false,
    };
}

pub const FieldInput = extern struct {
    index: u32,
    value: FieldValue,
};

pub fn columnValue(value: anytype, comptime column: Column) FieldValue {
    switch (@typeInfo(@TypeOf(value))) {
        .optional => return if (value) |inner| columnValue(inner, column) else .{ .kind = .null },
        .@"enum" => {
            const ordinal = @backingInt(value);
            if (column.enum_int) |ints| return .from(ints[ordinal]);
            if (column.enum_db) |names| return .from(names[ordinal]);
        },
        else => {},
    }

    return .from(value);
}

pub fn columnIndex(comptime T: type, comptime name: []const u8) u32 {
    for (@typeInfo(T).@"struct".field_names, 0..) |field_name, i| {
        if (std.mem.eql(u8, field_name, name)) return i;
    }

    @compileError("No field " ++ name ++ " in " ++ @typeName(T));
}
