const std = @import("std");

const p = @import("photonyx");
const v = p.validator;
const in_core = @import("in_core.zig");

pub const std_options = p.std_options;

pub export fn provide_routes(router: *p.Router) void {
    router.get("/in-core", runInCore);
    router.get("/item/{id}", getItem);
    router.get("/client", getClient);
    router.get("/failure", getFailure);
    router.get("/rejection", getRejection);
    router.get("/events", getEvents);
    router.post("/links", postLinks);
    router.post("/networks", postNetworks);

    router.get("/limited/a", getClient);
    router.get("/limited/b", getClient);
    router.limit("/limited/*", .{ .max = 2, .window_secs = 600 });

    router.post("/report", postReport);
    router.post("/other-report", postReport);
}

fn runInCore(ctx: *p.HttpContext) !void {
    var failed: std.ArrayList([]const u8) = .empty;
    inline for (@typeInfo(in_core).@"struct".decl_names) |name| {
        @field(in_core, name)(ctx.arena()) catch |err| {
            try failed.append(ctx.arena(), try std.fmt.allocPrint(ctx.arena(), "{s}: {t}", .{ name, err }));
        };
    }

    ctx.sendJson(.ok, .{ .failed = failed.items });
}

fn getItem(ctx: *p.HttpContext) !void {
    ctx.sendJson(.ok, .{ .id = ctx.paramAs(u32, "id") });
}

fn getClient(ctx: *p.HttpContext) !void {
    ctx.send(.{ .bytes = try std.fmt.allocPrint(ctx.arena(), "{f}", .{p.net.fmt(ctx.ip())}) });
}

fn getFailure(_: *p.HttpContext) !void {
    return error.PricesNotFound;
}

const user_exists = p.Problem{ .type = "UserExists", .message = "User exists" };

fn getRejection(ctx: *p.HttpContext) !void {
    return ctx.reject(.conflict, user_exists);
}

fn getEvents(ctx: *p.HttpContext) !void {
    const sse = try ctx.beginSse();
    try sse.writeEvent("line", "first\nsecond");
    try sse.writeComment("keep-alive");
}

fn postLinks(ctx: *p.HttpContext) !void {
    const payload = try ctx.validate(struct {
        hook: v.Url(.{}),
        file: v.Check(
            v.Url(.{ .schemes = &.{"https"}, .max = 20 }),
            isFile,
            .{ .type = "NotFile", .message = "is not a file" },
        ),
        mirrors: v.Unique(v.Url(.{ .login = true })),

        fn isFile(text: [:0]const u8) bool {
            return !std.mem.endsWith(u8, text, "/");
        }
    });

    ctx.sendJson(.ok, .{
        .hook = payload.hook.url,
        .host = payload.hook.url.host.name,
        .file = payload.file.value,
    });
}

fn postNetworks(ctx: *p.HttpContext) !void {
    const payload = try ctx.validate(struct { networks: []const p.net.Network });
    ctx.sendJson(.ok, .{ .count = payload.networks.len });
}

/// The body is a part of the key
fn postReport(ctx: *p.HttpContext) !void {
    try ctx.limit(.{ "report", ctx.body() }, .{ .max = 1, .window_secs = 600 });
    ctx.send(.{ .bytes = "ok" });
}
