const std = @import("std");
const testing = std.testing;

const Url = @import("./url.zig").Url;

fn withPath(path: []const u8) Url {
    return .{
        .text = "",
        .scheme = "https",
        .login = null,
        .host_text = "a.b",
        .host = .{ .name = "a.b" },
        .port = 443,
        .path = path,
        .query = null,
    };
}

test "decode" {
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("", try Url.decode("", &buffer));
    try testing.expectEqualStrings("a+b c/%2F", try Url.decode("a+b%20c%2f%252F", &buffer));
    try testing.expectEqualStrings("\xd1\x87\x00", try Url.decode("%D1%87%00", &buffer));

    for ([_][]const u8{ "%", "a%2", "%zz", "%+1", "%%41" }) |part| {
        try testing.expectError(error.InvalidEncoding, Url.decode(part, &buffer));
    }
}

test "decode into a small buffer" {
    var buffer: [2]u8 = undefined;
    try testing.expectEqualStrings("a ", try Url.decode("a%20", &buffer));
    try testing.expectError(error.NoSpaceLeft, Url.decode("abc", &buffer));
    try testing.expectError(error.NoSpaceLeft, Url.decode("ab%20", &buffer));
}

test "fileName" {
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("debian+12.qcow2", try withPath("/images/debian%2B12.qcow2").fileName(&buffer));
    try testing.expectEqualStrings("...", try withPath("/...").fileName(&buffer));

    for ([_][]const u8{ "", "/", "/a/", "/.", "/x/..", "/%2e%2E", "/a%2Fb", "/a%5Cb", "/a%0a", "/a%00", "/a%zz", "/a%" }) |path| {
        try testing.expectError(error.NoFileName, withPath(path).fileName(&buffer));
    }

    try testing.expectError(error.NoSpaceLeft, withPath("/abc").fileName(buffer[0..2]));
}
