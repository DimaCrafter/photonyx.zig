//! Tests of the library on a real core

const std = @import("std");
const testing = std.testing;

const build_options = @import("build_options");
const Core = @import("Core.zig");

test {
    _ = @import("jobs/jobs.test.zig");
}

const startup_config =
    \\{"http": {"port": $port}, "sources": {}}
;

const bad_network_config =
    \\{"http": {"port": $port}, "sources": {"networks": ["10.0.0.0/33"]}}
;

test "functions of the core" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    try (try core.get("/in-core")).expect(200, "{\"failed\":[]}");
}

test "requests" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    try (try core.get("/item/42")).expect(200, "{\"id\":42}");
    try (try core.get("/item/abc")).expect(200, "{\"id\":null}");
    try (try core.get("/client")).expect(200, "127.0.0.1");
    try (try core.get("/rejection")).expect(409, "{\"type\":\"UserExists\",\"message\":\"User exists\"}");
    try testing.expectEqual(404, (try core.get("/missing")).status);
    try testing.expectEqual(405, (try core.request(.DELETE, "/client", null)).status);
}

test "an error of a handler is logged and hidden from the client" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    const response = try core.get("/failure");
    try testing.expectEqual(500, response.status);
    try testing.expect(std.mem.find(u8, response.body, "PricesNotFound") == null);
    try core.waitLog("PricesNotFound");
}

test "beginSse" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    const response = try core.get("/events");
    try response.expect(200, "event: line\ndata: first\ndata: second\n\n: keep-alive\n\n");
    try testing.expectEqualStrings("text/event-stream", response.header("content-type").?);
    try testing.expectEqualStrings("no", response.header("x-accel-buffering").?);
}

test "limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    // Paths of one pattern share the counter
    try testing.expectEqual(200, (try core.get("/limited/a")).status);
    try testing.expectEqual(200, (try core.get("/limited/b")).status);
    const limited = try core.get("/limited/a");
    try testing.expectEqual(429, limited.status);
    const retry_after = try std.fmt.parseInt(u32, limited.header("retry-after").?, 10);
    try testing.expect(retry_after > 0 and retry_after <= 600);
    try testing.expectEqual(200, (try core.get("/client")).status);

    // The same key in another route has its own counter
    try (try core.postJson("/report", "1")).expect(200, "ok");
    try (try core.postJson("/report", "2")).expect(200, "ok");
    try testing.expectEqual(429, (try core.postJson("/report", "1")).status);
    try (try core.postJson("/other-report", "1")).expect(200, "ok");
}

test "v.Url" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    try (try core.postJson("/links",
        \\{"hook": "http://a.b/x", "file": "https://a.b/f", "mirrors": ["https://u@a.b"]}
    )).expect(200,
        \\{"hook":"http://a.b/x","host":"a.b","file":"https://a.b/f"}
    );
    try expectProblems(try core.postJson("/links",
        \\{"hook": "http://u@a.b", "file": "https://a.b/", "mirrors": ["http://a.b", "http://a.b", 1]}
    ),
        \\{"type":"InvalidUrl","path":["hook"],"message":"expected an absolute URL with the scheme `http`, `https` and without a login","schemes":["http","https"],"maxLength":2048},
        \\{"type":"NotFile","path":["file"],"message":"is not a file"},
        \\{"type":"InvalidType","path":["mirrors","2"],"message":"expected a string, got a number","expected":"string","got":"number"}
    );
    try expectProblems(try core.postJson("/links",
        \\{"hook": "http://a.b", "file": "http://a.b", "mirrors": ["http://a.b", "http://a.b"]}
    ),
        \\{"type":"InvalidUrl","path":["file"],"message":"expected an absolute URL with the scheme `https` and without a login","schemes":["https"],"maxLength":20},
        \\{"type":"DuplicateValue","path":["mirrors","1"],"message":"is repeated"}
    );
}

test "networks in a body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    try (try core.postJson("/networks", "{\"networks\": [\"10.0.0.0/8\", \"::1\"]}")).expect(200, "{\"count\":2}");
    const response = try core.postJson("/networks", "{\"networks\": [\"10.0.0.0/33\"]}");
    try testing.expectEqual(400, response.status);
    try testing.expect(std.mem.find(u8, response.body, "\"path\":[\"networks\",\"0\"]") != null);
}

test "startup without an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{ build_options.startup_void, build_options.startup_export }) |module| {
        const core = try Core.start(arena.allocator(), .{ .module = module });
        defer core.stop();
        try core.waitLog("started");
    }
}

test "the server does not start" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const failed = try Core.runToExit(allocator, .{ .module = build_options.startup_error, .config = startup_config });
    try failed.expect(1, "PricesNotFound");

    const bad_value = try Core.runToExit(allocator, .{ .module = build_options.startup_error, .config = bad_network_config });
    try bad_value.expect(1, "networks");

    const bad_config = try Core.runToExit(allocator, .{ .module = build_options.module, .config = "{" });
    try bad_config.expect(255, "config.json");

    const bad_limit = try Core.runToExit(allocator, .{ .module = build_options.empty_limit });
    try bad_limit.expect(255, "/login");

    const newer_core = try Core.runToExit(allocator, .{ .module = build_options.newer_core });
    try newer_core.expect(255, "function_of_newer_core");
    try newer_core.expect(255, "built for another version of the core");
}

test "the port is in use" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const core = try Core.start(arena.allocator(), .{ .module = build_options.module });
    defer core.stop();

    const second = try Core.runOnPort(arena.allocator(), .{ .module = build_options.module }, core.port);
    try second.expect(255, "Listen on 127.0.0.1");
}

fn expectProblems(response: Core.Response, comptime lines: []const u8) !void {
    const problems = comptime blk: {
        @setEvalBranchQuota(10_000);
        var joined: []const u8 = "";
        var parts = std.mem.splitScalar(u8, lines, '\n');
        while (parts.next()) |line| joined = joined ++ line;
        break :blk joined;
    };
    try response.expect(400, "{\"type\":\"ValidationError\",\"message\":\"Invalid request body\",\"errors\":[" ++ problems ++ "]}");
}
