const std = @import("std");
const Ast = std.zig.Ast;

const analyze = @import("exports.zig").analyze;

/// `expected`: pairs of a line in `source` and a message
fn expect(source: [:0]const u8, expected: []const struct { usize, []const u8 }) !void {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const tree = try Ast.parse(arena, source, .{ .mode = .zig });
    try std.testing.expectEqual(0, tree.errors.len);

    const problems = try analyze(arena, &tree);
    try std.testing.expectEqual(expected.len, problems.len);
    for (expected, problems) |want, got| {
        try std.testing.expectEqual(want[0], tree.tokenLocation(0, got.token).line + 1);
        try std.testing.expectEqualStrings(want[1], got.message);
    }
}

test "functions that the core calls" {
    try expect(
        \\pub fn startup() !void {}
        \\pub export fn provide_routes(router: *p.Router) void {}
        \\export fn provide_middlewares(router: *p.Router) void {}
        \\pub export fn provide_models() void {}
    , &.{});
    try expect("pub fn startup() void {}", &.{});
    try expect("export fn startup() void {}", &.{});
}

test "functions that are never called" {
    try expect(
        \\fn startup() !void {}
        \\pub fn provide_routes(router: *p.Router) void {}
        \\fn provide_middlewares(router: *p.Router) void {}
        \\pub inline fn provide_models() void {}
        \\pub fn provide_jobs(jobs: *p.Jobs) void {}
    , &.{
        .{ 1, "`startup` is never called: add `pub`" },
        .{ 2, "`provide_routes` is never called: add `export`" },
        .{ 3, "`provide_middlewares` is never called: add `export`" },
        .{ 4, "`provide_models` is never called: add `export`" },
        .{ 5, "`provide_jobs` is never called: add `export`" },
    });
}

test "names that a Zig module can not use" {
    try expect(
        \\pub export fn init_module() void {}
        \\fn rs_link() void {}
        \\pub export fn provide_database() void {}
        \\pub fn provide_session_store() void {}
        \\pub fn provide_job_store() void {}
    , &.{
        .{ 1, "`init_module` is already exported by photonyx.zig: rename the function" },
        .{ 2, "`rs_link` is supported only in Rust modules: rename the function" },
        .{ 3, "`provide_database` is supported only in Rust modules: rename the function" },
        .{ 4, "`provide_session_store` is supported only in Rust modules: rename the function" },
        .{ 5, "`provide_job_store` is supported only in Rust modules: rename the function" },
    });
}

test "other declarations" {
    try expect(
        \\pub const provide_routes = @import("routes.zig").provide_routes;
        \\const Shop = struct {
        \\    fn startup() void {}
        \\};
        \\fn start() void {}
    , &.{});
}

test "ignored" {
    try expect(
        \\// lint: ignore
        \\fn provide_routes(router: *p.Router) callconv(.c) void {}
        \\comptime {
        \\    @export(&provide_routes, .{ .name = "provide_routes" });
        \\}
    , &.{});
}
