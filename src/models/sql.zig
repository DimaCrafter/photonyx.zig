const std = @import("std");
const Allocator = std.mem.Allocator;

const common = @import("../common.zig");
const Slice = common.Slice;
const diag = @import("../diag.zig");
const Error = @import("../error.zig").Error;
const Time = @import("../time.zig").Time;

const DatabaseConnection = @import("connection.zig").DatabaseConnection;
const errors = @import("errors.zig");
const values_impl = @import("value.zig");
const FieldValue = values_impl.FieldValue;

const SqlRows = opaque {};

extern "C" fn db_connection_sql(conn: *DatabaseConnection, sql: *const Slice(u8), params: *const Slice(FieldValue), out: **SqlRows) callconv(.c) u8;
extern "C" fn sql_rows_len(rows: *const SqlRows) callconv(.c) usize;
extern "C" fn sql_rows_column(rows: *const SqlRows, name: *const Slice(u8)) callconv(.c) isize;
extern "C" fn sql_rows_get(rows: *const SqlRows, row: usize, column: usize, out: *FieldValue) callconv(.c) void;
extern "C" fn sql_rows_deinit(rows: *SqlRows) callconv(.c) void;

pub const SqlError = errors.WriteError || Allocator.Error;

pub fn query(conn: *DatabaseConnection, arena: Allocator, comptime Row: type, comptime sql: []const u8, args: anytype) SqlError![]Row {
    const parts = comptime splitPlaceholders(sql);
    const arg_names = @typeInfo(@TypeOf(args)).@"struct".field_names;
    if (parts.len != arg_names.len + 1) {
        @compileError(std.fmt.comptimePrint("{d} values are given for {d} placeholders: {s}", .{ arg_names.len, parts.len - 1, sql }));
    }

    var scratch_state: std.heap.ArenaAllocator = .init(common.ra);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var text: std.ArrayList(u8) = .empty;
    var params: std.ArrayList(FieldValue) = .empty;
    try text.appendSlice(scratch, parts[0]);
    inline for (arg_names, parts[1..]) |name, part| {
        try addArgument(scratch, &text, &params, @field(args, name));
        try text.appendSlice(scratch, part);
    }

    var rows: *SqlRows = undefined;
    try errors.checkWrite(db_connection_sql(conn, &.fromNative(text.items), &.fromNative(params.items), &rows));
    defer sql_rows_deinit(rows);

    const fields = @typeInfo(Row).@"struct".field_names;
    var columns: [fields.len]usize = undefined;
    inline for (fields, &columns) |name, *column| {
        const index = sql_rows_column(rows, &.fromNative(name));
        if (index < 0) return failed(sql, "no column `{s}` in the result, add `AS {s}`", .{ name, name });
        column.* = @intCast(index);
    }

    const result = try arena.alloc(Row, sql_rows_len(rows));
    for (result, 0..) |*row, i| {
        inline for (fields, columns) |name, column| {
            var cell: FieldValue = undefined;
            sql_rows_get(rows, i, column, &cell);

            const F = @FieldType(Row, name);
            @field(row, name) = decode(F, arena, cell) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidValue => return failed(sql, "column `{s}`: {t} can not be read as {s}", .{ name, cell.kind, @typeName(F) }),
            };
        }
    }

    return result;
}

fn failed(sql: []const u8, comptime format: []const u8, args: anytype) error{QueryFailed} {
    const line = std.fmt.allocPrint(common.ra, "SQL: {s}", .{sql}) catch |err| diag.oom(err);
    defer common.ra.free(line);

    diag.err("Run an SQL query", Error.init(common.ra, format, args).detail(line));
    return error.QueryFailed;
}

/// A list takes several placeholders: `IN (?)` --> `IN (?, ?)`
fn addArgument(scratch: Allocator, text: *std.ArrayList(u8), params: *std.ArrayList(FieldValue), value: anytype) Allocator.Error!void {
    if (comptime !isList(@TypeOf(value))) {
        try text.append(scratch, '?');
        return params.append(scratch, .from(value));
    }

    // `IN ()` is a syntax error
    if (value.len == 0) return text.appendSlice(scratch, "NULL");
    for (value, 0..) |item, i| {
        try text.appendSlice(scratch, if (i == 0) "?" else ", ?");
        try params.append(scratch, .from(item));
    }
}

fn isList(comptime V: type) bool {
    if (@typeInfo(V) != .pointer or values_impl.isString(V)) return false;

    const pointer = @typeInfo(V).pointer;
    return pointer.size == .slice or (pointer.size == .one and @typeInfo(pointer.child) == .array);
}

/// `?` in quotes and comments is not a placeholder
fn splitPlaceholders(comptime sql: []const u8) []const []const u8 {
    @setEvalBranchQuota(1000 + sql.len * 20);

    var parts: []const []const u8 = &.{};
    var start: usize = 0;
    var i: usize = 0;
    while (i < sql.len) {
        const skip_to: ?[]const u8 = switch (sql[i]) {
            '\'', '"', '`' => sql[i .. i + 1],
            '-' => if (std.mem.startsWith(u8, sql[i..], "-- ")) "\n" else null,
            '/' => if (std.mem.startsWith(u8, sql[i..], "/*")) "*/" else null,
            else => null,
        };

        if (skip_to) |end| {
            i += 1;
            while (i < sql.len and !std.mem.startsWith(u8, sql[i..], end)) {
                i += if (sql[i] == '\\' and end[0] != '`') 2 else 1;
            }
            i += end.len;
            continue;
        }

        if (sql[i] == '?') {
            parts = parts ++ .{sql[start..i]};
            start = i + 1;
        }
        i += 1;
    }

    return parts ++ .{sql[start..]};
}

fn decode(comptime F: type, arena: Allocator, cell: FieldValue) (Allocator.Error || error{InvalidValue})!F {
    if (@typeInfo(F) == .optional) {
        return if (cell.kind == .null) null else try decode(@typeInfo(F).optional.child, arena, cell);
    }

    if (F == Time) {
        return if (cell.kind == .datetime) .{ .micros = cell.data.datetime } else error.InvalidValue;
    }

    const text: ?[]const u8 = if (cell.kind == .str) cell.data.str.intoNative() else null;
    if (F == []const u8) return arena.dupe(u8, text orelse return error.InvalidValue);

    return switch (@typeInfo(F)) {
        .bool => try decode(i64, arena, cell) != 0,
        .@"enum" => std.meta.stringToEnum(F, text orelse return error.InvalidValue) orelse error.InvalidValue,
        .int => switch (cell.kind) {
            .int => std.math.cast(F, cell.data.int),
            .uint => std.math.cast(F, cell.data.uint),
            // `SUM` of integers is a decimal
            .str => std.fmt.parseInt(F, text.?, 10) catch null,
            else => null,
        } orelse error.InvalidValue,
        .float => switch (cell.kind) {
            .int => @floatFromInt(cell.data.int),
            .uint => @floatFromInt(cell.data.uint),
            .float => @floatCast(cell.data.float),
            .str => std.fmt.parseFloat(F, text.?) catch error.InvalidValue,
            else => error.InvalidValue,
        },
        else => @compileError("Unsupported SQL column type: " ++ @typeName(F)),
    };
}

test "placeholders" {
    const parts = comptime splitPlaceholders("a = ? AND b = '?''?' AND `c?` IN (?) -- ?\n/* ? */ LIMIT ?");
    try std.testing.expectEqual(4, parts.len);
    try std.testing.expectEqualStrings(" AND b = '?''?' AND `c?` IN (", parts[1]);
    try std.testing.expectEqualStrings(") -- ?\n/* ? */ LIMIT ", parts[2]);
    try std.testing.expectEqualStrings("", parts[3]);

    const escaped = comptime splitPlaceholders("SELECT '\\'?', ?");
    try std.testing.expectEqual(2, escaped.len);
}

test "decode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Color = enum { red, green };
    try std.testing.expectEqual(7, try decode(u8, a, .from(@as(i64, 7))));
    try std.testing.expectError(error.InvalidValue, decode(u8, a, .from(@as(i64, 256))));
    try std.testing.expectError(error.InvalidValue, decode(u8, a, .{ .kind = .null }));
    try std.testing.expectEqual(null, try decode(?u8, a, .{ .kind = .null }));
    try std.testing.expectEqual(12, try decode(u64, a, .from("12")));
    try std.testing.expectEqual(true, try decode(bool, a, .from(@as(i64, 1))));
    try std.testing.expectEqual(Color.green, try decode(Color, a, .from("green")));
    try std.testing.expectError(error.InvalidValue, decode(Color, a, .from("blue")));
    try std.testing.expectEqual(1.5, try decode(f64, a, .from("1.5")));
    try std.testing.expectEqualStrings("x", try decode([]const u8, a, .from("x")));
}

test "a list takes several placeholders" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var text: std.ArrayList(u8) = .empty;
    var params: std.ArrayList(FieldValue) = .empty;
    try addArgument(a, &text, &params, @as([]const u32, &.{ 1, 2 }));
    try addArgument(a, &text, &params, @as([]const u32, &.{}));
    try addArgument(a, &text, &params, "text");
    try std.testing.expectEqualStrings("?, ?NULL?", text.items);
    try std.testing.expectEqual(3, params.items.len);
}
