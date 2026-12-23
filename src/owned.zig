const std = @import("std");

const common = @import("./common.zig");
const locals = @import("./locals.zig");

pub const Destroy = *const fn (*anyopaque) callconv(.c) void;

// `extern`: modules built separately share one list per request
const Node = extern struct {
    ptr: *anyopaque,
    destroy: Destroy,
    next: ?*Node,
};

pub const OwnedList = extern struct {
    pub const key = locals.reserved_prefix ++ "owned.v1";
    pub const fingerprint = locals.fingerprintOf(OwnedList);

    head: ?*Node = null,

    pub fn create() error{OutOfMemory}!*OwnedList {
        const list = try common.ra.create(OwnedList);
        list.* = .{};
        return list;
    }

    pub fn push(self: *OwnedList, ptr: *anyopaque, destroy: Destroy) error{OutOfMemory}!void {
        const node = try common.ra.create(Node);
        node.* = .{ .ptr = ptr, .destroy = destroy, .next = self.head };
        self.head = node;
    }

    pub fn destroyAll(raw: ?*anyopaque) callconv(.c) void {
        const self: *OwnedList = @ptrCast(@alignCast(raw.?));
        while (self.head) |node| {
            self.head = node.next;
            node.destroy(node.ptr);
            common.ra.destroy(node);
        }

        common.ra.destroy(self);
    }
};

pub fn destroyFn(comptime P: type) Destroy {
    const info = @typeInfo(P);
    if (info != .pointer or info.pointer.size != .one) {
        if (info == .@"struct" and @hasDecl(P, "moveTo")) {
            @compileError("Use `.moveTo(ctx)` instead of `ctx.own` for '" ++ @typeName(P) ++ "'");
        }

        @compileError("`ctx.own` takes a pointer to a value with `deinit`, got '" ++ @typeName(P) ++ "'");
    }

    return &struct {
        fn call(raw: *anyopaque) callconv(.c) void {
            const value: P = @ptrCast(@alignCast(raw));
            value.deinit();
        }
    }.call;
}
