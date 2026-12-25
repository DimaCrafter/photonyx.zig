const std = @import("std");

const string = @import("./string.zig");

pub const reserved_prefix = "px.";

/// Key of the local value: `T.local_key` when the type declares it, `@typeName(T)` otherwise.
/// `local_key` has the form `<domain>.<entity>.v<N>`, for example `auth.user.v1`.
pub fn keyOf(comptime T: type) []const u8 {
    assertLocalType(T);

    switch (@typeInfo(T)) {
        .@"struct", .@"union" => {
            if (@hasDecl(T, "local_key")) {
                const key: []const u8 = T.local_key;
                assertKey(T, key);
                return key;
            }
        },
        else => {},
    }

    return @typeName(T);
}

pub fn fingerprintOf(comptime T: type) u64 {
    assertLocalType(T);

    @setEvalBranchQuota(200_000);
    return hashType(T, fnv_offset);
}

/// Compile error unless `T` is a primitive or an `extern` type built from such types
pub fn assertLocalType(comptime T: type) void {
    switch (@typeInfo(T)) {
        .int, .float, .bool => {},
        .@"enum" => {},
        .array => |a| assertLocalType(a.child),
        .optional => |o| {
            if (@typeInfo(o.child) != .pointer) {
                @compileError("locals: `" ++ @typeName(T) ++ "` is not allowed, an optional must hold a pointer");
            }
        },
        .pointer => |p| {
            if (p.size == .slice) {
                @compileError("locals: `" ++ @typeName(T) ++ "` is a slice and has no stable layout, use `p.Str` for text or `p.Slice(T)`");
            }
        },
        .@"struct" => |s| {
            if (T == string.String) {
                @compileError("locals: `p.String` owns its memory and would leak, store `p.Str`: `ctx.own(string)` returns it");
            }

            if (s.layout != .@"extern") {
                @compileError("locals: `" ++ @typeName(T) ++ "` must be an `extern struct`, other layouts are not stable between modules");
            }

            inline for (s.field_types) |field_type| {
                assertLocalType(field_type);
            }
        },
        .@"union" => |u| {
            if (u.layout != .@"extern") {
                @compileError("locals: `" ++ @typeName(T) ++ "` must be an `extern union`, other layouts are not stable between modules");
            }

            inline for (u.field_types) |field_type| {
                assertLocalType(field_type);
            }
        },
        else => @compileError("locals: `" ++ @typeName(T) ++ "` must be a primitive or an `extern struct`"),
    }
}

/// Compile error unless `key` looks like `<domain>.<entity>.v<N>` and is not reserved
fn assertKey(comptime T: type, comptime key: []const u8) void {
    const name = @typeName(T);

    if (std.mem.startsWith(u8, key, reserved_prefix)) {
        @compileError("locals: `" ++ name ++ ".local_key` = \"" ++ key ++ "\" uses the prefix `px.`, which is reserved for the core");
    }

    var segments: usize = 0;
    var it = std.mem.splitScalar(u8, key, '.');
    var last: []const u8 = "";
    while (it.next()) |segment| {
        if (segment.len == 0) {
            @compileError("locals: `" ++ name ++ ".local_key` = \"" ++ key ++ "\" has an empty segment");
        }

        for (segment) |c| {
            const allowed = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
            if (!allowed) {
                @compileError("locals: `" ++ name ++ ".local_key` = \"" ++ key ++ "\" may contain only a-z, 0-9, `.` and `-`");
            }
        }

        segments += 1;
        last = segment;
    }

    var version_ok = segments >= 3 and last.len >= 2 and last[0] == 'v' and last[1] != '0';
    if (version_ok) {
        for (last[1..]) |c| {
            if (c < '0' or c > '9') version_ok = false;
        }
    }

    if (!version_ok) {
        @compileError("locals: `" ++ name ++ ".local_key` = \"" ++ key ++ "\" must look like `<domain>.<entity>.v<N>`, for example `auth.user.v1`");
    }
}

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

fn mixBytes(h: u64, bytes: []const u8) u64 {
    var x = h;
    for (bytes) |b| {
        x ^= b;
        x *%= fnv_prime;
    }
    return x;
}

fn mixInt(h: u64, value: u64) u64 {
    return mixBytes(h, &std.mem.toBytes(std.mem.nativeToLittle(u64, value)));
}

fn mixSigned(h: u64, value: anytype) u64 {
    return mixInt(h, @bitCast(@as(i64, @intCast(value))));
}

fn hashType(comptime T: type, h0: u64) u64 {
    var h = mixInt(h0, @sizeOf(T));
    h = mixInt(h, @alignOf(T));

    // Otherwise the hash is the same as of `Slice(T)`: pointers do not include the child type
    if (T == string.Str) return mixInt(h, 10);
    if (T == string.OptStr) return mixInt(h, 11);

    switch (@typeInfo(T)) {
        .int => |i| {
            h = mixInt(h, 1);
            h = mixInt(h, @backingInt(i.signedness));
            h = mixInt(h, i.bits);
        },
        .float => |f| {
            h = mixInt(h, 2);
            h = mixInt(h, f.bits);
        },
        .bool => h = mixInt(h, 3),
        .@"enum" => |e| {
            h = mixInt(h, 4);
            h = hashType(e.tag_type, h);
            inline for (e.field_names, e.field_values) |name, value| {
                h = mixBytes(h, name);
                h = mixSigned(h, value);
            }
        },
        .array => |a| {
            h = mixInt(h, 5);
            h = mixInt(h, a.len);
            h = hashType(a.child, h);
        },
        .optional => |o| {
            h = mixInt(h, 6);
            h = mixInt(h, @backingInt(@typeInfo(o.child).pointer.size));
        },
        .pointer => |p| {
            h = mixInt(h, 7);
            h = mixInt(h, @backingInt(p.size));
            h = mixInt(h, @intFromBool(p.attrs.@"const"));
        },
        .@"struct" => |s| {
            h = mixInt(h, 8);
            inline for (s.field_names, s.field_types) |name, field_type| {
                h = mixBytes(h, name);
                h = mixInt(h, @offsetOf(T, name));
                h = hashType(field_type, h);
            }
        },
        .@"union" => |u| {
            h = mixInt(h, 9);
            inline for (u.field_names, u.field_types) |name, field_type| {
                h = mixBytes(h, name);
                h = hashType(field_type, h);
            }
        },
        else => unreachable,
    }

    return h;
}

/// Whether the type has `deinit(*T)` that the core must call before freeing the value
pub fn hasDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "deinit"),
        else => false,
    };
}

const testing = std.testing;

const User = extern struct {
    pub const local_key = "auth.user.v1";

    id: u64,
    group: u8,
};

const Account = extern struct {
    id: u64,
    group: u8,
};

const UserV2 = extern struct {
    id: u64,
    group: u8,
    flags: u8,
};

const Renamed = extern struct {
    id: u64,
    role: u8,
};

test "key is local_key when declared, type name otherwise" {
    try testing.expectEqualStrings("auth.user.v1", comptime keyOf(User));
    try testing.expectEqualStrings(@typeName(Account), comptime keyOf(Account));
}

test "fingerprint depends on the layout, not on the type name" {
    try testing.expectEqual(comptime fingerprintOf(User), comptime fingerprintOf(Account));
    try testing.expect(comptime fingerprintOf(User) != fingerprintOf(UserV2));
    try testing.expect(comptime fingerprintOf(User) != fingerprintOf(Renamed));
}

test "fingerprint tells nested layouts apart" {
    const A = extern struct { user: User };
    const B = extern struct { user: UserV2 };
    try testing.expect(comptime fingerprintOf(A) != fingerprintOf(B));
}

test "fingerprint of primitives and arrays" {
    try testing.expect(comptime fingerprintOf(u32) != fingerprintOf(i32));
    try testing.expect(comptime fingerprintOf([4]u8) != fingerprintOf([8]u8));
    try testing.expect(comptime fingerprintOf(*const u8) != fingerprintOf(*u8));
}

test "fingerprint tells strings from slices" {
    const Slice = @import("./common.zig").Slice;
    try testing.expect(comptime fingerprintOf(string.Str) != fingerprintOf(Slice(u8)));
    try testing.expect(comptime fingerprintOf(string.Str) != fingerprintOf(string.OptStr));
}

test "extern types with pointers and enums are accepted" {
    const Mode = enum(u8) { a, b };
    const T = extern struct { ptr: ?*const u8, len: usize, mode: Mode, tag: [3]u8 };
    comptime assertLocalType(T);
    _ = comptime fingerprintOf(T);
}

test "deinit detection" {
    const WithDeinit = extern struct {
        value: u8,

        pub fn deinit(self: *@This()) void {
            _ = self;
        }
    };

    try testing.expect(comptime hasDeinit(WithDeinit));
    try testing.expect(!comptime hasDeinit(User));
    try testing.expect(!comptime hasDeinit(u8));
}
