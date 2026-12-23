const std = @import("std");

const common = @import("../common.zig");
const Slice = common.Slice;

const datetime = @import("../datetime.zig");
const DateTime = datetime.DateTime;

const connection = @import("connection.zig");
const DatabaseConnection = connection.DatabaseConnection;
const ModelHandle = connection.ModelHandle;

const Column = @import("index.zig").Column;

extern "C" fn db_connection_insert(conn: *DatabaseConnection, model: *const ModelHandle, fields: *const Slice(FieldInput), id: *u64) callconv(.c) u8;
extern "C" fn datetime_to_micros(value: *const DateTime) callconv(.c) i64;

pub const InsertError = error{
    /// A primary or unique key already has this value
    Duplicate,
    /// A linked row does not exist
    ForeignKey,
    /// Any other error, the reason is logged by photonyx
    QueryFailed,
};

/// `FieldValue` in photonyx/bindings, the order of kinds must match
const FieldValue = extern struct {
    kind: Kind,
    data: Data = .{ .int = 0 },

    const Kind = enum(u8) { null, now, int, uint, float, bool, str, datetime };

    const Data = extern union {
        int: i64,
        uint: u64,
        float: f64,
        bool: bool,
        str: Slice(u8),
        datetime: i64,
    };
};

const FieldInput = extern struct {
    index: u32,
    value: FieldValue,
};

/// Return type of `insert`: type of the `auto` field or `void`
pub fn InsertId(comptime I: type, comptime auto: ?[]const u8) type {
    const name = auto orelse return void;
    return @typeInfo(@FieldType(I, name)).optional.child;
}

pub fn insert(
    comptime T: type,
    comptime I: type,
    comptime columns: []const Column,
    comptime auto: ?[]const u8,
    conn: *DatabaseConnection,
    model: *ModelHandle,
    values: I,
) InsertError!InsertId(I, auto) {
    const field_names = @typeInfo(I).@"struct".field_names;

    var fields: [field_names.len]FieldInput = undefined;
    var len: usize = 0;

    inline for (field_names) |field_name| {
        const index = comptime columnIndex(T, field_name);
        const value = @field(values, field_name);

        if (!(columns[index].db_default and isNull(value))) {
            fields[len] = .{ .index = index, .value = fieldValue(@TypeOf(value), value, columns[index]) };
            len += 1;
        }
    }

    var id: u64 = 0;
    switch (db_connection_insert(conn, model, &Slice(FieldInput).fromNative(fields[0..len]), &id)) {
        0 => {},
        1 => return error.Duplicate,
        2 => return error.ForeignKey,
        else => return error.QueryFailed,
    }

    if (auto) |name| {
        if (@field(values, name)) |given| {
            if (given != 0) return given;
        }

        return @intCast(id);
    }
}

fn columnIndex(comptime T: type, comptime name: []const u8) u32 {
    for (@typeInfo(T).@"struct".field_names, 0..) |field_name, i| {
        if (std.mem.eql(u8, field_name, name)) return i;
    }

    @compileError("No field " ++ name ++ " in " ++ @typeName(T));
}

fn isNull(value: anytype) bool {
    return @typeInfo(@TypeOf(value)) == .optional and value == null;
}

fn fieldValue(comptime V: type, value: V, comptime column: Column) FieldValue {
    switch (V) {
        []const u8 => return .{ .kind = .str, .data = .{ .str = .fromNative(value) } },
        *DateTime => {
            if (value == datetime.current_date) return .{ .kind = .now };
            return .{ .kind = .datetime, .data = .{ .datetime = datetime_to_micros(value) } };
        },
        else => {},
    }

    switch (@typeInfo(V)) {
        .optional => |optional_meta| {
            const inner = value orelse return .{ .kind = .null };
            return fieldValue(optional_meta.child, inner, column);
        },
        .@"enum" => {
            const ordinal = @backingInt(value);
            if (column.enum_int) |ints| {
                return .{ .kind = .int, .data = .{ .int = ints[ordinal] } };
            }

            const name = if (column.enum_db) |names| names[ordinal] else @tagName(value);
            return .{ .kind = .str, .data = .{ .str = .fromNative(name) } };
        },
        .int => |int_meta| {
            if (int_meta.signedness == .signed) {
                return .{ .kind = .int, .data = .{ .int = value } };
            }

            return .{ .kind = .uint, .data = .{ .uint = value } };
        },
        .float => return .{ .kind = .float, .data = .{ .float = value } },
        .bool => return .{ .kind = .bool, .data = .{ .bool = value } },
        else => @compileError("Unsupported model field type: " ++ @typeName(V)),
    }
}
