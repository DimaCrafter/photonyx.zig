const std = @import("std");
const IpAddress = std.Io.net.IpAddress;

const net = @import("./net.zig");

fn expectText(expected: []const u8, text: []const u8, port: u16) !void {
    var buffer: [64]u8 = undefined;
    const ip = try IpAddress.parse(text, port);
    try std.testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{net.fmt(ip)}));

    const copy = net.CIpAddress.fromNative(ip).intoNative();
    try std.testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buffer, "{f}", .{net.fmt(copy)}));
}

test "text without a port" {
    try expectText("1.2.3.4", "1.2.3.4", 0);
    try expectText("1.2.3.4", "1.2.3.4", 80);
    try expectText("2a0a:6044:6201:ffff::", "2a0a:6044:6201:ffff:0::", 0);
    try expectText("2001:db8::1", "2001:0DB8::1", 443);
    try expectText("1234:5678:9abc:def0:1234:5678:9abc:def0", "1234:5678:9abc:def0:1234:5678:9abc:def0", 0);
}
