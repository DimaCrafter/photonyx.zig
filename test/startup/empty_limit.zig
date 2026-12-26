const p = @import("photonyx");

pub export fn provide_routes(router: *p.Router) void {
    router.limit("/login", .{ .max = 0, .window_secs = 60 });
}
