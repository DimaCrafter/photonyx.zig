const std = @import("std");
const testing = std.testing;
const IpAddress = std.Io.net.IpAddress;

const net = @import("./net.zig");
const Network = net.Network;
const Reader = @import("./reader.zig").Reader;

fn ip(text: []const u8) IpAddress {
    return net.parseIp(text).?;
}

fn expectText(expected: []const u8, address: IpAddress) !void {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{net.fmt(address)}));
}

test "parse" {
    for ([_][]const u8{
        "",      "example.com", "1.2.3",        "1.2.3.4.5",    "256.1.1.1", "127.0.0.01", "127.1",    "1.2.3.4:80",
        "[::1]", "::1/64",      "fe80::1%eth0", "fe80::1%25lo", "-c",        " 1.1.1.1",   "1.1.1.1.",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectEqual(null, net.parseIp(text));
    }

    try testing.expect(ip("::ffff:10.0.0.1") == .ip4);
}

test "text without a port" {
    try expectText("1.2.3.4", ip("1.2.3.4"));
    try expectText("1.2.3.4", ip("::ffff:1.2.3.4"));
    try expectText("2a0a:6044:6201:ffff::", ip("2a0a:6044:6201:ffff:0::"));
    try expectText("2001:db8::1", ip("2001:0DB8::1"));
    try expectText("1234:5678:9abc:def0:1234:5678:9abc:def0", ip("1234:5678:9abc:def0:1234:5678:9abc:def0"));

    var with_port = ip("1.2.3.4");
    with_port.setPort(80);
    try expectText("1.2.3.4", with_port);
}

test "public addresses" {
    for ([_][]const u8{
        "1.1.1.1",        "5.253.188.27",         "9.255.255.255",  "11.0.0.0",    "100.63.255.255",       "100.128.0.0",
        "151.101.2.132",  "172.15.255.255",       "172.32.0.0",     "192.0.1.1",   "192.169.0.0",          "198.17.0.1",
        "198.20.0.1",     "223.255.255.255",      "2a04:4e42::644", "2001:200::1", "2606:4700:4700::1111", "2a0a:6044:6201:ffff::",
        "::ffff:1.1.1.1", "2001:4860:4860::8888",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(net.isPublic(ip(text)));
    }
}

test "private and reserved addresses" {
    for ([_][]const u8{
        "0.0.0.0",         "0.1.2.3",         "10.0.0.1",        "100.64.0.1",       "100.127.255.255", "127.0.0.1",
        "127.255.255.254", "169.254.169.254", "172.16.0.1",      "172.31.255.255",   "192.0.0.8",       "192.0.2.1",
        "192.88.99.1",     "192.168.1.1",     "198.18.0.1",      "198.19.255.255",   "198.51.100.1",    "203.0.113.1",
        "224.0.0.1",       "240.0.0.1",       "255.255.255.255", "::",               "::1",             "fe80::1",
        "fc00::1",         "fd12::1",         "ff02::1",         "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::7f00:1",
        "::7f00:1",        "2001::1",         "2001:0:1::1",     "2001:db8::1",      "2002:7f00:1::1",  "3fff::1",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(!net.isPublic(ip(text)));
    }

    // Not from `parseIp`, which has already made it IPv4
    var bytes = @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff, 127, 0, 0, 1 };
    try testing.expect(!net.isPublic(.{ .ip6 = .{ .bytes = bytes, .port = 0 } }));
    bytes[12] = 1;
    try testing.expect(net.isPublic(.{ .ip6 = .{ .bytes = bytes, .port = 0 } }));
}

test "networks" {
    const allowed = [_]Network{ try .parse("10.1.2.3/16"), try .parse("192.168.5.7"), try .parse("fd00:1::/32"), try .parse("172.16.0.0/13") };
    for ([_][]const u8{ "10.1.200.3", "::ffff:10.1.200.3", "192.168.5.7", "fd00:1::5", "172.23.255.255", "1.1.1.1" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(net.isAllowed(ip(text), &allowed));
    }
    for ([_][]const u8{ "10.2.0.1", "192.168.5.8", "127.0.0.1", "fd00:2::5", "172.24.0.0", "::1" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expect(!net.isAllowed(ip(text), &allowed));
    }

    try testing.expect((try Network.parse("0.0.0.0/0")).contains(ip("8.8.8.8")));
    try testing.expect(!(try Network.parse("0.0.0.0/0")).contains(ip("2001:db8::1")));

    for ([_][]const u8{ "", "/8", "10.0.0.0/33", "10.0.0/8", "example.org", "10.0.0.0/", "10.0.0.0/+8", "10.0.0.0/8/8", "::/129", "::ffff:10.0.0.0/104" }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectError(error.InvalidNetwork, Network.parse(text));
    }
}

test "networks from JSON" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const T = struct { networks: []const Network = &.{} };

    var good: Reader = .init(arena.allocator(), "{\"networks\": [\"10.1.0.0/16\", \"::1\"]}", .{ .ignore_unknown_fields = true, .strict_types = true });
    const value = try good.parse(T);
    try testing.expectEqual(2, value.networks.len);
    try testing.expect(value.networks[0].contains(ip("10.1.0.1")));

    var bad: Reader = .init(arena.allocator(), "{\"networks\": [\"10.1.0.0/16\", \"10.0.0.0/40\", 5]}", .{ .ignore_unknown_fields = true, .strict_types = true });
    try testing.expect(std.meta.isError(bad.parse(T)));
    try testing.expectEqual(2, bad.problems.items.len);
    try testing.expectEqualStrings(Network.problem.message, bad.problems.items[0].message);
    try testing.expectEqualStrings("expected a string, got a number", bad.problems.items[1].message);
}

test "a name with allowed and forbidden addresses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = [_]IpAddress{ ip("1.1.1.1"), ip("10.0.0.5"), ip("2606:4700:4700::1111") };

    try expectText("10.0.0.5", (try net.filter(a, &found, .{})).forbidden);

    const rest = (try net.filter(a, &found, .{ .mixed = .skip })).addresses;
    try testing.expectEqual(2, rest.len);
    try expectText("1.1.1.1", rest[0]);

    const internal = [_]Network{try .parse("10.0.0.0/8")};
    try testing.expectEqual(3, (try net.filter(a, &found, .{ .allow = &internal })).addresses.len);
    try testing.expectEqual(1, (try net.filter(a, &found, .{ .allow = &internal, .family = .ip6 })).addresses.len);

    // A forbidden address counts even if its family is not needed
    try expectText("10.0.0.5", (try net.filter(a, &found, .{ .family = .ip6 })).forbidden);
    try expectText("10.0.0.5", (try net.filter(a, found[1..2], .{ .mixed = .skip })).forbidden);
    try testing.expect(try net.filter(a, found[0..1], .{ .family = .ip6 }) == .not_found);
    try testing.expect(try net.filter(a, &.{}, .{}) == .not_found);
}

test "many addresses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const found: [40]IpAddress = @splat(ip("1.1.1.1"));
    try testing.expectEqual(40, (try net.filter(arena.allocator(), &found, .{})).addresses.len);
}

test "resolve" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectText("1.1.1.1", (try net.resolve(a, "1.1.1.1", .{})).addresses[0]);
    try expectText("8.8.8.8", (try net.resolve(a, "::ffff:8.8.8.8", .{ .family = .ip4 })).addresses[0]);
    try expectText("::1", (try net.resolve(a, "::1", .{})).forbidden);
    try testing.expect(try net.resolve(a, "1.1.1.1", .{ .family = .ip6 }) == .not_found);

    // From /etc/hosts
    try testing.expect(try net.resolve(a, "localhost", .{}) == .forbidden);
    const loopback = [_]Network{try .parse("127.0.0.0/8")};
    try expectText("127.0.0.1", (try net.resolve(a, "localhost", .{ .family = .ip4, .allow = &loopback })).addresses[0]);

    for ([_][]const u8{ "", "127.1", "2130706433", "0x7f000001", "a;b.example.com", "a b", "fe80::1%lo", "a..b" }) |host| {
        errdefer std.debug.print("{s}\n", .{host});
        try testing.expect(try net.resolve(a, host, .{}) == .not_found);
    }
}
