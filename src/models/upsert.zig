const common = @import("../common.zig");
const Slice = common.Slice;
const Time = @import("../time.zig").Time;

const connection = @import("connection.zig");
const DatabaseConnection = connection.DatabaseConnection;
const ModelHandle = connection.ModelHandle;

const errors = @import("errors.zig");
const Column = @import("index.zig").Column;
const changedFields = @import("update.zig").changedFields;
const values_impl = @import("value.zig");
const FieldInput = values_impl.FieldInput;

extern "C" fn db_connection_upsert(conn: *DatabaseConnection, model: *const ModelHandle, key: *const Slice(FieldInput), changes: *const Slice(FieldInput)) callconv(.c) u8;

/// `K` is a union of unique keys: a value for one field, a struct for several
pub fn upsert(
    comptime T: type,
    comptime K: type,
    comptime U: type,
    comptime columns: []const Column,
    conn: *DatabaseConnection,
    model: *ModelHandle,
    key: K,
    changes: U,
) errors.WriteError!void {
    if (K == void) @compileError("`upsert` needs a primary key or a unique index, " ++ @typeName(T) ++ " has none");

    var buffer: [@typeInfo(U).@"struct".field_names.len]FieldInput = undefined;
    const changed = changedFields(T, U, columns, changes, &buffer);

    switch (key) {
        inline else => |value, tag| {
            const fields = keyFields(T, columns, @tagName(tag), value);
            try errors.checkWrite(db_connection_upsert(conn, model, &.fromNative(&fields), &.fromNative(changed)));
        },
    }
}

fn keyFields(comptime T: type, comptime columns: []const Column, comptime name: []const u8, value: anytype) [keyLen(@TypeOf(value))]FieldInput {
    if (comptime !isComposite(@TypeOf(value))) return .{keyField(T, columns, name, value)};

    const names = @typeInfo(@TypeOf(value)).@"struct".field_names;
    var fields: [names.len]FieldInput = undefined;
    inline for (names, &fields) |field_name, *field| {
        field.* = keyField(T, columns, field_name, @field(value, field_name));
    }

    return fields;
}

fn keyField(comptime T: type, comptime columns: []const Column, comptime name: []const u8, value: anytype) FieldInput {
    const index = comptime values_impl.columnIndex(T, name);
    return .{ .index = index, .value = values_impl.columnValue(value, columns[index]) };
}

fn keyLen(comptime V: type) usize {
    return if (isComposite(V)) @typeInfo(V).@"struct".field_names.len else 1;
}

fn isComposite(comptime V: type) bool {
    return @typeInfo(V) == .@"struct" and V != Time;
}
