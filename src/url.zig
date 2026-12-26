const string = @import("./string.zig");
const Str = string.Str;
const OptStr = string.OptStr;

const Json = @import("./json.zig").Json;
const Slice = @import("./common.zig").Slice;

extern "C" fn url_parse(text: Str, options: *const COptions, out: *CUrl) callconv(.c) bool;

const COptions = extern struct {
    schemes: Slice(Str),
    max: usize,
    login: bool,
};

const CUrl = extern struct {
    scheme: Str,
    login: OptStr,
    host_text: Str,
    path: Str,
    query: OptStr,
    /// IPv4 address takes the first 4 bytes
    ip: [16]u8,
    /// 4, 6 or 0 for a name
    ip_family: u8,
    /// 0 if there is no port
    port: u16,
};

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
    pub fn parse(text: []const u8, comptime options: Options) error{InvalidUrl}!Url {
        const schemes = comptime blk: {
            var list: [options.schemes.len]Str = undefined;
            for (options.schemes, &list) |scheme, *item| {
                item.* = .from(scheme);
            }

            break :blk list;
        };

        const c_options: COptions = .{
            .schemes = .fromNative(&schemes),
            .max = options.max,
            .login = options.login,
        };

        var url: CUrl = undefined;
        if (!url_parse(.from(text), &c_options, &url)) {
            return error.InvalidUrl;
        }

        const host_text = url.host_text.slice();
        return .{
            .text = text,
            .scheme = url.scheme.slice(),
            .login = if (url.login.get()) |login| login.slice() else null,
            .host_text = host_text,
            .host = switch (url.ip_family) {
                4 => .{ .ip4 = url.ip[0..4].* },
                6 => .{ .ip6 = url.ip },
                else => .{ .name = host_text },
            },
            .port = if (url.port == 0) null else url.port,
            .path = url.path.slice(),
            .query = if (url.query.get()) |query| query.slice() else null,
        };
    }

    pub fn intoJson(self: Url) *Json {
        return Json.initStr(self.text);
    }
};
