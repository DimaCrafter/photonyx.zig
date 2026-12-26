const std = @import("std");
const Allocator = std.mem.Allocator;

const Json = @import("../json.zig").Json;
const HttpContext = @import("../entity.zig").HttpContext;
const connection = @import("connection.zig");
const DatabaseConnection = connection.DatabaseConnection;
const ModelHandle = connection.ModelHandle;

const errors = @import("errors.zig");
const QueryError = errors.QueryError;
const rows_impl = @import("rows.zig");

const common = @import("../common.zig");
const EntityList = common.EntityList;
const AnyEntityList = common.AnyEntityList;

extern "C" fn db_connection_new_query(conn: *const DatabaseConnection, model: *const ModelHandle) callconv(.c) *anyopaque;
extern "C" fn query_builder_select(query: *anyopaque, projection: *const []const []const u8) callconv(.c) void;
extern "C" fn query_builder_where(query: *anyopaque, conditions: *const Json) callconv(.c) void;
extern "C" fn query_builder_limit(query: *anyopaque, offset: u32, length: u32) callconv(.c) void;
extern "C" fn query_builder_debug(query: *anyopaque) callconv(.c) void;
extern "C" fn query_builder_deinit(query: *anyopaque) callconv(.c) void;
extern "C" fn query_builder_order_by(query: *anyopaque, column: *const common.Slice(u8), descending: bool) callconv(.c) bool;
extern "C" fn query_builder_for_update(query: *anyopaque) callconv(.c) bool;
extern "C" fn db_connection_exec_first(conn: *const DatabaseConnection, model: *const ModelHandle, query: *anyopaque, out: *?*anyopaque) callconv(.c) u8;
extern "C" fn db_connection_exec_all(conn: *const DatabaseConnection, model: *const ModelHandle, query: *anyopaque, out: **AnyEntityList) callconv(.c) u8;

/// `.desc(.created_at)` in `orderBy`
pub fn Order(comptime F: type) type {
    return struct {
        field: F,
        descending: bool,

        pub fn asc(field: F) @This() {
            return .{ .field = field, .descending = false };
        }

        pub fn desc(field: F) @This() {
            return .{ .field = field, .descending = true };
        }
    };
}

pub fn Query(comptime T: type, comptime W: type, comptime F: type) type {
    return struct {
        ptr: *anyopaque,
        conn: *DatabaseConnection,
        model: *ModelHandle,
        /// Convert `W` to conditions JSON
        conditions_json: *const fn (W) *Json,
        /// Column names by `F` ordinal
        column_names: []const []const u8,
        /// The driver does not support a part of the query
        is_broken: bool = false,

        const Self = @This();

        pub fn init(
            conn: *DatabaseConnection,
            model: *ModelHandle,
            conditions_json: *const fn (W) *Json,
            column_names: []const []const u8,
        ) Self {
            return .{
                .ptr = db_connection_new_query(conn, model),
                .conn = conn,
                .model = model,
                .conditions_json = conditions_json,
                .column_names = column_names,
            };
        }

        /// Unselected fields get their default values. Repeated calls add fields.
        pub fn select(self: Self, fields: []const F) Self {
            for (fields) |field| {
                _ = self.selectColumns(&.{self.column_names[@backingInt(field)]});
            }

            return self;
        }

        /// Select column names. Unselected fields get their default values.
        pub fn selectColumns(self: Self, columns: []const []const u8) Self {
            query_builder_select(self.ptr, &columns);
            return self;
        }

        /// Repeated calls are combined with `AND`
        pub fn where(self: Self, conditions: W) Self {
            const json = self.conditions_json(conditions);
            defer json.deinit();

            query_builder_where(self.ptr, json);
            return self;
        }

        pub fn limit(self: Self, offset: u32, length: u32) Self {
            query_builder_limit(self.ptr, offset, length);
            return self;
        }

        /// Repeated calls add less significant fields
        pub fn orderBy(self: Self, fields: []const Order(F)) Self {
            var result = self;
            for (fields) |item| {
                const column: common.Slice(u8) = .fromNative(self.column_names[@backingInt(item.field)]);
                if (!query_builder_order_by(self.ptr, &column, item.descending)) result.is_broken = true;
            }

            return result;
        }

        /// Locks the selected rows until the end of the transaction, does not work without one
        pub fn forUpdate(self: Self) Self {
            var result = self;
            if (!query_builder_for_update(self.ptr)) result.is_broken = true;
            return result;
        }

        pub fn debug(self: Self) Self {
            query_builder_debug(self.ptr);
            return self;
        }

        pub fn deinit(self: Self) void {
            query_builder_deinit(self.ptr);
        }

        /// The query and its results are freed when the request ends, `deinit` is not needed
        pub fn moveTo(self: Self, ctx: *HttpContext) OwnedQuery(T, W, F) {
            ctx.ownRaw(self.ptr, query_builder_deinit);
            return .{ .query = self, .ctx = ctx };
        }

        /// Free the result with `deinit()`
        pub fn first(self: Self) QueryError!?*T {
            if (self.is_broken) return error.QueryFailed;

            var result: ?*anyopaque = null;
            try errors.check(db_connection_exec_first(self.conn, self.model, self.ptr, &result));
            return @ptrCast(@alignCast(result));
        }

        /// Free the result with `deinit()` (it frees the entities too)
        pub fn all(self: Self) QueryError!*EntityList(T) {
            if (self.is_broken) return error.QueryFailed;

            var result: *AnyEntityList = undefined;
            try errors.check(db_connection_exec_all(self.conn, self.model, self.ptr, &result));
            return result.cast(T);
        }

        /// Runs the query and frees it. Selects the fields of `Row` and copies them into `arena`:
        /// strings are `[]const u8`, dates are `p.Time`.
        pub fn rows(self: Self, arena: Allocator, comptime Row: type) (QueryError || Allocator.Error)![]Row {
            defer self.deinit();
            inline for (@typeInfo(Row).@"struct".field_names) |name| {
                _ = self.selectColumns(&.{self.column_names[@backingInt(@field(F, name))]});
            }

            const list = try self.all();
            defer list.deinit();

            const records = list.items();
            const result = try arena.alloc(Row, records.len);
            for (result, records) |*item, record| {
                item.* = try rows_impl.copy(Row, arena, record);
            }

            return result;
        }

        /// The first of `rows`, frees the query too
        pub fn row(self: Self, arena: Allocator, comptime Row: type) (QueryError || Allocator.Error)!?Row {
            const result = try self.limit(0, 1).rows(arena, Row);
            return if (result.len == 0) null else result[0];
        }
    };
}

pub fn OwnedQuery(comptime T: type, comptime W: type, comptime F: type) type {
    return struct {
        query: Query(T, W, F),
        ctx: *HttpContext,

        const Self = @This();

        /// The result belongs to the request, do not call `deinit()`
        pub fn first(self: Self) QueryError!?*T {
            return self.ctx.own(try self.query.first());
        }

        /// The result belongs to the request, do not call `deinit()`
        pub fn all(self: Self) QueryError!*EntityList(T) {
            return self.ctx.own(try self.query.all());
        }
    };
}
