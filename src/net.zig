const std = @import("std");
const Allocator = std.mem.Allocator;
const IpAddress = std.Io.net.IpAddress;

const Slice = @import("./common.zig").Slice;

extern "C" fn net_parse_ip(text: Slice(u8), out: *CIpAddress) callconv(.c) bool;
extern "C" fn net_parse_network(text: Slice(u8), out: *Network) callconv(.c) bool;
extern "C" fn net_contains(network: *const Network, ip: *const CIpAddress) callconv(.c) bool;
extern "C" fn net_is_allowed(ip: *const CIpAddress, networks: Slice(Network)) callconv(.c) bool;
extern "C" fn net_resolve(host: Slice(u8), family: u8, allow: Slice(Network), skip_forbidden: bool) callconv(.c) CResolution;
extern "C" fn net_resolution_deinit(resolution: CResolution) callconv(.c) void;

pub const CIpAddress = extern struct {
    /// 4 or 6
    family: u8,
    /// IPv4 address takes the first 4 bytes
    bytes: [16]u8,

    pub fn fromNative(ip: IpAddress) CIpAddress {
        switch (ip) {
            .ip4 => |ip4| {
                var result: CIpAddress = .{ .family = 4, .bytes = @splat(0) };
                result.bytes[0..4].* = ip4.bytes;
                return result;
            },
            .ip6 => |ip6| return .{ .family = 6, .bytes = ip6.bytes },
        }
    }

    /// The port is 0
    pub fn intoNative(self: CIpAddress) IpAddress {
        return switch (self.family) {
            4 => .{ .ip4 = .{ .bytes = self.bytes[0..4].*, .port = 0 } },
            else => .{ .ip6 = .{ .bytes = self.bytes, .port = 0 } },
        };
    }
};

const CResolution = extern struct {
    status: enum(u8) { allowed, forbidden, not_found },
    addresses: Slice(CIpAddress),
};

/// `null` also for an address with a zone: it selects an interface of the server.
/// `::ffff:10.0.0.1` becomes `10.0.0.1`. The port is 0.
pub fn parseIp(text: []const u8) ?IpAddress {
    var ip: CIpAddress = undefined;
    return if (net_parse_ip(.fromNative(text), &ip)) ip.intoNative() else null;
}

/// `false` for loopback, link-local, private and all other addresses that are not in the public internet
pub fn isPublic(ip: IpAddress) bool {
    return isAllowed(ip, &.{});
}

/// A public address or an address from `networks`
pub fn isAllowed(ip: IpAddress, networks: []const Network) bool {
    return net_is_allowed(&.fromNative(ip), .fromNative(networks));
}

pub const Network = extern struct {
    pub const Raw = []const u8;
    pub const problem = .{ .type = "InvalidNetwork", .message = "expected an address or a network like `10.1.0.0/16`" };

    address: CIpAddress,
    prefix: u8,

    /// `10.0.0.0/8`, `fd00::/8` or a single address
    pub fn parse(text: []const u8) error{InvalidNetwork}!Network {
        var network: Network = undefined;
        return if (net_parse_network(.fromNative(text), &network)) network else error.InvalidNetwork;
    }

    pub fn contains(self: Network, ip: IpAddress) bool {
        return net_contains(&self, &.fromNative(ip));
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Network {
        const text = try std.json.innerParse(Raw, allocator, source, options);
        return parse(text) catch error.InvalidCharacter;
    }
};

/// Prints the address without a port: `print("{f}", .{p.net.fmt(ip)})`
pub fn fmt(ip: IpAddress) Formatted {
    return .{ .ip = ip };
}

pub const Formatted = struct {
    ip: IpAddress,

    pub fn format(self: Formatted, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.ip) {
            .ip4 => |ip4| {
                try writer.print("{d}.{d}.{d}.{d}", .{ ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3] });
            },
            .ip6 => |ip6| {
                const text: std.Io.net.Ip6Address.Unresolved = .{ .bytes = ip6.bytes, .interface_name = null };
                try text.format(writer);
            },
        }
    }
};

pub const ResolveOptions = struct {
    /// `null` means both. Addresses of the other family are ignored, even forbidden ones.
    family: ?IpAddress.Family = null,
    /// Networks that are allowed in addition to public addresses
    allow: []const Network = &.{},
    mixed: Mixed = .reject,

    /// What to do with a name that has both allowed and forbidden addresses
    pub const Mixed = enum { reject, skip };
};

pub const Resolution = union(enum) {
    /// Never empty. Connect to them and not to the name: a second lookup may give other addresses.
    addresses: []const IpAddress,
    /// The first address that is not allowed
    forbidden: IpAddress,
    not_found,
};

/// Finds addresses of `host`, a name or an IP, that the server may connect to. Blocks the thread.
pub fn resolve(arena: Allocator, host: []const u8, options: ResolveOptions) Allocator.Error!Resolution {
    const family: u8 = if (options.family) |value| switch (value) {
        .ip4 => 4,
        .ip6 => 6,
    } else 0;

    const found = net_resolve(.fromNative(host), family, .fromNative(options.allow), options.mixed == .skip);
    defer net_resolution_deinit(found);

    const list = found.addresses.intoNative();
    switch (found.status) {
        .allowed => {},
        .forbidden => return .{ .forbidden = list[0].intoNative() },
        .not_found => return .not_found,
    }

    const addresses = try arena.alloc(IpAddress, list.len);
    for (list, addresses) |ip, *address| address.* = ip.intoNative();
    return .{ .addresses = addresses };
}
