const std = @import("std");

const common = @import("./common.zig");
const locals = @import("./locals.zig");
const string = @import("./string.zig");
const String = string.String;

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

/// `ctx.own` of `String` gives `Str`: the owner is the request
pub fn Owned(comptime T: type) type {
    if (T == String) return string.Str;
    if (T == ?String) return ?string.Str;
    return T;
}

/// `Destroy` gets only a pointer, so the length is kept in a separate allocation
pub fn SliceBox(comptime S: type) type {
    return struct {
        memory: S,

        pub fn create(memory: S) error{OutOfMemory}!*@This() {
            const self = try common.ra.create(@This());
            self.* = .{ .memory = memory };
            return self;
        }

        pub fn destroy(raw: *anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            common.ra.free(self.memory);
            common.ra.destroy(self);
        }
    };
}

pub fn destroyFn(comptime P: type) Destroy {
    const info = @typeInfo(P);
    if (P == *String or P == *const String) {
        @compileError("Pass `p.String` to `ctx.own` by value: the variable does not live until the request end");
    }

    if (info != .pointer or info.pointer.size != .one) {
        if (info == .@"struct" and @hasDecl(P, "moveTo")) {
            @compileError("Use `.moveTo(ctx)` instead of `ctx.own` for '" ++ @typeName(P) ++ "'");
        }

        @compileError("`ctx.own` takes a pointer to a value with `deinit` or a slice allocated with `p.ra`, got '" ++ @typeName(P) ++ "'");
    }

    return &struct {
        fn call(raw: *anyopaque) callconv(.c) void {
            const value: P = @ptrCast(@alignCast(raw));
            value.deinit();
        }
    }.call;
}
