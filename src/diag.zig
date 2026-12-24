const std = @import("std");
const builtin = @import("builtin");

const common = @import("./common.zig");
const Slice = common.Slice;
const Error = @import("./error.zig").Error;
const HttpContext = @import("./entity.zig").HttpContext;

const Level = enum(u8) { debug, info, ok, warn, err };

extern "C" fn log_write(module: Slice(u8), level: Level, text: Slice(u8)) callconv(.c) void;
extern "C" fn log_error(module: Slice(u8), headline: Slice(u8), chain: Slice(Slice(u8)), details: Slice(Slice(u8))) callconv(.c) void;
extern "C" fn http_context_log_error(ctx: *const HttpContext, module: Slice(u8), headline: Slice(u8), chain: Slice(Slice(u8)), details: Slice(Slice(u8))) callconv(.c) void;

var module_name: Slice(u8) = .fromNative("");

/// `name` is owned by the core and lives as long as the module
pub fn setModule(name: Slice(u8)) void {
    module_name = name;
}

/// Removed from release builds
pub fn debug(comptime format: []const u8, args: anytype) void {
    if (builtin.mode == .debug) {
        write(.debug, format, args);
    }
}

pub fn info(comptime format: []const u8, args: anytype) void {
    write(.info, format, args);
}

pub fn ok(comptime format: []const u8, args: anytype) void {
    write(.ok, format, args);
}

pub fn warn(comptime format: []const u8, args: anytype) void {
    write(.warn, format, args);
}

/// `headline` is the action that failed.
/// `failure` is `p.Error`, which is freed here, or a Zig error.
pub fn err(headline: []const u8, failure: anytype) void {
    const chain = toError(failure);
    defer chain.deinit();

    std.mem.reverse(Slice(u8), chain.links.items);
    log_error(module_name, .fromNative(headline), .fromNative(chain.links.items), .fromNative(chain.details.items));
}

/// An empty `headline` is replaced with the method and the path of the request
pub fn requestErr(ctx: *const HttpContext, headline: []const u8, failure: anytype) void {
    const chain = toError(failure);
    defer chain.deinit();

    std.mem.reverse(Slice(u8), chain.links.items);
    http_context_log_error(ctx, module_name, .fromNative(headline), .fromNative(chain.links.items), .fromNative(chain.details.items));
}

pub fn toError(failure: anytype) Error {
    const T = @TypeOf(failure);
    if (T == Error) {
        return failure;
    }

    if (@typeInfo(T) != .error_set) {
        @compileError("Expected `p.Error` or a Zig error, got '" ++ @typeName(T) ++ "'");
    }

    return Error.init(common.ra, "{s}", .{@errorName(failure)});
}

fn write(level: Level, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(common.ra, format, args) catch |failure| oom(failure);
    defer common.ra.free(text);

    log_write(module_name, level, .fromNative(text));
}

pub fn oom(failure: anyerror) noreturn {
    // todo: handle out of memory
    log_write(module_name, .err, .fromNative(@errorName(failure)));
    std.process.exit(0xFF);
}

pub fn stdLog(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const own_level: Level = switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
    };

    write(own_level, prefix ++ format, args);
}
