const common = @import("../common.zig");
const Slice = common.Slice;

const connection = @import("connection.zig");
const DatabaseConnection = connection.DatabaseConnection;
const ModelHandle = connection.ModelHandle;

const errors = @import("errors.zig");
const Column = @import("index.zig").Column;
const values_impl = @import("value.zig");
const FieldInput = values_impl.FieldInput;

extern "C" fn db_connection_insert(conn: *DatabaseConnection, model: *const ModelHandle, fields: *const Slice(FieldInput), id: *u64) callconv(.c) u8;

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
) errors.WriteError!InsertId(I, auto) {
    const field_names = @typeInfo(I).@"struct".field_names;

    var fields: [field_names.len]FieldInput = undefined;
    var len: usize = 0;

    inline for (field_names) |field_name| {
        const index = comptime values_impl.columnIndex(T, field_name);
        const value = @field(values, field_name);

        if (!(columns[index].db_default and isNull(value))) {
            fields[len] = .{ .index = index, .value = values_impl.columnValue(value, columns[index]) };
            len += 1;
        }
    }

    var id: u64 = 0;
    try errors.checkWrite(db_connection_insert(conn, model, &.fromNative(fields[0..len]), &id));

    if (auto) |name| {
        if (@field(values, name)) |given| {
            if (given != 0) return given;
        }

        return @intCast(id);
    }
}

fn isNull(value: anytype) bool {
    return @typeInfo(@TypeOf(value)) == .optional and value == null;
}
