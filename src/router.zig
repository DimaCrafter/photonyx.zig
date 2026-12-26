const std = @import("std");

const common = @import("./common.zig");
const c_str = common.c_str;

const diag = @import("./diag.zig");

const entity = @import("./entity.zig");
const HttpContext = entity.HttpContext;
const HttpMethod = entity.HttpMethod;
const Response = entity.Response;
const RateLimit = @import("./rate_limit.zig").RateLimit;

pub const ActionHandler = *const fn (*HttpContext) anyerror!void;
const ActionHandlerC = *const fn (*HttpContext) callconv(.c) ?*Response;
extern "C" fn router_register(router: *Router, pattern: c_str, action: ActionHandlerC) callconv(.c) void;
extern "C" fn router_register_method(router: *Router, method: HttpMethod, pattern: c_str, action: ActionHandlerC) callconv(.c) void;

fn answerFailure(ctx: *HttpContext, err: anyerror, link: ?[]const u8) void {
    // Already logged by `ctx.fail`
    if (err == error.Reported) {
        return;
    }

    const state = ctx.responseState();
    if (state == .failed or state == .client_gone) {
        return;
    }

    const failure = diag.toError(err);
    diag.requestErr(ctx, "", if (link) |text| failure.context(text) else failure);

    if (ctx.canRespond()) {
        ctx.sendInternalError();
    }
}

fn wrapAction(comptime action: ActionHandler) ActionHandlerC {
    return struct {
        fn call(ctx: *HttpContext) callconv(.c) ?*Response {
            action(ctx) catch |err| answerFailure(ctx, err, null);

            return null;
        }
    }.call;
}

pub const MiddlewareFn = *const fn (*HttpContext) anyerror!MiddlewareResult;
const MiddlewareFnC = *const fn (*HttpContext) callconv(.c) MiddlewareResult;
extern "C" fn router_use(router: *Router, pattern: c_str, action: MiddlewareFnC) callconv(.c) void;

extern "C" fn router_limit(router: *Router, pattern: c_str, max: u32, window_secs: u32) callconv(.c) void;

pub const Router = opaque {
    pub inline fn get(self: *Router, pattern: c_str, action: ActionHandler) void {
        router_register_method(self, .GET, pattern, wrapAction(action));
    }

    pub inline fn post(self: *Router, pattern: c_str, action: ActionHandler) void {
        router_register_method(self, .POST, pattern, wrapAction(action));
    }

    pub inline fn put(self: *Router, pattern: c_str, action: ActionHandler) void {
        router_register_method(self, .PUT, pattern, wrapAction(action));
    }

    pub inline fn patch(self: *Router, pattern: c_str, action: ActionHandler) void {
        router_register_method(self, .PATCH, pattern, wrapAction(action));
    }

    pub inline fn delete(self: *Router, pattern: c_str, action: ActionHandler) void {
        router_register_method(self, .DELETE, pattern, wrapAction(action));
    }

    pub inline fn any(self: *Router, pattern: c_str, action: ActionHandler) void {
        router_register(self, pattern, wrapAction(action));
    }

    pub inline fn use(self: *Router, pattern: c_str, middleware: MiddlewareFn) void {
        const handler = struct {
            fn call(ctx: *HttpContext) callconv(.c) MiddlewareResult {
                return middleware(ctx) catch |err| {
                    answerFailure(ctx, err, "middleware");
                    return .skip_rest;
                };
            }
        };

        router_use(self, pattern, handler.call);
    }

    /// Requests from one address to all paths that match `pattern`. The core checks it before
    /// middlewares and answers 429 itself.
    pub inline fn limit(self: *Router, pattern: c_str, options: RateLimit) void {
        router_limit(self, pattern, options.max, options.window_secs);
    }
};

pub const MiddlewareResult = enum(u8) {
    /// Continue the middleware chain, which ends anyway if there is an responce
    next,
    /// Skip the remaining middlewares of the group, the request itself goes on.
    /// Use `ctx.reject` to deny it.
    skip_rest,
};
