const std = @import("std");

const rate_limit = @import("./rate_limit.zig");

fn expectEqual(expected: bool, a: anytype, b: anytype) !void {
    var a_buffer: [256]u8 = undefined;
    var b_buffer: [256]u8 = undefined;
    const a_key = a_buffer[0..rate_limit.keySize(a)];
    const b_key = b_buffer[0..rate_limit.keySize(b)];
    rate_limit.writeKey(a_key, a);
    rate_limit.writeKey(b_key, b);

    try std.testing.expectEqual(expected, std.mem.eql(u8, a_key, b_key));
}

const Method = enum { ping, mtr };

test "the same values" {
    const method: Method = .mtr;
    const id: u32 = 42;
    const name: []const u8 = "export";

    try expectEqual(true, .{}, .{});
    try expectEqual(true, .{ method, id, name }, .{ Method.mtr, 42, "export" });
    try expectEqual(true, .{@as(i64, -1)}, .{-1});
}

test "different values" {
    try expectEqual(false, .{Method.ping}, .{Method.mtr});
    try expectEqual(false, .{ "ab", "c" }, .{ "a", "bc" });
    try expectEqual(false, .{ "a", "" }, .{"a"});
    try expectEqual(false, .{ "export", 1 }, .{ "export", 2 });
    try expectEqual(false, .{@as(u64, std.math.maxInt(u64))}, .{-1});
}
