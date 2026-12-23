const std = @import("std");

const common = @import("./common.zig");
const c_str = common.c_str;

const Json = @import("./json.zig").Json;
const HttpCode = @import("./codes.zig").HttpCode;

const entity = @import("./entity.zig");
const HttpContext = entity.HttpContext;
const HttpMethod = entity.HttpMethod;
const Response = entity.Response;

pub const ActionHandler = *const fn (*HttpContext) anyerror!void;
const ActionHandlerC = *const fn (*HttpContext) callconv(.c) ?*Response;
extern "C" fn router_register(router: *Router, pattern: c_str, action: ActionHandlerC) callconv(.c) void;
extern "C" fn router_register_method(router: *Router, method: HttpMethod, pattern: c_str, action: ActionHandlerC) callconv(.c) void;

fn wrapAction(comptime action: ActionHandler) ActionHandlerC {
    return struct {
        fn call(ctx: *HttpContext) callconv(.c) ?*Response {
            defer ctx.dropMeta();

            action(ctx) catch |err| {
                if (err == error.ValidationError or err == error.ClientGone) {
                    return null;
                }

                ctx.send(.{
                    .code = HttpCode.internal_server_error,
                    .json = .{ .type = "InternalError" },
                });
            };

            return null;
        }
    }.call;
}

pub const MiddlewareFn = *const fn (*HttpContext) anyerror!MiddlewareResult;
const MiddlewareFnC = *const fn (*HttpContext) callconv(.c) MiddlewareResult;
extern "C" fn router_use(router: *Router, pattern: c_str, action: MiddlewareFnC) callconv(.c) void;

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
                    if (err != error.ValidationError) {
                        ctx.send(.{
                            .code = HttpCode.internal_server_error,
                            .json = .{ .type = "InternalError" },
                        });
                    }

                    return .stop;
                };
            }
        };

        router_use(self, pattern, handler.call);
    }
};

pub const MiddlewareResult = enum(u8) {
    /// Continue execution of middleware chain
    next,
    /// Stop execution of middleware chain and call the action handler
    stop,
};
