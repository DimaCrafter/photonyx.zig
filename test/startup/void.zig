const p = @import("photonyx");

pub fn startup() void {
    p.log.info("started", .{});
}

pub export fn provide_routes(_: *p.Router) void {}
