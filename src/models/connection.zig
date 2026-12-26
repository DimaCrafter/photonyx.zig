const std = @import("std");

const Json = @import("../json.zig").Json;
const diag = @import("../diag.zig");
const Error = @import("../error.zig").Error;
const entity = @import("entity.zig");
const errors = @import("errors.zig");
const sql_impl = @import("sql.zig");

const common = @import("../common.zig");
const c_str = common.c_str;

extern "C" fn find_db_connection(id: c_str) ?*DatabaseConnection;
extern "C" fn db_connection_count(conn: *DatabaseConnection, model: *ModelHandle, query: *const Json, out: *u32) callconv(.c) u8;
extern "C" fn db_connection_exists(conn: *DatabaseConnection, model: *ModelHandle, query: *const Json, out: *bool) callconv(.c) u8;
extern "C" fn db_connection_begin(conn: *DatabaseConnection, out: **DatabaseConnection) callconv(.c) u8;
extern "C" fn db_transaction_commit(conn: *DatabaseConnection) callconv(.c) u8;
extern "C" fn db_transaction_deinit(conn: *DatabaseConnection) callconv(.c) void;
extern "C" fn model_attach(
    db: c_str,
    model: c_str,
    init: entity.InitFn(anyopaque),
    deinit: entity.DeinitFn(anyopaque),
    setters: [*]const entity.SetterFn,
    setters_len: usize,
) callconv(.c) ?*ModelHandle;

/// Model metadata built from `models_schema` by `model_attach`
pub const ModelHandle = opaque {
    /// `setters` go in the order of the model columns
    pub inline fn attach(
        db: c_str,
        model: c_str,
        comptime T: type,
        init: entity.InitFn(T),
        deinit: entity.DeinitFn(T),
        setters: []const entity.SetterFn,
    ) ?*ModelHandle {
        return model_attach(db, model, @ptrCast(init), @ptrCast(deinit), setters.ptr, setters.len);
    }
};

pub const DatabaseConnection = opaque {
    pub inline fn find(id: c_str) ?*DatabaseConnection {
        return find_db_connection(id);
    }

    /// For `conn()` and `begin()` of the generated groups
    pub fn require(comptime id: [:0]const u8) *DatabaseConnection {
        return find(id) orelse {
            diag.err("Use database `" ++ id ++ "`", Error.init(common.ra, "it is not connected", .{}));
            std.process.exit(0xFE);
        };
    }

    pub fn count(self: *DatabaseConnection, model: *ModelHandle, query: *const Json) errors.QueryError!u32 {
        var result: u32 = undefined;
        try errors.check(db_connection_count(self, model, query, &result));
        return result;
    }

    pub fn exists(self: *DatabaseConnection, model: *ModelHandle, query: *const Json) errors.QueryError!bool {
        var result: bool = undefined;
        try errors.check(db_connection_exists(self, model, query, &result));
        return result;
    }

    /// Rows of a query that models can not describe. `?` in `statement` is replaced with a value
    /// of `args`, a list fits into `IN (?)`. Fields of `Row` are filled by the names of columns.
    pub fn sql(self: *DatabaseConnection, arena: std.mem.Allocator, comptime Row: type, comptime statement: []const u8, args: anytype) sql_impl.SqlError![]Row {
        return sql_impl.query(self, arena, Row, statement, args);
    }

    pub fn begin(self: *DatabaseConnection) errors.QueryError!Transaction {
        var conn: *DatabaseConnection = undefined;
        try errors.check(db_connection_begin(self, &conn));
        return .{ .conn = conn };
    }
};

/// Queries belong to the transaction only if they are run on its `conn`:
///
///     var tx = try db.begin();
///     defer tx.deinit();
///     _ = try db.Item.in(tx.conn).update(.{ .id = .eq(id) }, .{ .status = .set(.sold) });
///     try tx.commit();
pub const Transaction = struct {
    conn: *DatabaseConnection,

    /// After `error.ConnectionLost` it is unknown whether the changes are saved
    pub fn commit(self: Transaction) errors.WriteError!void {
        try errors.checkWrite(db_transaction_commit(self.conn));
    }

    /// Rolls back if there was no `commit`
    pub fn deinit(self: Transaction) void {
        db_transaction_deinit(self.conn);
    }
};
