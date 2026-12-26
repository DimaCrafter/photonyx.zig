const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const IpAddress = std.Io.net.IpAddress;

const parseHost = @import("./url.zig").parseHost;

/// `null` also for an address with a zone: it selects an interface of the server.
/// `::ffff:10.0.0.1` becomes `10.0.0.1`. The port is 0.
pub fn parseIp(text: []const u8) ?IpAddress {
    if (std.Io.net.Ip4Address.parse(text, 0)) |ip4| return .{ .ip4 = ip4 } else |_| {}
    if (std.mem.findScalar(u8, text, '%') != null) return null;
    const ip6 = std.Io.net.Ip6Address.parse(text, 0) catch return null;
    return canonical(.{ .ip6 = ip6 });
}

fn canonical(ip: IpAddress) IpAddress {
    if (ip != .ip6) return ip;
    const bytes = ip.ip6.bytes;
    const mapped = @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff };
    if (!std.mem.startsWith(u8, &bytes, &mapped)) return ip;
    return .{ .ip4 = .{ .bytes = bytes[12..16].*, .port = ip.ip6.port } };
}

/// `false` for loopback, link-local, private and all other addresses that are not in the public internet
pub fn isPublic(ip: IpAddress) bool {
    const special: []const Network = switch (canonical(ip)) {
        .ip4 => &special_ip4,
        .ip6 => if (global_ip6.contains(ip)) &special_ip6 else return false,
    };

    return !containsAny(special, ip);
}

/// A public address or an address from `networks`
pub fn isAllowed(ip: IpAddress, networks: []const Network) bool {
    return isPublic(ip) or containsAny(networks, ip);
}

fn containsAny(networks: []const Network, ip: IpAddress) bool {
    for (networks) |network| {
        if (network.contains(ip)) return true;
    }

    return false;
}

pub const Network = struct {
    pub const Raw = []const u8;
    pub const problem = .{ .type = "InvalidNetwork", .message = "expected an address or a network like `10.1.0.0/16`" };

    address: IpAddress,
    prefix: u8,

    /// `10.0.0.0/8`, `fd00::/8` or a single address
    pub fn parse(text: []const u8) error{InvalidNetwork}!Network {
        const slash = std.mem.findScalar(u8, text, '/');
        const address = parseIp(text[0 .. slash orelse text.len]) orelse return error.InvalidNetwork;
        const bits: u8 = if (address == .ip4) 32 else 128;
        const prefix = if (slash) |i| try parsePrefix(text[i + 1 ..]) else bits;
        return if (prefix > bits) error.InvalidNetwork else .{ .address = address, .prefix = prefix };
    }

    pub fn contains(self: Network, ip: IpAddress) bool {
        const given = canonical(ip);
        return switch (self.address) {
            .ip4 => |own| given == .ip4 and samePrefix(&own.bytes, &given.ip4.bytes, self.prefix),
            .ip6 => |own| given == .ip6 and samePrefix(&own.bytes, &given.ip6.bytes, self.prefix),
        };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Network {
        const text = try std.json.innerParse(Raw, allocator, source, options);
        return parse(text) catch error.InvalidCharacter;
    }
};

fn parsePrefix(text: []const u8) error{InvalidNetwork}!u8 {
    // `parseInt` also accepts `+8` and `1_6`
    for (text) |char| {
        if (!std.ascii.isDigit(char)) {
            return error.InvalidNetwork;
        }
    }

    return std.fmt.parseInt(u8, text, 10) catch error.InvalidNetwork;
}

fn samePrefix(a: []const u8, b: []const u8, prefix: u8) bool {
    const whole = prefix / 8;
    if (!std.mem.eql(u8, a[0..whole], b[0..whole])) {
        return false;
    }

    const rest: u3 = @intCast(prefix % 8);
    if (rest == 0) {
        return true;
    }

    const mask = ~(@as(u8, 0xff) >> rest);
    return a[whole] & mask == b[whole] & mask;
}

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
    /// `null` means both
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
    if (parseIp(host)) |ip| return filter(arena, &.{ip}, options);

    const name = parseHost(host) catch return .not_found;
    if (name != .name) {
        return .not_found;
    }

    return filter(arena, try lookup(arena, host, options.family), options);
}

/// The part of `resolve` after the lookup, for addresses from another source
pub fn filter(arena: Allocator, found: []const IpAddress, options: ResolveOptions) Allocator.Error!Resolution {
    var allowed: std.ArrayList(IpAddress) = .empty;
    var forbidden: ?IpAddress = null;
    for (found) |given| {
        const ip = canonical(given);
        if (!isAllowed(ip, options.allow)) {
            forbidden = forbidden orelse ip;
        } else if (options.family == null or ip == options.family.?) {
            try allowed.append(arena, ip);
        }
    }

    if (forbidden) |ip| {
        if (options.mixed == .reject or allowed.items.len == 0) {
            return .{ .forbidden = ip };
        }
    }

    return if (allowed.items.len == 0) .not_found else .{ .addresses = allowed.items };
}

// `HostName.lookup` writes to a queue of a fixed size and blocks forever if a name has more addresses
fn lookup(arena: Allocator, name: []const u8, family: ?IpAddress.Family) Allocator.Error![]const IpAddress {
    if (!builtin.link_libc) {
        @compileError("`p.net.resolve` needs libc: set `.link_libc = true` for the module");
    }

    const c = std.c;
    var hints = std.mem.zeroes(c.addrinfo);
    hints.socktype = c.SOCK.STREAM;

    hints.family = if (family) |value|
        switch (value) {
            .ip4 => c.AF.INET,
            .ip6 => c.AF.INET6,
        }
    else
        c.AF.UNSPEC;

    var list: ?*c.addrinfo = null;
    const code = c.getaddrinfo(try arena.dupeSentinel(u8, name, 0), null, &hints, &list);
    if (@backingInt(code) != 0) {
        return &.{};
    }

    defer if (list) |first| c.freeaddrinfo(first);

    var result: std.ArrayList(IpAddress) = .empty;
    var node = list;
    while (node) |info| : (node = info.next) {
        const address = info.addr orelse continue;
        switch (address.family) {
            c.AF.INET => {
                const ip4: *align(1) const c.sockaddr.in = @ptrCast(address);
                try result.append(arena, .{ .ip4 = .{ .bytes = @bitCast(ip4.addr), .port = 0 } });
            },
            c.AF.INET6 => {
                const ip6: *align(1) const c.sockaddr.in6 = @ptrCast(address);
                try result.append(arena, .{ .ip6 = .{ .bytes = ip6.addr, .port = 0 } });
            },
            else => {},
        }
    }

    return result.items;
}

fn parseAll(comptime texts: []const []const u8) [texts.len]Network {
    @setEvalBranchQuota(100_000);
    var result: [texts.len]Network = undefined;
    for (texts, &result) |text, *network| {
        network.* = Network.parse(text) catch unreachable;
    }

    return result;
}

/// IANA IPv4 Special-Purpose Address Registry, multicast and reserved
const special_ip4 = parseAll(&.{
    "0.0.0.0/8",     "10.0.0.0/8",      "100.64.0.0/10",  "127.0.0.0/8",    "169.254.0.0/16",
    "172.16.0.0/12", "192.0.0.0/24",    "192.0.2.0/24",   "192.88.99.0/24", "192.168.0.0/16",
    "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4",    "240.0.0.0/4",
});

const global_ip6 = parseAll(&.{"2000::/3"})[0];

/// Teredo and 6to4 contain an IPv4 address, which would not be checked
const special_ip6 = parseAll(&.{ "2001::/23", "2001:db8::/32", "2002::/16", "3fff::/20" });
