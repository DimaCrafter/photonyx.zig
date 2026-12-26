const p = @import("photonyx");

pub fn startup() !void {
    _ = try p.config.load(struct { networks: []const p.net.Network = &.{} }, "sources");
    return error.PricesNotFound;
}

pub export fn provide_routes(_: *p.Router) void {}
