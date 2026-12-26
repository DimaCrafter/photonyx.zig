const std = @import("std");
const testing = std.testing;

const Json = @import("./json.zig").Json;

/// Absolute URL, all parts point into `text`
pub const Url = struct {
    text: []const u8,
    /// As written in `Options.schemes`
    scheme: []const u8,
    /// `user:password` as in the URL
    login: ?[]const u8,
    /// As in the URL, IPv6 without brackets
    host_text: []const u8,
    host: Host,
    /// From the URL or the usual one of `http` and `https`
    port: ?u16,
    /// As in the URL, not percent-decoded, can be empty
    path: []const u8,
    /// Without `?`, not percent-decoded
    query: ?[]const u8,

    pub const Host = union(enum) {
        name: []const u8,
        ip4: [4]u8,
        ip6: [16]u8,
    };

    pub const Options = struct {
        /// In lower case
        schemes: []const []const u8 = &.{ "http", "https" },
        /// In bytes
        max: usize = 2048,
        /// Allows `user:password@`
        login: bool = false,
    };

    /// `text` is usually parsed again by a client, so everything that
    /// parsers may understand in different ways is rejected here
    pub fn parse(text: []const u8, options: Options) error{InvalidUrl}!Url {
        if (text.len > options.max) return error.InvalidUrl;
        for (text) |char| {
            if (char <= ' ' or char >= 0x7f) return error.InvalidUrl;
            if (std.mem.findScalar(u8, "\"<>\\^`{|}", char) != null) return error.InvalidUrl;
        }

        const scheme = findScheme(text, options.schemes) orelse return error.InvalidUrl;
        const rest = text[scheme.len + 3 ..];
        const authority_end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;

        var authority = rest[0..authority_end];
        var login: ?[]const u8 = null;
        if (std.mem.findScalar(u8, authority, '@')) |at| {
            if (!options.login) return error.InvalidUrl;
            login = authority[0..at];
            authority = authority[at + 1 ..];
        }

        const is_ip6 = std.mem.startsWith(u8, authority, "[");
        const host_start: usize = if (is_ip6) 1 else 0;
        const host_end = std.mem.findAny(u8, authority, if (is_ip6) "]" else ":") orelse authority.len;
        if (is_ip6 and host_end == authority.len) return error.InvalidUrl;

        const host_text = authority[host_start..host_end];
        const port_text = authority[host_end + host_start ..];

        const tail = rest[authority_end..];
        const before_fragment = tail[0 .. std.mem.findScalar(u8, tail, '#') orelse tail.len];
        const question = std.mem.findScalar(u8, before_fragment, '?');
        return .{
            .text = text,
            .scheme = scheme,
            .login = login,
            .host_text = host_text,
            .host = if (is_ip6) .{ .ip6 = try parseIp6(host_text) } else try parseHost(host_text),
            .port = if (port_text.len != 0) try parsePort(port_text) else defaultPort(scheme),
            .path = before_fragment[0 .. question orelse before_fragment.len],
            .query = if (question) |index| before_fragment[index + 1 ..] else null,
        };
    }

    pub fn intoJson(self: Url) *Json {
        return Json.initStr(self.text);
    }
};

fn findScheme(text: []const u8, schemes: []const []const u8) ?[]const u8 {
    const end = std.mem.find(u8, text, "://") orelse return null;
    for (schemes) |scheme| {
        if (std.ascii.eqlIgnoreCase(scheme, text[0..end])) return scheme;
    }

    return null;
}

fn defaultPort(scheme: []const u8) ?u16 {
    if (std.mem.eql(u8, scheme, "http")) return 80;
    if (std.mem.eql(u8, scheme, "https")) return 443;
    return null;
}

/// `text` starts with `:`
fn parsePort(text: []const u8) error{InvalidUrl}!u16 {
    if (text[0] != ':') return error.InvalidUrl;
    // `parseInt` also accepts `+1` and `1_0`
    for (text[1..]) |char| {
        if (!std.ascii.isDigit(char)) return error.InvalidUrl;
    }

    const port = std.fmt.parseInt(u16, text[1..], 10) catch return error.InvalidUrl;
    return if (port == 0) error.InvalidUrl else port;
}

fn parseIp6(text: []const u8) error{InvalidUrl}![16]u8 {
    // A zone index is only used with link-local addresses
    if (std.mem.findScalar(u8, text, '%') != null) return error.InvalidUrl;
    const parsed = std.Io.net.Ip6Address.parse(text, 0) catch return error.InvalidUrl;
    return parsed.bytes;
}

pub fn parseHost(text: []const u8) error{InvalidUrl}!Url.Host {
    if (text.len == 0 or text.len > 253) return error.InvalidUrl;
    const name = if (text[text.len - 1] == '.') text[0 .. text.len - 1] else text;

    var last: []const u8 = "";
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidUrl;
        for (label) |char| {
            if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_') return error.InvalidUrl;
        }

        last = label;
    }

    // `127.1`, `0x7f000001` and `2130706433` are addresses for many clients. Only the usual form is allowed.
    if (std.ascii.isDigit(last[0])) return .{ .ip4 = try parseIp4(text) };
    return .{ .name = text };
}

fn parseIp4(text: []const u8) error{InvalidUrl}![4]u8 {
    var result: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&result) |*byte| {
        const part = parts.next() orelse return error.InvalidUrl;
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return error.InvalidUrl;
        for (part) |char| if (!std.ascii.isDigit(char)) return error.InvalidUrl;
        byte.* = std.fmt.parseInt(u8, part, 10) catch return error.InvalidUrl;
    }

    return if (parts.next() == null) result else error.InvalidUrl;
}

test "parts of a URL" {
    const url = try Url.parse("HTTPS://cdn.example.org:8443/a%2Fb/c?x=/y?z#q?w", .{});
    try testing.expectEqualStrings("https", url.scheme);
    try testing.expectEqualStrings("cdn.example.org", url.host.name);
    try testing.expectEqual(8443, url.port);
    try testing.expectEqualStrings("/a%2Fb/c", url.path);
    try testing.expectEqualStrings("x=/y?z", url.query.?);
    try testing.expectEqual(null, url.login);

    const bare = try Url.parse("http://example.org", .{});
    try testing.expectEqual(80, bare.port);
    try testing.expectEqualStrings("", bare.path);
    try testing.expectEqual(null, bare.query);

    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, (try Url.parse("http://10.0.0.1:1/", .{})).host.ip4);
    const ip6 = try Url.parse("https://[::1]:81?a", .{});
    try testing.expectEqualStrings("::1", ip6.host_text);
    try testing.expectEqual(1, ip6.host.ip6[15]);
    try testing.expectEqual(81, ip6.port);
    try testing.expectEqual(443, (try Url.parse("https://[::1]/", .{})).port);
}

test "options" {
    const app = try Url.parse("myapp://callback/x", .{ .schemes = &.{"myapp"} });
    try testing.expectEqualStrings("callback", app.host.name);
    try testing.expectEqual(null, app.port);
    try testing.expectError(error.InvalidUrl, Url.parse("http://a.b", .{ .schemes = &.{"https"} }));

    const login = try Url.parse("https://u:p@a.b/@", .{ .login = true });
    try testing.expectEqualStrings("u:p", login.login.?);
    try testing.expectEqualStrings("a.b", login.host.name);
    try testing.expectError(error.InvalidUrl, Url.parse("https://a@b@c.d/", .{ .login = true }));

    _ = try Url.parse("http://a.b", .{ .max = 10 });
    try testing.expectError(error.InvalidUrl, Url.parse("http://a.b/", .{ .max = 10 }));
}

test "ambiguous and foreign URLs are rejected" {
    for ([_][]const u8{
        "",                                  "example.org",                 "ftp://example.org/a",      "//example.org/a",
        "/a",                                "https:example.org",           "javascript:alert(1)",      "javascript://example.org/",
        "https://",                          "https:///a",                  "https://user@example.org", "https://u:p@example.org/a",
        "https://example.org\\@127.0.0.1/a", "https://exa mple.org/a",      "https://example.org/\n",   "https://example.org:/a",
        "https://example.org:0/a",           "https://example.org:99999/a", "https://example.org:+1/a", "https://127.1/a",
        "https://2130706433/a",              "https://0x7f000001/a",        "https://0x7f.0.0.1/a",     "https://127.0.0.01/a",
        "https://a..b/a",                    "https://[::1/a",              "https://[::1]x/a",         "https://[fe80::1%25eth0]/a",
        "https://127.0.0.1./a",              "https://ex%61mple.org/a",     "https://[]/a",
        "https://пример.рф/a",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectError(error.InvalidUrl, Url.parse(text, .{}));
    }
}
