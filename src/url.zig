const std = @import("std");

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

    /// Decodes `%20` in one part of a URL. Split the URL before the call:
    /// a decoded `/` or `&` looks like a separator. `+` stays as it is.
    pub fn decode(part: []const u8, buffer: []u8) error{ InvalidEncoding, NoSpaceLeft }![]const u8 {
        var len: usize = 0;
        var i: usize = 0;
        while (i < part.len) : (len += 1) {
            if (len == buffer.len) return error.NoSpaceLeft;

            if (part[i] != '%') {
                buffer[len] = part[i];
                i += 1;
                continue;
            }

            if (part.len - i < 3) return error.InvalidEncoding;
            _ = std.fmt.hexToBytes(buffer[len..][0..1], part[i + 1 ..][0..2]) catch return error.InvalidEncoding;
            i += 3;
        }

        return buffer[0..len];
    }

    /// Decoded last segment of `path`, safe to use as a name inside of a directory.
    /// A buffer of `Options.max` bytes is always enough.
    pub fn fileName(self: Url, buffer: []u8) error{ NoFileName, NoSpaceLeft }![]const u8 {
        const start = if (std.mem.findScalarLast(u8, self.path, '/')) |slash| slash + 1 else 0;
        const name = decode(self.path[start..], buffer) catch |err| return switch (err) {
            error.InvalidEncoding => error.NoFileName,
            error.NoSpaceLeft => error.NoSpaceLeft,
        };

        for (name) |byte| {
            if (std.ascii.isControl(byte) or byte == '/' or byte == '\\') return error.NoFileName;
        }

        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NoFileName;
        return name;
    }

    pub fn intoJson(self: Url) *Json {
        return Json.initStr(self.text);
    }
};
