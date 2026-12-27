const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Allocator = std.mem.Allocator;
const IpAddress = std.Io.net.IpAddress;

const p = @import("photonyx");
const Network = p.net.Network;

// Checks of functions that call the core but do not need a request.
// `GET /in-core` runs all of them.

fn ip(text: []const u8) IpAddress {
    return p.net.parseIp(text).?;
}

fn expectIp(expected: []const u8, address: IpAddress) !void {
    var buffer: [64]u8 = undefined;
    try expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{p.net.fmt(address)}));
}

pub fn parseIp(_: Allocator) !void {
    try expectIp("1.2.3.4", ip("1.2.3.4"));
    try expectIp("2001:db8::1", ip("2001:db8::1"));
    try expectIp("10.0.0.1", ip("::ffff:10.0.0.1"));
    try expectEqual(null, p.net.parseIp("127.1"));
    try expectEqual(null, p.net.parseIp("fe80::1%eth0"));
}

pub fn publicAddresses(_: Allocator) !void {
    try expect(p.net.isPublic(ip("1.1.1.1")));
    try expect(p.net.isPublic(ip("2606:4700:4700::1111")));
    try expect(!p.net.isPublic(ip("10.1.0.1")));

    // Not from `parseIp`, which has already made it IPv4
    const mapped = @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff, 127, 0, 0, 1 };
    try expect(!p.net.isPublic(.{ .ip6 = .{ .bytes = mapped, .port = 0 } }));
}

pub fn networks(_: Allocator) !void {
    const allowed = [_]Network{ try .parse("10.1.2.3/16"), try .parse("fd00::/8") };
    try expect(allowed[0].contains(ip("10.1.200.3")));
    try expect(!allowed[0].contains(ip("10.2.0.1")));
    try expect(p.net.isAllowed(ip("fd12::1"), &allowed));
    try expect(p.net.isAllowed(ip("1.1.1.1"), &allowed));
    try expect(!p.net.isAllowed(ip("10.2.0.1"), &allowed));
    try std.testing.expectError(error.InvalidNetwork, Network.parse("10.0.0.0/33"));

    const impossible: Network = .{ .address = .fromNative(ip("1.1.1.1")), .prefix = 200 };
    try expect(!impossible.contains(ip("1.1.1.1")));
}

pub fn resolve(arena: Allocator) !void {
    const loopback = [_]Network{try .parse("127.0.0.0/8")};
    try expectIp("127.0.0.1", (try p.net.resolve(arena, "localhost", .{ .family = .ip4, .allow = &loopback })).addresses[0]);
    try expect(try p.net.resolve(arena, "localhost", .{}) == .forbidden);
    try expectIp("8.8.8.8", (try p.net.resolve(arena, "::ffff:8.8.8.8", .{})).addresses[0]);
    try expectIp("::1", (try p.net.resolve(arena, "::1", .{})).forbidden);
    try expect(try p.net.resolve(arena, "1.1.1.1", .{ .family = .ip6 }) == .not_found);
    try expect(try p.net.resolve(arena, "2130706433", .{}) == .not_found);
    try expect(try p.net.resolve(arena, "\xff\xfe", .{}) == .not_found);
}

pub fn urlParts(_: Allocator) !void {
    const url = try p.Url.parse("HTTPS://u:p@cdn.example.org:8443/a%2Fb?x=/y#z", .{ .login = true });
    try expectEqualStrings("https", url.scheme);
    try expectEqualStrings("u:p", url.login.?);
    try expectEqualStrings("cdn.example.org", url.host.name);
    try expectEqual(8443, url.port);
    try expectEqualStrings("/a%2Fb", url.path);
    try expectEqualStrings("x=/y", url.query.?);

    var buffer: [16]u8 = undefined;
    const file = try p.Url.parse("https://a.b/c/d%2B1.txt?x=/y#/z", .{});
    try expectEqualStrings("d+1.txt", try file.fileName(&buffer));
}

pub fn urlHosts(_: Allocator) !void {
    const bare = try p.Url.parse("http://10.0.0.1", .{});
    try expectEqual([4]u8{ 10, 0, 0, 1 }, bare.host.ip4);
    try expectEqual(80, bare.port);
    try expectEqualStrings("", bare.path);
    try expectEqual(null, bare.query);
    try expectEqual(null, bare.login);

    const ip6 = try p.Url.parse("https://[::1]/", .{});
    try expectEqualStrings("::1", ip6.host_text);
    try expectEqual(1, ip6.host.ip6[15]);

    try expectEqual(null, (try p.Url.parse("myapp://callback", .{ .schemes = &.{"myapp"} })).port);
}

pub fn urlOptions(_: Allocator) !void {
    try std.testing.expectError(error.InvalidUrl, p.Url.parse("https://127.1/", .{}));
    try std.testing.expectError(error.InvalidUrl, p.Url.parse("https://u:p@a.b/", .{}));
    try std.testing.expectError(error.InvalidUrl, p.Url.parse("http://a.b/", .{ .schemes = &.{"https"} }));
    try std.testing.expectError(error.InvalidUrl, p.Url.parse("http://a.b/", .{ .max = 10 }));
}
