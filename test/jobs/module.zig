const std = @import("std");

const p = @import("photonyx");

pub const std_options = p.std_options;

const Db = p.models.DatabaseConnection;

const Mode = enum { ok, fail, reject, wait };
const Payload = struct { key: []const u8, mode: Mode = .ok };

const Note = p.Job("note", Payload);
const Quick = p.Job("quick", Payload);
const Tick = p.Job("tick", void);
const StepsState = struct { runs: u32 = 0, text: []const u8 = "" };
const Steps = p.StepJob("steps", Payload, StepsState);
const Fragile = p.Job("fragile", Payload);
const StoredTick = p.Job("stored_tick", void);

var log_file: std.posix.fd_t = undefined;
/// Different for processes of one test
var settings: Settings = undefined;

const Settings = struct {
    log: []const u8,
    name: []const u8 = "",
    durable: bool = false,
    clean: bool = false,
    /// Steps wait until the process is killed
    block: bool = false,
};

pub fn startup() !void {
    settings = try p.config.load(Settings, "test");
    log_file = try std.posix.openat(std.posix.AT.FDCWD, settings.log, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true }, 0o600);
    if (settings.clean) try deleteJobs();
}

fn deleteJobs() !void {
    var arena: std.heap.ArenaAllocator = .init(p.ra);
    defer arena.deinit();

    const conn = Db.require("main");
    const tables = try conn.sql(arena.allocator(), struct { n: u32 }, "SELECT COUNT(*) AS n FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'photonyx_jobs'", .{});
    if (tables[0].n != 0) _ = try conn.sql(arena.allocator(), struct {}, "DELETE FROM photonyx_jobs WHERE name LIKE 'test.%'", .{});
}

pub export fn provide_jobs(jobs: *p.Jobs) void {
    jobs.add(setupNote);
    jobs.add(setupQuick);
    jobs.add(setupTick);
    jobs.add(setupSteps);
    jobs.add(setupFragile);
    jobs.add(setupStoredTick);
}

fn setupNote(job: *Note.Setup) !void {
    job.limit = 2;
    job.per_key = 1;
    job.retry_after_secs = &.{1};
    job.setHandler(runNote);
    job.setFailureHandler(failNote);
}

fn runNote(ctx: *p.JobContext, payload: Payload) !void {
    write(ctx, "note {s} run", .{payload.key});
    try act(ctx, payload.mode);
    write(ctx, "note {s} done", .{payload.key});
}

fn failNote(ctx: *p.JobContext, payload: Payload, failure: p.JobFailure) !void {
    // Must not be interrupted by the cancellation that it handles
    try ctx.check();
    write(ctx, "note {s} failed {s}: {s} at {s}", .{ payload.key, failure.type, failure.message, failure.step });
}

fn setupQuick(job: *Quick.Setup) !void {
    job.timeout_secs = 1;
    job.setHandler(runQuick);
    job.setFailureHandler(failQuick);
}

/// The first call fails
var is_quick_failed = false;

fn runQuick(ctx: *p.JobContext, payload: Payload) !void {
    try act(ctx, payload.mode);
}

fn failQuick(ctx: *p.JobContext, payload: Payload, failure: p.JobFailure) !void {
    write(ctx, "quick {s} failed {s}", .{ payload.key, failure.type });
    if (is_quick_failed) return;

    is_quick_failed = true;
    return error.Locked;
}

fn setupTick(job: *Tick.Setup) !void {
    job.schedule = .{ .every_secs = 2 };
    job.setHandler(runTick);
}

fn runTick(ctx: *p.JobContext) !void {
    write(ctx, "tick {d}", .{@mod(p.Time.now().seconds(), 2)});
}

fn setupSteps(job: *Steps.Setup) !void {
    if (settings.durable) job.durable = .{ .on_restart = .retry };
    job.limit = 2;
    job.per_key = 1;
    job.addStep("first", stepFirst, .{});
    job.addStep("second", stepSecond, .{ .undo = undoSecond, .retry_after_secs = &.{0} });
    job.addStep("third", stepThird, .{ .interruptible = false });
    job.setFailureHandler(failSteps);
}

fn stepFirst(ctx: *p.JobContext, payload: Payload, state: *StepsState) !void {
    state.runs += 1;
    state.text = try std.fmt.allocPrint(ctx.arena(), "for {s}", .{payload.key});
    write(ctx, "steps {s} first", .{payload.key});
}

fn stepSecond(ctx: *p.JobContext, payload: Payload, state: *StepsState) !void {
    state.runs += 1;
    write(ctx, "steps {s} second {d} {s}{s}", .{ payload.key, state.runs, state.text, settings.name });
    ctx.setProgress(40);
    if (settings.block) try act(ctx, .wait);
    try act(ctx, payload.mode);
}

fn undoSecond(ctx: *p.JobContext, payload: Payload, state: *StepsState) !void {
    write(ctx, "steps {s} undo {d}", .{ payload.key, state.runs });
}

fn stepThird(ctx: *p.JobContext, payload: Payload, state: *StepsState) !void {
    write(ctx, "steps {s} third {d}", .{ payload.key, state.runs });
}

fn failSteps(ctx: *p.JobContext, payload: Payload, state: *StepsState, failure: p.JobFailure) !void {
    write(ctx, "steps {s} failed {s} at {s} {d}", .{ payload.key, failure.type, failure.step, state.runs });
}

fn setupFragile(job: *Fragile.Setup) !void {
    if (settings.durable) job.durable = .{ .on_restart = .fail };
    job.setHandler(runFragile);
    job.setFailureHandler(failFragile);
}

fn runFragile(ctx: *p.JobContext, payload: Payload) !void {
    write(ctx, "fragile {s} run", .{payload.key});
    try act(ctx, payload.mode);
}

fn failFragile(ctx: *p.JobContext, payload: Payload, failure: p.JobFailure) !void {
    write(ctx, "fragile {s} failed {s}", .{ payload.key, failure.type });
}

fn setupStoredTick(job: *StoredTick.Setup) !void {
    if (settings.durable) job.durable = .{ .on_restart = .fail };
    job.schedule = .{ .every_secs = 1 };
    job.setHandler(runStoredTick);
}

fn runStoredTick(ctx: *p.JobContext) !void {
    write(ctx, "stored tick {d}", .{p.Time.now().seconds()});
}

fn act(ctx: *p.JobContext, mode: Mode) !void {
    switch (mode) {
        .ok => {},
        .fail => return error.Broken,
        .reject => return ctx.reject(.{ .type = "NoSpace", .message = "No \"space\"" }),
        .wait => while (true) {
            try ctx.check();
            try p.io().sleep(.fromMilliseconds(10), .awake);
        },
    }
}

/// One `write` is not mixed with lines of other processes
fn write(ctx: *p.JobContext, comptime format: []const u8, args: anytype) void {
    const line = std.fmt.allocPrint(ctx.arena(), format ++ "\n", args) catch @panic("OOM");
    _ = std.c.write(log_file, line.ptr, line.len);
}

pub export fn provide_routes(router: *p.Router) void {
    router.post("/{job}", postJob);
    router.post("/{job}/transaction", postTransaction);
    router.post("/{job}/cancel", postCancel);
    router.post("/{job}/find", postFind);
}

fn postJob(ctx: *p.HttpContext) !void {
    const payload = try ctx.validate(Payload);
    inline for (.{ .{ "note", Note }, .{ "quick", Quick }, .{ "steps", Steps }, .{ "fragile", Fragile } }) |item| {
        if (std.mem.eql(u8, ctx.param("job").?, item[0])) try item[1].enqueue(payload, .{ .key = payload.key });
    }
    ctx.sendJson(.ok, .{});
}

/// Checks that nothing starts before the commit
fn postTransaction(ctx: *p.HttpContext) !void {
    const body = try ctx.validate(struct { key: []const u8, commit: bool, after: bool = false, db: enum { main, other } = .main });
    const conn = switch (body.db) {
        .main => Db.require("main"),
        .other => Db.require("other"),
    };

    const tx = try conn.begin();
    defer tx.deinit();
    inline for (.{ .{ "note", Note }, .{ "steps", Steps } }) |item| {
        if (std.mem.eql(u8, ctx.param("job").?, item[0])) try item[1].in(tx.conn).enqueue(.{ .key = body.key }, .{ .key = body.key });
    }

    try p.io().sleep(.fromMilliseconds(300), .awake);
    const line = try std.fmt.allocPrint(ctx.arena(), "{s} {s} commit {}\n", .{ ctx.param("job").?, body.key, body.commit });
    _ = std.c.write(log_file, line.ptr, line.len);
    if (body.commit) try tx.commit();
    if (body.after) try Note.in(tx.conn).enqueue(.{ .key = "after" }, .{});
    ctx.sendJson(.ok, .{});
}

fn postCancel(ctx: *p.HttpContext) !void {
    const body = try ctx.validate(struct { key: []const u8 });
    inline for (.{ .{ "note", Note }, .{ "steps", Steps } }) |item| {
        if (std.mem.eql(u8, ctx.param("job").?, item[0])) try item[1].cancel(body.key);
    }
    ctx.sendJson(.ok, .{});
}

fn postFind(ctx: *p.HttpContext) !void {
    const body = try ctx.validate(struct { key: []const u8 });
    inline for (.{ .{ "note", Note }, .{ "steps", Steps } }) |item| {
        if (std.mem.eql(u8, ctx.param("job").?, item[0])) return ctx.sendJson(.ok, try item[1].find(ctx.arena(), body.key));
    }
}
