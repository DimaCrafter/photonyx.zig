const std = @import("std");
const Allocator = std.mem.Allocator;
const Slice = @import("./common.zig").Slice;

/// Methods take the error over, so use only the returned value
pub const Error = struct {
    allocator: Allocator,
    /// From inner to outer, the message goes first
    links: std.ArrayList(Slice(u8)) = .empty,
    details: std.ArrayList(Slice(u8)) = .empty,

    pub fn init(allocator: Allocator, comptime format: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(allocator, format, args) catch @panic("OOM");

        var self: Error = .{ .allocator = allocator };
        self.links.append(allocator, .fromNative(message)) catch @panic("OOM");
        return self;
    }

    /// Adds an outer link of the chain, `what` is copied
    pub fn context(self: Error, what: []const u8) Error {
        var result = self;
        result.push(&result.links, what);
        return result;
    }

    /// Adds a separate line after the chain, `line` is copied
    pub fn detail(self: Error, line: []const u8) Error {
        var result = self;
        result.push(&result.details, line);
        return result;
    }

    fn push(self: *const Error, list: *std.ArrayList(Slice(u8)), text: []const u8) void {
        const copy = self.allocator.dupe(u8, text) catch @panic("OOM");
        list.append(self.allocator, .fromNative(copy)) catch @panic("OOM");
    }

    /// Only for an error that was not passed to `p.log.err` or `ctx.fail`
    pub fn deinit(self: Error) void {
        var result = self;
        for (result.links.items) |link| self.allocator.free(link.intoNative());
        for (result.details.items) |line| self.allocator.free(line.intoNative());
        result.links.deinit(self.allocator);
        result.details.deinit(self.allocator);
    }
};

test "links go from inner to outer" {
    const err = Error.init(std.testing.allocator, "unknown currency `{s}`", .{"X"})
        .context("field `currency`")
        .context("prices.json")
        .detail("HINT: use ISO 4217");
    defer err.deinit();

    const expected = [_][]const u8{ "unknown currency `X`", "field `currency`", "prices.json" };
    try std.testing.expectEqual(expected.len, err.links.items.len);
    for (expected, err.links.items) |text, link| {
        try std.testing.expectEqualStrings(text, link.intoNative());
    }

    try std.testing.expectEqual(1, err.details.items.len);
    try std.testing.expectEqualStrings("HINT: use ISO 4217", err.details.items[0].intoNative());
}
