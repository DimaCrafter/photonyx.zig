const std = @import("std");

const common = @import("./common.zig");
pub const ra = common.ra;
pub const Slice = common.Slice;

const string = @import("./string.zig");
pub const Str = string.Str;
pub const OptStr = string.OptStr;
pub const String = string.String;

pub const Time = @import("./Time.zig");
pub const Url = @import("./Url.zig");
pub const net = @import("./net.zig");

pub const HttpCode = @import("./codes.zig").HttpCode;
pub const Json = @import("./json.zig").Json;
pub const pick = @import("./json.zig").pick;

const entity = @import("./entity.zig");
pub const HttpContext = entity.HttpContext;
pub const HttpHeaders = entity.HttpHeaders;
pub const HttpMethod = entity.HttpMethod;
pub const ResponseStream = entity.ResponseStream;
pub const SseStream = entity.SseStream;
pub const Response = entity.Response;
pub const Request = entity.Request;

const router = @import("./router.zig");
pub const ActionHandler = router.ActionHandler;
pub const MiddlewareFn = router.MiddlewareFn;
pub const Router = router.Router;
pub const MiddlewareResult = router.MiddlewareResult;
pub const RateLimit = @import("./rate_limit.zig").RateLimit;

const jobs = @import("./jobs.zig");
pub const Job = jobs.Job;
pub const StepJob = jobs.StepJob;
pub const Jobs = jobs.Jobs;
pub const JobContext = jobs.JobContext;
pub const JobFailure = jobs.JobFailure;
pub const JobInfo = jobs.JobInfo;
pub const JobStatus = jobs.JobStatus;

pub const utils = @import("./utils.zig");
pub const validator = @import("./validator/index.zig");
pub const meta = @import("./meta.zig");
pub const models = @import("./models/index.zig");

pub const Error = @import("./Error.zig");
pub const Problem = @import("./Problem.zig");

const diag = @import("./diag.zig");

pub const log = struct {
    pub const debug = diag.debug;
    pub const info = diag.info;
    pub const ok = diag.ok;
    pub const warn = diag.warn;
    pub const err = diag.err;
};

pub fn err(comptime format: []const u8, args: anytype) Error {
    return .init(ra, format, args);
}

/// Sends `std.log` to the Photonyx log: `pub const std_options = p.std_options;` in the root file
pub const std_options: std.Options = .{ .logFn = diag.stdLog };

const _config = @import("./config.zig");
// Using `undefined` is safe here because `init_module` is the module's entrypoint
pub var config: *const _config.Config = undefined;

var threaded: std.Io.Threaded = undefined;

pub fn io() std.Io {
    return threaded.io();
}

export fn init_module(name: common.Slice(u8)) void {
    diag.setModule(name);
    entity.setModule(name.intoNative());
    jobs.setModule(name.intoNative());
    config = _config.Config.borrow();
    threaded = std.Io.Threaded.init(ra, .{});
}

comptime {
    const module = @import("root");
    if (@hasDecl(module, "startup")) {
        const info = @typeInfo(@TypeOf(module.startup)).@"fn";
        // Otherwise the module exports it itself
        if (std.meta.activeTag(info.attrs.@"callconv") == .auto) {
            @export(&startModule, .{ .name = "startup" });
        }
    }
}

fn startModule() callconv(.c) void {
    const result: anyerror!void = @import("root").startup();
    result catch |failure| {
        if (failure != error.Reported) diag.err("Start module", failure);
        std.process.exit(1);
    };
}
