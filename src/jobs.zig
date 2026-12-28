const std = @import("std");
const Allocator = std.mem.Allocator;

const common = @import("./common.zig");
const Slice = common.Slice;
const Str = @import("./string.zig").Str;
const Json = @import("./json.zig").Json;
const DatabaseConnection = @import("./models/connection.zig").DatabaseConnection;
const QueryError = @import("./models/errors.zig").QueryError;
const checkQuery = @import("./models/errors.zig").check;
const Error = @import("./error.zig").Error;
const diag = @import("./diag.zig");

const HandlerResult = enum(u8) {
    ok = 0,
    failed = 1,
    /// Another attempt would not help
    unusable = 2,
};
const HandlerC = *const fn (*JobContext) callconv(.c) HandlerResult;
const SetupC = *const fn (*Handle) callconv(.c) bool;

/// The job in the core while it is being set up
const Handle = opaque {};

const Options = extern struct {
    limit: u32,
    per_key: u32,
    timeout_secs: u32,
    every_secs: u32,
    cron: Str,
    is_durable: bool,
    is_retried_after_restart: bool,
    has_payload: bool,
};

const FailureView = extern struct { type: Str, message: Str, step: Str };

extern "C" fn jobs_add(jobs: *Jobs, name: Str, setup: SetupC) callconv(.c) void;
extern "C" fn job_set_options(handle: *Handle, options: *const Options) callconv(.c) void;
extern "C" fn job_add_step(handle: *Handle, name: Str, run: HandlerC, undo: ?HandlerC, retry_after_secs: *const Slice(u32), interruptible: bool) callconv(.c) void;
extern "C" fn job_set_failure_handler(handle: *Handle, handler: HandlerC) callconv(.c) void;
extern "C" fn job_enqueue(conn: ?*DatabaseConnection, module: Str, name: Str, key: Str, payload: Str) callconv(.c) u8;
extern "C" fn job_cancel(module: Str, name: Str, key: Str) callconv(.c) bool;
extern "C" fn job_find(module: Str, name: Str, key: Str, out: *?*Json) callconv(.c) bool;
extern "C" fn job_context_check(ctx: *const JobContext) callconv(.c) u8;
extern "C" fn job_context_set_progress(ctx: *JobContext, percent: u8) callconv(.c) void;
extern "C" fn job_context_payload(ctx: *const JobContext) callconv(.c) Str;
extern "C" fn job_context_state(ctx: *const JobContext) callconv(.c) Str;
extern "C" fn job_context_set_state(ctx: *JobContext, state: Str) callconv(.c) void;
extern "C" fn job_context_failure(ctx: *const JobContext, out: *FailureView) callconv(.c) bool;
extern "C" fn job_context_reject(ctx: *JobContext, kind: Str, message: Str) callconv(.c) void;
extern "C" fn job_context_set_error(ctx: *JobContext, message: Str) callconv(.c) void;
extern "C" fn job_context_get_local(ctx: *const JobContext) callconv(.c) ?*anyopaque;
extern "C" fn job_context_set_local(ctx: *JobContext, value: ?*anyopaque) callconv(.c) void;

var module_name: []const u8 = "";

/// `name` is owned by the core and lives as long as the module
pub fn setModule(name: []const u8) void {
    module_name = name;
}

pub const Jobs = opaque {
    /// `setup` is `fn (job: *Build.Setup) !void`, where `Build` is `p.Job` or `p.StepJob`.
    /// It is called once, after `startup` of the module.
    pub fn add(self: *Jobs, comptime setup: anytype) void {
        const Setup = SetupOf(@TypeOf(setup));
        const wrapper = struct {
            fn call(handle: *Handle) callconv(.c) bool {
                var job: Setup = .{ .handle = handle };
                const result: anyerror!void = setup(&job);
                result catch |failure| {
                    if (failure != error.Reported) {
                        diag.err("Set up job `" ++ Setup.job_name ++ "`", failure);
                    }
                    return false;
                };

                return job.apply();
            }
        };

        jobs_add(self, .from(Setup.job_name), wrapper.call);
    }
};

fn SetupOf(comptime F: type) type {
    const message = "Expected `fn (job: *Build.Setup) !void`, where `Build` is `p.Job` or `p.StepJob`, got '" ++ @typeName(F) ++ "'";
    if (@typeInfo(F) != .@"fn") @compileError(message);

    const params = @typeInfo(F).@"fn".param_types;
    if (params.len != 1) @compileError(message);

    const Param = params[0] orelse @compileError(message);
    if (@typeInfo(Param) != .pointer) @compileError(message);

    const Setup = @typeInfo(Param).pointer.child;
    if (@typeInfo(Setup) != .@"struct" or !@hasDecl(Setup, "job_name")) @compileError(message);
    return Setup;
}

pub const Durable = struct { on_restart: OnRestart };

pub const OnRestart = enum {
    /// Continue from the interrupted step, so it can be run twice
    retry,
    /// Call the failure handler with the type `Interrupted`
    fail,
};

pub const Schedule = union(enum) {
    /// `minute hour day month weekday` in UTC
    cron: []const u8,
    /// Aligned to the clock: `60` is the start of every minute
    every_secs: u32,
};

/// Common settings, `config.json` can change `limit`, `timeout_secs` and `schedule`
fn Settings(comptime Setup: type) type {
    return struct {
        fn apply(job: *const Setup, has_payload: bool) bool {
            inline for (.{ "per_key", "timeout_secs" }) |field| {
                if (@field(job, field) == 0) return invalid("`" ++ field ++ "` must be positive or `null`");
            }

            if (job.schedule) |schedule| switch (schedule) {
                .cron => |text| if (text.len == 0) return invalid("`schedule.cron` is empty"),
                .every_secs => |secs| if (secs == 0) return invalid("`schedule.every_secs` must be positive"),
            };

            job_set_options(job.handle, &.{
                .limit = job.limit,
                .per_key = job.per_key orelse 0,
                .timeout_secs = job.timeout_secs orelse 0,
                .every_secs = if (job.schedule) |schedule| if (schedule == .every_secs) schedule.every_secs else 0 else 0,
                .cron = .from(if (job.schedule) |schedule| if (schedule == .cron) schedule.cron else "" else ""),
                .is_durable = job.durable != null,
                .is_retried_after_restart = if (job.durable) |durable| durable.on_restart == .retry else false,
                .has_payload = has_payload,
            });
            return true;
        }

        fn invalid(comptime message: []const u8) bool {
            diag.err("Set up job `" ++ Setup.job_name ++ "`", Error.init(common.ra, message, .{}));
            return false;
        }
    };
}

pub fn JobSetup(comptime name: []const u8, comptime Payload: type) type {
    return struct {
        const Self = @This();
        const Handler = if (Payload == void)
            *const fn (*JobContext) anyerror!void
        else
            *const fn (*JobContext, Payload) anyerror!void;
        const FailureHandler = if (Payload == void)
            *const fn (*JobContext, JobFailure) anyerror!void
        else
            *const fn (*JobContext, Payload, JobFailure) anyerror!void;

        pub const job_name = name;

        handle: *Handle,
        handler: ?HandlerC = null,
        /// Jobs that this process runs at the same time
        limit: u32 = 1,
        /// Jobs with the same key that all processes run at the same time
        per_key: ?u32 = null,
        /// Without the time in the queue
        timeout_secs: ?u32 = null,
        /// Keeps the job in the database, `jobs.store` in `config.json` is required
        durable: ?Durable = null,
        schedule: ?Schedule = null,
        /// Pauses between attempts, no other attempts by default
        retry_after_secs: []const u32 = &.{},

        pub fn setHandler(self: *Self, comptime handler: Handler) void {
            self.handler = wrap(Payload, void, struct {
                fn call(ctx: *JobContext, payload: Payload, _: *void) anyerror!void {
                    return if (Payload == void) handler(ctx) else handler(ctx, payload);
                }
            }.call);
        }

        /// Called after the last attempt, a timeout, a cancellation or a stop of the server.
        /// Repeated until it succeeds.
        pub fn setFailureHandler(self: *Self, comptime handler: FailureHandler) void {
            job_set_failure_handler(self.handle, wrap(Payload, void, struct {
                fn call(ctx: *JobContext, payload: Payload, _: *void) anyerror!void {
                    const failure = ctx.failure();
                    return if (Payload == void) handler(ctx, failure) else handler(ctx, payload, failure);
                }
            }.call));
        }

        fn apply(self: *const Self) bool {
            if (self.handler) |handler| {
                job_add_step(self.handle, .from("run"), handler, null, &.fromNative(self.retry_after_secs), true);
            }

            return Settings(Self).apply(self, Payload != void);
        }
    };
}

pub fn StepJobSetup(comptime name: []const u8, comptime Payload: type, comptime State: type) type {
    return struct {
        const Self = @This();

        const Step = if (Payload == void)
            *const fn (*JobContext, *State) anyerror!void
        else
            *const fn (*JobContext, Payload, *State) anyerror!void;
        const FailureHandler = if (Payload == void)
            *const fn (*JobContext, *State, JobFailure) anyerror!void
        else
            *const fn (*JobContext, Payload, *State, JobFailure) anyerror!void;

        pub const job_name = name;
        pub const StepOptions = struct {
            /// Cleans up after every failed attempt
            undo: ?Step = null,
            /// Pauses between attempts, no other attempts by default
            retry_after_secs: []const u32 = &.{},
            /// `false`: neither a cancellation nor a timeout stops the job at this step
            interruptible: bool = true,
        };

        handle: *Handle,
        /// Jobs that this process runs at the same time
        limit: u32 = 1,
        /// Jobs with the same key that all processes run at the same time
        per_key: ?u32 = null,
        /// Without the time in the queue
        timeout_secs: ?u32 = null,
        /// Keeps the job in the database, `jobs.store` in `config.json` is required
        durable: ?Durable = null,
        schedule: ?Schedule = null,

        /// Steps are run in the order of calls. `state` is saved after every step, `step_name` too,
        /// so another name makes interrupted jobs fail.
        pub fn addStep(
            self: *Self,
            step_name: []const u8,
            comptime run: Step,
            comptime options: StepOptions,
        ) void {
            const undo = if (options.undo) |undo| wrapStep(undo) else null;
            job_add_step(self.handle, .from(step_name), wrapStep(run), undo, &.fromNative(options.retry_after_secs), options.interruptible);
        }

        /// Called after the last attempt, a timeout, a cancellation or a stop of the server.
        /// Repeated until it succeeds.
        pub fn setFailureHandler(self: *Self, comptime handler: FailureHandler) void {
            job_set_failure_handler(self.handle, wrap(Payload, State, struct {
                fn call(ctx: *JobContext, payload: Payload, state: *State) anyerror!void {
                    const failure = ctx.failure();
                    return if (Payload == void) handler(ctx, state, failure) else handler(ctx, payload, state, failure);
                }
            }.call));
        }

        fn wrapStep(comptime step: Step) HandlerC {
            return wrap(Payload, State, struct {
                fn call(ctx: *JobContext, payload: Payload, state: *State) anyerror!void {
                    return if (Payload == void) step(ctx, state) else step(ctx, payload, state);
                }
            }.call);
        }

        fn apply(self: *const Self) bool {
            return Settings(Self).apply(self, Payload != void);
        }
    };
}

pub const EnqueueOptions = struct {
    /// Not more than 255 bytes. For `per_key`, `cancel` and `find`.
    key: []const u8 = "",
};

pub fn JobQueue(comptime name: []const u8, comptime Payload: type) type {
    return struct {
        const Self = @This();

        conn: *DatabaseConnection,

        /// The job appears after a commit of the transaction and disappears with a rollback
        pub fn enqueue(self: Self, payload: Payload, options: EnqueueOptions) QueryError!void {
            return enqueueOn(self.conn, name, payload, options);
        }
    };
}

/// A job with one function. `name` is unique in the module, stored jobs are found by it.
///
///     pub const SendWelcome = p.Job("send_welcome", struct { email: []const u8 });
///
///     pub fn setup(job: *SendWelcome.Setup) !void {
///         job.setHandler(send);
///     }
pub fn Job(comptime name: []const u8, comptime Payload: type) type {
    return struct {
        pub const Setup = JobSetup(name, Payload);

        /// `payload` is copied, so it can point into the arena of a request
        pub fn enqueue(payload: Payload, options: EnqueueOptions) QueryError!void {
            return enqueueOn(null, name, payload, options);
        }

        /// `conn` is `tx.conn` or `db.<group>.conn()`
        pub fn in(conn: *DatabaseConnection) JobQueue(name, Payload) {
            return .{ .conn = conn };
        }

        /// Stops all jobs with this key and waits until they are finished with their failure handlers.
        /// Must not be called from a job with this key.
        pub fn cancel(key: []const u8) error{QueryFailed}!void {
            return cancelByKey(name, key);
        }

        /// The last job with this key. Without `durable` finished ones are not found.
        pub fn find(arena: Allocator, key: []const u8) error{ QueryFailed, OutOfMemory }!?JobInfo {
            return findByKey(arena, name, key);
        }
    };
}

/// A job with steps, `State` is passed between them and saved after each one. All its fields need
/// default values.
pub fn StepJob(comptime name: []const u8, comptime Payload: type, comptime State: type) type {
    return struct {
        pub const Setup = StepJobSetup(name, Payload, State);

        /// `payload` is copied, so it can point into the arena of a request
        pub fn enqueue(payload: Payload, options: EnqueueOptions) QueryError!void {
            return enqueueOn(null, name, payload, options);
        }

        /// `conn` is `tx.conn` or `db.<group>.conn()`
        pub fn in(conn: *DatabaseConnection) JobQueue(name, Payload) {
            return .{ .conn = conn };
        }

        /// Stops all jobs with this key and waits until they are finished with their failure handlers.
        /// Must not be called from a job with this key.
        pub fn cancel(key: []const u8) error{QueryFailed}!void {
            return cancelByKey(name, key);
        }

        /// The last job with this key. Without `durable` finished ones are not found.
        pub fn find(arena: Allocator, key: []const u8) error{ QueryFailed, OutOfMemory }!?JobInfo {
            return findByKey(arena, name, key);
        }
    };
}

fn enqueueOn(conn: ?*DatabaseConnection, comptime name: []const u8, payload: anytype, options: EnqueueOptions) QueryError!void {
    const text = dump(common.ra, payload) catch |failure| diag.oom(failure);
    defer common.ra.free(text);

    try checkQuery(job_enqueue(conn, .from(module_name), .from(name), .from(options.key), .from(text)));
}

fn cancelByKey(comptime name: []const u8, key: []const u8) error{QueryFailed}!void {
    if (!job_cancel(.from(module_name), .from(name), .from(key))) return error.QueryFailed;
}

pub const JobStatus = enum {
    queued,
    running,
    /// The failure handler is not finished yet
    failing,
    done,
    failed,
    canceled,
};

pub const JobInfo = struct {
    status: JobStatus,
    /// The current or the last step, empty for a job in the queue
    step: []const u8,
    /// Progress of the step
    percent: u8,
    failure: ?JobFailure,
};

fn findByKey(arena: Allocator, comptime name: []const u8, key: []const u8) error{ QueryFailed, OutOfMemory }!?JobInfo {
    var found: ?*Json = null;
    if (!job_find(.from(module_name), .from(name), .from(key), &found)) return error.QueryFailed;

    const json = found orelse return null;
    defer json.deinit();

    const text = json.dump();
    defer common.strDeinit(text);
    return std.json.parseFromSliceLeaky(JobInfo, arena, std.mem.span(text), .{ .allocate = .alloc_always }) catch |failure| switch (failure) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

pub const JobFailure = struct {
    /// From `ctx.reject`, or one of `Timeout`, `Canceled`, `Interrupted`, `Internal`
    type: []const u8,
    message: []const u8,
    step: []const u8,
};

pub const JobContext = opaque {
    /// Freed after the call of the function that has got this context
    pub fn arena(self: *JobContext) Allocator {
        const existing: *std.heap.ArenaAllocator = @ptrCast(@alignCast(job_context_get_local(self).?));
        return existing.allocator();
    }

    /// Long work has to call it from time to time and return the error. Works in any thread.
    pub fn check(self: *const JobContext) error{ Canceled, Timeout }!void {
        return switch (job_context_check(self)) {
            0 => {},
            2 => error.Timeout,
            else => error.Canceled,
        };
    }

    /// The job fails without other attempts: `return ctx.reject(.{ ... })`
    pub fn reject(self: *JobContext, problem: Problem) error{Reported} {
        job_context_reject(self, .from(problem.type), .from(problem.message));
        return error.Reported;
    }

    pub const Problem = struct { type: []const u8, message: []const u8 };

    /// 0..100 of the current step, saved not more than once a second
    pub fn setProgress(self: *JobContext, percent: u8) void {
        job_context_set_progress(self, percent);
    }

    fn failure(self: *const JobContext) JobFailure {
        var view: FailureView = undefined;
        std.debug.assert(job_context_failure(self, &view));
        return .{ .type = view.type.slice(), .message = view.message.slice(), .step = view.step.slice() };
    }
};

fn wrap(comptime Payload: type, comptime State: type, comptime handler: *const fn (*JobContext, Payload, *State) anyerror!void) HandlerC {
    return struct {
        fn call(ctx: *JobContext) callconv(.c) HandlerResult {
            var arena: std.heap.ArenaAllocator = .init(common.ra);
            defer arena.deinit();
            job_context_set_local(ctx, &arena);
            defer job_context_set_local(ctx, null);

            const payload = parse(Payload, arena.allocator(), job_context_payload(ctx).slice()) catch |failure|
                return unusable(ctx, "payload", failure);
            const state_text = job_context_state(ctx).slice();
            var state: State = if (State == void or state_text.len == 0)
                if (State == void) {} else .{}
            else
                parse(State, arena.allocator(), state_text) catch |failure| return unusable(ctx, "state", failure);

            const result = handler(ctx, payload, &state);

            // After an error too: `undo` and other attempts may need it
            if (State != void) {
                const text = dump(arena.allocator(), state) catch |failure| diag.oom(failure);
                job_context_set_state(ctx, .from(text));
            }

            if (result) |_| return .ok else |failure| {
                if (failure != error.Reported) job_context_set_error(ctx, .from(@errorName(failure)));
                return .failed;
            }
        }

        fn unusable(ctx: *JobContext, comptime what: []const u8, failure: anyerror) HandlerResult {
            var buffer: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "the stored " ++ what ++ " does not match its type: {t}", .{failure}) catch what;
            job_context_set_error(ctx, .from(text));
            return .unusable;
        }
    }.call;
}

fn dump(allocator: Allocator, value: anytype) Allocator.Error![]const u8 {
    if (@TypeOf(value) == void) return allocator.dupe(u8, "null");
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

fn parse(comptime T: type, arena: Allocator, text: []const u8) !T {
    if (T == void) return;
    // A field could be deleted from the type while the job was in the queue
    return std.json.parseFromSliceLeaky(T, arena, text, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

test "payload and state survive a restart" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const Time = @import("./time.zig").Time;
    const Payload = struct { name: []const u8, at: Time, kind: enum { a, b } = .a, size: ?u64 = null };
    const value: Payload = .{ .name = "\xff \"я\"", .at = .fromSeconds(-5), .kind = .b, .size = std.math.maxInt(u64) };

    const text = try dump(arena.allocator(), value);
    try std.testing.expectEqualDeep(value, try parse(Payload, arena.allocator(), text));

    const old = "{\"name\":\"a\",\"at\":{\"micros\":1},\"deleted\":true}";
    try std.testing.expectEqual(null, (try parse(Payload, arena.allocator(), old)).size);
    try std.testing.expectError(error.MissingField, parse(Payload, arena.allocator(), "{}"));
    try parse(void, arena.allocator(), try dump(arena.allocator(), {}));
}
