const common = @import("../common.zig");
const Slice = common.Slice;
const Json = @import("../json.zig").Json;

const connection = @import("connection.zig");
const DatabaseConnection = connection.DatabaseConnection;
const ModelHandle = connection.ModelHandle;

const errors = @import("errors.zig");
const Column = @import("index.zig").Column;
const values_impl = @import("value.zig");
const FieldInput = values_impl.FieldInput;

extern "C" fn db_connection_update(conn: *DatabaseConnection, model: *const ModelHandle, fields: *const Slice(FieldInput), conditions: *const Json, count: *u64) callconv(.c) u8;
extern "C" fn db_connection_delete(conn: *DatabaseConnection, model: *const ModelHandle, conditions: *const Json, count: *u64) callconv(.c) u8;

/// New value of a field, a decl literal: `.{ .status = .set(.draft), .note = .set(null) }`
pub fn Set(comptime T: type) type {
    return struct {
        value: T,

        pub fn set(value: T) @This() {
            return .{ .value = value };
        }
    };
}

pub fn update(
    comptime T: type,
    comptime U: type,
    comptime columns: []const Column,
    conn: *DatabaseConnection,
    model: *ModelHandle,
    conditions: *const Json,
    values: U,
) errors.WriteError!u64 {
    var buffer: [@typeInfo(U).@"struct".field_names.len]FieldInput = undefined;
    const fields = changedFields(T, U, columns, values, &buffer);

    var count: u64 = 0;
    try errors.checkWrite(db_connection_update(conn, model, &.fromNative(fields), conditions, &count));
    return count;
}

pub fn changedFields(
    comptime T: type,
    comptime U: type,
    comptime columns: []const Column,
    values: U,
    buffer: *[@typeInfo(U).@"struct".field_names.len]FieldInput,
) []FieldInput {
    const field_names = @typeInfo(U).@"struct".field_names;
    var len: usize = 0;

    inline for (field_names) |field_name| {
        if (@field(values, field_name)) |change| {
            const index = comptime values_impl.columnIndex(T, field_name);
            buffer[len] = .{ .index = index, .value = values_impl.columnValue(change.value, columns[index]) };
            len += 1;
        }
    }

    return buffer[0..len];
}

pub fn delete(conn: *DatabaseConnection, model: *ModelHandle, conditions: *const Json) errors.WriteError!u64 {
    var count: u64 = 0;
    try errors.checkWrite(db_connection_delete(conn, model, conditions, &count));
    return count;
}
