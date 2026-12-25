const std = @import("std");
const v = @import("./validator/index.zig");
const Reader = @import("./reader.zig").Reader;
const query = @import("./query.zig");
const Pair = query.Pair;

const testing = std.testing;

const Currency = struct {
    value: []const u8,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Currency {
        const value = try std.json.innerParse([]const u8, allocator, source, options);
        return if (value.len == 3) .{ .value = value } else error.LengthMismatch;
    }
};

const Filter = struct {
    page: v.Range(u32, 1, 1000) = .{ .value = 1 },
    sort: enum { price, title } = .title,
    tag: []const []const u8 = &.{},
    id: []const v.Range(u8, 1, 9) = &.{},
    q: ?[]const u8 = null,
    sale: ?bool = null,
    flags: []const bool = &.{},
    rate: f64 = 0,
    currency: ?Currency = null,
};

fn read(comptime T: type, reader: *Reader, arena: std.mem.Allocator, pairs: []const Pair) !T {
    const text = try query.toJson(T, arena, pairs);
    reader.* = .init(arena, text, .{ .ignore_unknown_fields = false, .strict_types = false });
    return reader.parse(T);
}

fn expectProblems(comptime T: type, pairs: []const Pair, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var reader: Reader = undefined;
    try testing.expectError(error.Invalid, read(T, &reader, arena.allocator(), pairs));

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    for (reader.problems.items, 0..) |problem, i| {
        try out.writer.print("{s}{s}", .{ if (i == 0) "" else "\n", problem.json });
    }
    try testing.expectEqualStrings(expected, out.written());
}

test "values of every type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var reader: Reader = undefined;
    const filter = try read(Filter, &reader, arena.allocator(), &.{
        .{ .name = "tag", .value = "a" },
        .{ .name = "page", .value = "20" },
        .{ .name = "utm_source", .value = "mail" },
        .{ .name = "sort", .value = "price" },
        .{ .name = "tag", .value = "" },
        .{ .name = "id", .value = "7" },
        .{ .name = "q", .value = "\"чай\"\\\n\x00" },
        .{ .name = "sale", .value = "false" },
        .{ .name = "flags", .value = "true" },
        .{ .name = "rate", .value = "-1.5" },
        .{ .name = "currency", .value = "RUB" },
    });

    try testing.expectEqual(20, filter.page.value);
    try testing.expectEqual(.price, filter.sort);
    try testing.expectEqual(2, filter.tag.len);
    try testing.expectEqualStrings("a", filter.tag[0]);
    try testing.expectEqualStrings("", filter.tag[1]);
    try testing.expectEqual(1, filter.id.len);
    try testing.expectEqual(7, filter.id[0].value);
    try testing.expectEqualStrings("\"чай\"\\\n\x00", filter.q.?);
    try testing.expectEqual(false, filter.sale);
    try testing.expectEqual(true, filter.flags[0]);
    try testing.expectEqual(-1.5, filter.rate);
    try testing.expectEqualStrings("RUB", filter.currency.?.value);
}

test "defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var reader: Reader = undefined;
    const filter = try read(Filter, &reader, arena.allocator(), &.{});
    try testing.expectEqual(1, filter.page.value);
    try testing.expectEqual(0, filter.tag.len);
    try testing.expectEqual(null, filter.q);
}

test "problems" {
    try expectProblems(Filter, &.{
        .{ .name = "page", .value = "0" },
        .{ .name = "sort", .value = "date" },
        .{ .name = "id", .value = "1" },
        .{ .name = "id", .value = "x" },
        .{ .name = "sale", .value = "1" },
        .{ .name = "rate", .value = "" },
    },
        \\{"type":"OutOfRange","path":["page"],"message":"expected an integer from 1 to 1000","min":1,"max":1000}
        \\{"type":"InvalidOption","path":["sort"],"message":"expected one of `price`, `title`","options":["price","title"]}
        \\{"type":"InvalidType","path":["id","1"],"message":"expected an integer, got a string","expected":"integer","got":"string"}
        \\{"type":"InvalidType","path":["sale"],"message":"expected a boolean, got a string","expected":"boolean","got":"string"}
        \\{"type":"InvalidType","path":["rate"],"message":"expected a number, got a string","expected":"number","got":"string"}
    );
}

test "empty, repeated and missing parameters" {
    try expectProblems(struct { page: u32, q: []const u8, id: u8 }, &.{
        .{ .name = "page", .value = "" },
        .{ .name = "q", .value = "a" },
        .{ .name = "q", .value = "b" },
    },
        \\{"type":"InvalidType","path":["page"],"message":"expected an integer, got a string","expected":"integer","got":"string"}
        \\{"type":"DuplicateField","path":["q"],"message":"is duplicated"}
        \\{"type":"Required","path":["id"],"message":"is required"}
    );
}

test "checks of lists" {
    const Tags = struct { tag: v.Unique([]const u8) = .{ .value = &.{} }, name: ?v.String(.{ .min = 1, .trim = true }) = null };
    try expectProblems(Tags, &.{
        .{ .name = "tag", .value = "a" },
        .{ .name = "name", .value = " " },
        .{ .name = "tag", .value = "a" },
    },
        \\{"type":"DuplicateValue","path":["tag","1"],"message":"is repeated"}
        \\{"type":"InvalidLength","path":["name"],"message":"expected a string of at least 1 bytes","minLength":1}
    );
}
