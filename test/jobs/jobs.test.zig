const std = @import("std");
const testing = std.testing;
const io = testing.io;
const Allocator = std.mem.Allocator;

const build_options = @import("build_options");
const Core = @import("../Core.zig");

/// Lines that jobs have written, common for all processes of a test
const Journal = struct {
    arena: Allocator,
    tmp: testing.TmpDir,
    path: []const u8,

    fn init(arena: Allocator) !Journal {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "" });
        return .{ .arena = arena, .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, "log", arena) };
    }

    fn deinit(self: *Journal) void {
        self.tmp.cleanup();
    }

    /// Lines that start with `prefix`, without it
    fn read(self: *Journal, prefix: []const u8) ![]const []const u8 {
        const text = try self.tmp.dir.readFileAlloc(io, "log", self.arena, .unlimited);
        var result: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, prefix)) try result.append(self.arena, line[prefix.len..]);
        }
        return result.items;
    }

    fn wait(self: *Journal, prefix: []const u8, count: usize) !void {
        for (0..600) |_| {
            if ((try self.read(prefix)).len >= count) return;
            try sleep(20);
        }

        std.debug.print("No line `{s}` in:\n", .{prefix});
        for (try self.read("")) |line| std.debug.print("  {s}\n", .{line});
        return error.NoLine;
    }

    fn expect(self: *Journal, prefix: []const u8, lines: []const []const u8) !void {
        const actual = try self.read(prefix);
        try testing.expectEqualStrings(try std.mem.join(self.arena, "\n", lines), try std.mem.join(self.arena, "\n", actual));
    }
};

fn sleep(ms: i64) !void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

fn seconds() i64 {
    return std.Io.Timestamp.now(io, .awake).toSeconds();
}

fn start(journal: *Journal, jobs_config: []const u8) !*Core {
    const config = try std.fmt.allocPrint(journal.arena,
        \\{{"http": {{"port": $port}}, "test": {{"log": "{s}"}}, "jobs": {{{s}}}}}
    , .{ journal.path, jobs_config });
    return Core.start(journal.arena, .{ .module = build_options.jobs, .config = config });
}

test "an error is repeated, a rejection is not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var journal: Journal = try .init(arena.allocator());
    defer journal.deinit();
    const core = try start(&journal, "");
    defer core.stop();

    _ = try core.postJson("/note", "{\"key\":\"a\",\"mode\":\"fail\"}");
    _ = try core.postJson("/note", "{\"key\":\"b\",\"mode\":\"reject\"}");
    _ = try core.postJson("/note", "{\"key\":\"c\"}");
    try journal.wait("note a failed", 1);
    try journal.expect("note a ", &.{ "run", "run", "failed Internal: Broken at run" });
    try journal.expect("note b ", &.{ "run", "failed NoSpace: No \"space\" at run" });
    try journal.expect("note c ", &.{ "run", "done" });
    try core.waitLog("Broken");
}

test "limits and cancellation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var journal: Journal = try .init(arena.allocator());
    defer journal.deinit();
    const core = try start(&journal, "");
    defer core.stop();

    // The second `a` waits for its key and does not take a place from `b`
    for ([_][]const u8{ "a", "a", "b", "c" }) |key| {
        _ = try core.postJson("/note", try std.fmt.allocPrint(arena.allocator(), "{{\"key\":\"{s}\",\"mode\":\"wait\"}}", .{key}));
    }
    try journal.wait("note b run", 1);
    try sleep(200);
    try journal.expect("note a ", &.{"run"});
    try journal.expect("note c ", &.{});

    try (try core.postJson("/note/find", "{\"key\":\"b\"}")).expect(200, "{\"status\":\"running\",\"step\":\"run\",\"percent\":0,\"failure\":null}");
    try (try core.postJson("/note/find", "{\"key\":\"c\"}")).expect(200, "{\"status\":\"queued\",\"step\":\"\",\"percent\":0,\"failure\":null}");

    // Both the running and the queued one are finished when the request returns
    try (try core.postJson("/note/cancel", "{\"key\":\"a\"}")).expect(200, "[]");
    const failures = try journal.read("note a failed Canceled");
    try testing.expectEqual(2, failures.len);
    try (try core.postJson("/note/find", "{\"key\":\"a\"}")).expect(200, "null");
    try journal.wait("note c run", 1);
    try (try core.postJson("/note/cancel", "{\"key\":\"unknown\"}")).expect(200, "[]");
}

test "timeout, schedule and a repeated failure handler" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var journal: Journal = try .init(arena.allocator());
    defer journal.deinit();
    const core = try start(&journal, "");
    defer core.stop();

    const started = seconds();
    _ = try core.postJson("/quick", "{\"key\":\"a\",\"mode\":\"wait\"}");
    try journal.wait("quick a failed Timeout", 1);
    try testing.expect(seconds() - started <= 3);

    try journal.wait("tick ", 2);
    try testing.expect(seconds() - started <= 5);
    for (try journal.read("tick ")) |remainder| try testing.expectEqualStrings("0", remainder);

    // The failure handler has returned an error
    try journal.wait("quick a failed Timeout", 2);
    try core.waitLog("Locked");
}

test "config of jobs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var journal: Journal = try .init(arena.allocator());
    defer journal.deinit();
    const core = try start(&journal,
        \\"test": {"note": {"limit": 1, "timeout": "1s"}, "tick": {"schedule": "0 0 1 1 *"}, "unknown": {}}
    );
    defer core.stop();
    try core.waitLog("jobs.test.unknown");

    _ = try core.postJson("/note", "{\"key\":\"a\",\"mode\":\"wait\"}");
    _ = try core.postJson("/note", "{\"key\":\"b\",\"mode\":\"wait\"}");
    try journal.wait("note a failed Timeout", 1);
    try journal.wait("note b failed Timeout", 1);
    try journal.expect("note ", &.{
        "a run", "a failed Timeout: The job took too long at run",
        "b run", "b failed Timeout: The job took too long at run",
    });
    try sleep(500);
    try journal.expect("tick ", &.{});
}

test "the server does not start with wrong jobs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const exit = try Core.runToExit(arena.allocator(), .{ .module = build_options.bad_jobs });
    for ([_][]const u8{
        "nothing to run",
        "the name is used twice",
        "with spaces",
        "`jobs.store` is not set",
        "can not have a schedule",
        "0 25 * * *",
        "step `copy` is added twice",
        "LicenseNotFound",
    }) |text| try exit.expect(255, text);

    for ([_][2][]const u8{
        .{ "{\"test\": {\"cron\": {\"limits\": 1}}}", "limits" },
        .{ "{\"test\": {\"cron\": {\"limit\": 0}}}", "positive number" },
        .{ "{\"test\": {\"cron\": {\"timeout\": 5}}}", "duration" },
        .{ "{\"test\": {\"cron\": {\"schedule\": \"often\"}}}", "often" },
        .{ "{\"store\": 1}", "jobs.store" },
    }) |item| {
        const config = try std.fmt.allocPrint(arena.allocator(), "{{\"http\": {{\"port\": $port}}, \"jobs\": {s}}}", .{item[0]});
        try (try Core.runToExit(arena.allocator(), .{ .module = build_options.bad_jobs, .config = config })).expect(255, item[1]);
    }
}

const Stored = struct {
    name: []const u8 = "",
    clean: bool = false,
    block: bool = false,
};

fn startStored(journal: *Journal, db: []const u8, options: Stored) !*Core {
    const config = try std.fmt.allocPrint(journal.arena,
        \\{{"http": {{"port": $port}}, "db": {{"main": {s}, "other": {s}}}, "jobs": {{"store": "mysql:main"}},
        \\"test": {{"log": "{s}", "name": "{s}", "durable": true, "clean": {}, "block": {}}}}}
    , .{ db, db, journal.path, options.name, options.clean, options.block });
    return Core.start(journal.arena, .{ .module = build_options.jobs, .driver = build_options.mysql, .config = config });
}

/// Calls the test for every configured server
fn forServers(comptime run: fn (journal: *Journal, db: []const u8) anyerror!void) !void {
    if (build_options.mysql == null) return error.SkipZigTest;

    var is_run = false;
    for ([_][]const u8{ "PHOTONYX_TEST_MYSQL_URL", "PHOTONYX_TEST_MARIADB_URL" }) |variable| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const url = testing.environ.getAlloc(allocator, variable) catch continue;
        if (url.len == 0) continue;

        const uri: std.Uri = try .parse(url);
        const db = try std.json.Stringify.valueAlloc(allocator, .{
            .driver = "mysql",
            .host = try uri.host.?.toRawMaybeAlloc(allocator),
            .port = uri.port orelse 3306,
            .name = try trimSlash(uri.path).toRawMaybeAlloc(allocator),
            .username = try uri.user.?.toRawMaybeAlloc(allocator),
            .password = if (uri.password) |password| try password.toRawMaybeAlloc(allocator) else "",
        }, .{});

        var journal: Journal = try .init(allocator);
        defer journal.deinit();
        errdefer std.debug.print("Failed on {s}\n", .{variable});
        try run(&journal, db);
        is_run = true;
    }

    if (!is_run) return error.SkipZigTest;
}

fn trimSlash(path: std.Uri.Component) std.Uri.Component {
    return .{ .percent_encoded = path.percent_encoded[1..] };
}

test "a transaction owns its jobs" {
    try forServers(struct {
        fn run(journal: *Journal, db: []const u8) !void {
            const core = try startStored(journal, db, .{ .clean = true });
            defer core.stop();

            // `note` is stored in memory, `steps` in the database
            for ([_][]const u8{ "note", "steps" }) |job| {
                const path = try std.fmt.allocPrint(journal.arena, "/{s}/transaction", .{job});
                try (try core.postJson(path, "{\"key\":\"back\",\"commit\":false}")).expect(200, "[]");
                try (try core.postJson(path, "{\"key\":\"ok\",\"commit\":true}")).expect(200, "[]");
            }
            try journal.wait("note ok done", 1);
            try journal.wait("steps ok third", 1);
            try journal.expect("note back ", &.{"commit false"});
            try journal.expect("steps back ", &.{"commit false"});
            try journal.expect("note ok ", &.{ "commit true", "run", "done" });
            try journal.expect("steps ok ", &.{ "commit true", "first", "second 2 for ok", "third 2" });

            const wrong = try core.postJson("/steps/transaction", "{\"key\":\"x\",\"commit\":true,\"db\":\"other\"}");
            try testing.expectEqual(500, wrong.status);
            try core.waitLog("where jobs are stored");

            const late = try core.postJson("/note/transaction", "{\"key\":\"y\",\"commit\":true,\"after\":true}");
            try testing.expectEqual(500, late.status);
            try journal.wait("note y done", 1);
            try journal.expect("note after ", &.{});
        }
    }.run);
}

test "steps are undone and repeated" {
    try forServers(struct {
        fn run(journal: *Journal, db: []const u8) !void {
            const core = try startStored(journal, db, .{ .clean = true });
            defer core.stop();

            _ = try core.postJson("/steps", "{\"key\":\"a\",\"mode\":\"fail\"}");
            _ = try core.postJson("/steps", "{\"key\":\"b\",\"mode\":\"reject\"}");
            try journal.wait("steps a failed", 1);
            try journal.wait("steps b failed", 1);
            try journal.expect("steps a ", &.{ "first", "second 2 for a", "undo 2", "second 3 for a", "undo 3", "failed Internal at second 3" });
            try journal.expect("steps b ", &.{ "first", "second 2 for b", "undo 2", "failed NoSpace at second 2" });

            try sleep(200);
            try (try core.postJson("/steps/find", "{\"key\":\"b\"}")).expect(200,
                \\{"status":"failed","step":"second","percent":40,"failure":{"type":"NoSpace","message":"No \"space\"","step":"second"}}
            );
        }
    }.run);
}

test "a killed server continues its jobs" {
    try forServers(struct {
        fn run(journal: *Journal, db: []const u8) !void {
            const killed = try startStored(journal, db, .{ .clean = true, .block = true });
            defer killed.stop();
            _ = try killed.postJson("/steps", "{\"key\":\"a\"}");
            _ = try killed.postJson("/fragile", "{\"key\":\"b\",\"mode\":\"wait\"}");
            try journal.wait("steps a second", 1);
            try journal.wait("fragile b run", 1);
            try killed.crash();

            const started = seconds();
            const core = try startStored(journal, db, .{ .name = "!" });
            defer core.stop();
            try journal.wait("steps a third", 1);
            try journal.wait("fragile b failed", 1);
            // The lease is 30 seconds
            try testing.expect(seconds() - started <= 5);
            // The state is the one from the start of the step
            try journal.expect("steps a ", &.{ "first", "second 2 for a", "second 2 for a!", "third 2" });
            try journal.expect("fragile b ", &.{ "run", "failed Interrupted" });
        }
    }.run);
}

test "two servers with one database" {
    try forServers(struct {
        fn run(journal: *Journal, db: []const u8) !void {
            const first = try startStored(journal, db, .{ .name = " 1", .clean = true, .block = true });
            defer first.stop();
            const second = try startStored(journal, db, .{ .name = " 2" });
            defer second.stop();

            // The key is occupied by the first server
            _ = try first.postJson("/steps", "{\"key\":\"a\"}");
            try journal.wait("steps a second", 1);
            _ = try second.postJson("/steps", "{\"key\":\"a\"}");
            _ = try second.postJson("/steps", "{\"key\":\"b\"}");
            try journal.wait("steps b third", 1);
            try journal.expect("steps a ", &.{ "first", "second 2 for a 1" });

            // Jobs of another server are canceled too
            try (try second.postJson("/steps/cancel", "{\"key\":\"a\"}")).expect(200, "[]");
            try testing.expectEqual(2, (try journal.read("steps a failed Canceled")).len);

            _ = try first.postJson("/steps", "{\"key\":\"c\"}");
            try journal.wait("steps c second", 1);
            const owner = (try journal.read("steps c second 2 for c "))[0];
            if (std.mem.eql(u8, owner, "1")) {
                try first.crash();
                try journal.wait("steps c third", 1);
                try journal.expect("steps c ", &.{ "first", "second 2 for c 1", "second 2 for c 2", "third 2" });
            }

            // One job for a time, whatever server has taken it
            const ticks = try journal.read("stored tick ");
            try testing.expect(ticks.len >= 3);
            var previous: i64 = 0;
            for (ticks) |text| {
                const tick = try std.fmt.parseInt(i64, text, 10);
                try testing.expect(tick > previous);
                previous = tick;
            }
        }
    }.run);
}
