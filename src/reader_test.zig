const std = @import("std");
const v = @import("./validator/index.zig");
const Reader = @import("./reader.zig").Reader;

const request: Reader.Options = .{ .ignore_unknown_fields = false, .strict_types = false };
const config: Reader.Options = .{ .ignore_unknown_fields = true, .strict_types = true };

const Currency = struct {
    pub const Raw = []const u8;
    pub const problem = .{ .type = "InvalidCurrency", .message = "expected a currency code", .length = 3 };

    value: []const u8,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Currency {
        const value = try std.json.innerParse([]const u8, allocator, source, options);
        return if (value.len == 3) .{ .value = value } else error.LengthMismatch;
    }
};

const Unnamed = struct {
    pub fn jsonParse(_: std.mem.Allocator, source: anytype, _: std.json.ParseOptions) !Unnamed {
        try source.skipValue();
        return error.InvalidCharacter;
    }
};

const Order = struct {
    name: v.String(.{ .min = 2, .max = 5 }),
    quantity: v.Range(u16, 1, 100) = .{ .value = 1 },
    delivery: enum { courier, pickup } = .pickup,
    items: []const struct { id: u8, tags: []const []const u8 = &.{} } = &.{},
    currency: ?Currency = null,
    comment: ?[]const u8 = null,
};

/// `expected` has one JSON object per line
fn expectProblems(comptime T: type, body: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var reader: Reader = .init(arena.allocator(), body, request);
    try std.testing.expectError(error.Invalid, reader.parse(T));

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    for (reader.problems.items, 0..) |problem, i| {
        try out.writer.print("{s}{s}", .{ if (i == 0) "" else "\n", problem.json });
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

test "valid body" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var reader: Reader = .init(arena.allocator(),
        \\ { "na\u006de" : "a\nb", "quantity": "80", "delivery":"courier",
        \\   "items": [ {"id": 7 , "tags": ["x", "y"]}, {"id":8} ], "currency": "RUB", "comment": null } 
    , request);
    const order = try reader.parse(Order);

    try std.testing.expectEqualStrings("a\nb", order.name.value);
    try std.testing.expectEqual(80, order.quantity.value);
    try std.testing.expectEqual(.courier, order.delivery);
    try std.testing.expectEqual(2, order.items.len);
    try std.testing.expectEqual(7, order.items[0].id);
    try std.testing.expectEqualStrings("y", order.items[0].tags[1]);
    try std.testing.expectEqual(0, order.items[1].tags.len);
    try std.testing.expectEqualStrings("RUB", order.currency.?.value);
    try std.testing.expectEqual(null, order.comment);
}

test "every problem has a type and a path" {
    try expectProblems(Order,
        \\{"quantity": 101, "delivery": "drone", "items": [{"id": 1}, {"id": 256, "tags": ["a", {}]}, {}],
        \\ "currency": "RU", "comment": 5, "extra": [{"a": 1}]}
    ,
        \\{"type":"OutOfRange","path":["quantity"],"message":"expected an integer from 1 to 100","min":1,"max":100}
        \\{"type":"InvalidOption","path":["delivery"],"message":"expected one of `courier`, `pickup`","options":["courier","pickup"]}
        \\{"type":"OutOfRange","path":["items","1","id"],"message":"expected an integer from 0 to 255","min":0,"max":255}
        \\{"type":"InvalidType","path":["items","1","tags","1"],"message":"expected a string, got an object","expected":"string","got":"object"}
        \\{"type":"Required","path":["items","2","id"],"message":"is required"}
        \\{"type":"InvalidCurrency","path":["currency"],"message":"expected a currency code","length":3}
        \\{"type":"InvalidType","path":["comment"],"message":"expected a string, got a number","expected":"string","got":"number"}
        \\{"type":"UnknownField","path":["extra"],"message":"is unknown"}
        \\{"type":"Required","path":["name"],"message":"is required"}
    );
}

test "wrong type is reported before limits of a wrapper" {
    try expectProblems(struct { a: v.String(.{ .min = 2, .max = 5 }), b: v.Range(u16, 1, 100), c: v.Range(u8, 1, 9), d: Currency, e: u8, f: v.Range(f64, 0.5, 2) },
        \\{"a": 1, "b": "x", "c": 1000, "d": null, "e": 1.5, "f": 3}
    ,
        \\{"type":"InvalidType","path":["a"],"message":"expected a string, got a number","expected":"string","got":"number"}
        \\{"type":"InvalidType","path":["b"],"message":"expected an integer, got a string","expected":"integer","got":"string"}
        \\{"type":"OutOfRange","path":["c"],"message":"expected an integer from 1 to 9","min":1,"max":9}
        \\{"type":"InvalidType","path":["d"],"message":"expected a string, got null","expected":"string","got":"null"}
        \\{"type":"InvalidType","path":["e"],"message":"expected an integer, got a number","expected":"integer","got":"number"}
        \\{"type":"OutOfRange","path":["f"],"message":"expected a number from 0.5 to 2","min":0.5,"max":2}
    );
}

test "wrong containers, duplicates and undescribed types" {
    try expectProblems(Order, "[1]",
        \\{"type":"InvalidType","path":[],"message":"expected an object, got an array","expected":"object","got":"array"}
    );
    try expectProblems(Order, "{\"name\": \"abc\", \"items\": {}}",
        \\{"type":"InvalidType","path":["items"],"message":"expected an array, got an object","expected":"array","got":"object"}
    );
    try expectProblems(Order, "{\"name\": \"abc\", \"name\": \"abc\"}",
        \\{"type":"DuplicateField","path":["name"],"message":"is duplicated"}
    );
    try expectProblems(struct { a: Unnamed }, "{\"a\": 1}",
        \\{"type":"InvalidValue","path":["a"],"message":"is invalid: InvalidCharacter"}
    );
}

test "only set length limits are sent" {
    try expectProblems(struct { a: v.String(.{ .min = 8 }), b: v.String(.{ .max = 1 }), c: v.String(.{ .min = 2, .max = 2 }), d: v.String(.{ .min = 1, .max = 2 }) },
        \\{"a": "", "b": "12", "c": "", "d": ""}
    ,
        \\{"type":"InvalidLength","path":["a"],"message":"expected a string of at least 8 bytes","minLength":8}
        \\{"type":"InvalidLength","path":["b"],"message":"expected a string of at most 1 bytes","maxLength":1}
        \\{"type":"InvalidLength","path":["c"],"message":"expected a string of exactly 2 bytes","minLength":2,"maxLength":2}
        \\{"type":"InvalidLength","path":["d"],"message":"expected a string of 1 to 2 bytes","minLength":1,"maxLength":2}
    );
}

fn isEven(value: u32) bool {
    return value % 2 == 0;
}

fn isNotBlank(text: [:0]const u8) bool {
    return std.mem.trim(u8, text, " ").len != 0;
}

fn checkPort(port: u16, problems: *v.Problems) void {
    if (port < 1024) problems.add(.{}, .{ .type = "ReservedPort", .message = "is reserved" });
    if (port % 2 == 1) problems.add(.{}, .{ .type = "OddPort", .message = "is odd", .port = port });
}

const Name = v.String(.{ .min = 1, .max = 4, .trim = true });

const Checked = struct {
    even: v.Check(u32, isEven, .{ .type = "Odd", .message = "expected an even number" }) = .{ .value = 0 },
    name: v.Check(v.String(.{ .min = 1, .max = 4 }), isNotBlank, .{ .type = "Blank", .message = "is blank" }) = .{ .value = "a" },
    trimmed: Name = .{ .value = "a" },
    keep: v.OneOf(u8, &.{ 1, 5 }) = .{ .value = 1 },
    mode: v.OneOf([]const u8, &.{ "a", "b" }) = .{ .value = "a" },
    ports: v.CheckItems([]const u16, checkPort) = .{ .value = &.{} },
    codes: v.Unique(Currency) = .{ .value = &.{} },
    numbers: ?v.Unique(u32) = null,
    groups: v.UniqueBy(struct { code: Name, size: u8 = 0 }, .code) = .{ .value = &.{} },
    range: struct {
        min: u8 = 0,
        max: u8 = 9,
        items: []const struct { a: u8 } = &.{},

        pub fn check(self: @This(), problems: *v.Problems) void {
            if (self.min > self.max) problems.add(.{"min"}, .{ .type = "OutOfRange", .message = "must not exceed `max`" });
            for (self.items, 0..) |item, i| {
                if (item.a > self.max) problems.add(.{ "items", i, "a" }, .{ .type = "OutOfRange", .message = "is too big" });
            }
        }
    } = .{},
};

test "checked values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var reader: Reader = .init(arena.allocator(),
        \\{"even": "4", "name": " b ", "trimmed": " \t abcd\n", "keep": 5, "mode": "b", "ports": [1024, 8080],
        \\ "codes": ["RUB", "USD"], "numbers": [1, 2], "groups": [{"code": " a"}, {"code": "b "}],
        \\ "range": {"min": 2, "max": 3, "items": [{"a": 3}]}}
    , request);
    const value = try reader.parse(Checked);
    try std.testing.expectEqual(4, value.even.value);
    try std.testing.expectEqualStrings(" b ", value.name.value);
    try std.testing.expectEqualStrings("abcd", value.trimmed.value);
    try std.testing.expectEqual(0, value.trimmed.value.ptr[4]);
    try std.testing.expectEqual(5, value.keep.value);
    try std.testing.expectEqualStrings("b", value.mode.value);
    try std.testing.expectEqual(8080, value.ports.value[1]);
    try std.testing.expectEqualStrings("USD", value.codes.value[1].value);
    try std.testing.expectEqual(2, value.numbers.?.value.len);
    try std.testing.expectEqualStrings("a", value.groups.value[0].code.value);
    try std.testing.expectEqual(3, value.range.items[0].a);
}

test "problems of checks have full paths" {
    try expectProblems(Checked,
        \\{"even": 3, "name": "  ", "trimmed": "   ", "keep": 2, "mode": "c", "ports": [80, 81, 2000],
        \\ "codes": ["RUB", "USD", "RUB", "RUB"], "numbers": [1, 1], "groups": [{"code": "a"}, {"code": " a "}],
        \\ "range": {"min": 5, "max": 3, "items": [{"a": 1}, {"a": 4}]}}
    ,
        \\{"type":"Odd","path":["even"],"message":"expected an even number"}
        \\{"type":"Blank","path":["name"],"message":"is blank"}
        \\{"type":"InvalidLength","path":["trimmed"],"message":"expected a string of 1 to 4 bytes","minLength":1,"maxLength":4}
        \\{"type":"InvalidOption","path":["keep"],"message":"expected one of 1, 5","options":[1,5]}
        \\{"type":"InvalidOption","path":["mode"],"message":"expected one of `a`, `b`","options":["a","b"]}
        \\{"type":"ReservedPort","path":["ports","0"],"message":"is reserved"}
        \\{"type":"ReservedPort","path":["ports","1"],"message":"is reserved"}
        \\{"type":"OddPort","path":["ports","1"],"message":"is odd","port":81}
        \\{"type":"DuplicateValue","path":["codes","2"],"message":"is repeated"}
        \\{"type":"DuplicateValue","path":["codes","3"],"message":"is repeated"}
        \\{"type":"DuplicateValue","path":["numbers","1"],"message":"is repeated"}
        \\{"type":"DuplicateValue","path":["groups","1","code"],"message":"is repeated"}
        \\{"type":"OutOfRange","path":["range","min"],"message":"must not exceed `max`"}
        \\{"type":"OutOfRange","path":["range","items","1","a"],"message":"is too big"}
    );
}

test "URLs" {
    const Links = struct {
        hook: v.Url(.{}),
        file: v.Check(v.Url(.{ .schemes = &.{"https"}, .max = 20 }), isFile, .{ .type = "NotFile", .message = "is not a file" }),
        mirrors: v.Unique(v.Url(.{ .login = true })),

        fn isFile(text: [:0]const u8) bool {
            return !std.mem.endsWith(u8, text, "/");
        }
    };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var reader: Reader = .init(arena.allocator(),
        \\{"hook": "http://a.b/x", "file": "https://a.b/f", "mirrors": ["https://u@a.b"]}
    , request);
    const links = try reader.parse(Links);
    try std.testing.expectEqualStrings("http://a.b/x", links.hook.value);
    try std.testing.expectEqualStrings("a.b", links.hook.url.host.name);
    try std.testing.expectEqualStrings("https://a.b/f", links.file.value);

    try expectProblems(Links,
        \\{"hook": "http://u@a.b", "file": "https://a.b/", "mirrors": ["http://a.b", "http://a.b", 1]}
    ,
        \\{"type":"InvalidUrl","path":["hook"],"message":"expected an absolute URL with the scheme `http`, `https` and without a login","schemes":["http","https"],"maxLength":2048}
        \\{"type":"NotFile","path":["file"],"message":"is not a file"}
        \\{"type":"InvalidType","path":["mirrors","2"],"message":"expected a string, got a number","expected":"string","got":"number"}
    );
    try expectProblems(Links,
        \\{"hook": "http://a.b", "file": "http://a.b", "mirrors": ["http://a.b", "http://a.b"]}
    ,
        \\{"type":"InvalidUrl","path":["file"],"message":"expected an absolute URL with the scheme `https` and without a login","schemes":["https"],"maxLength":20}
        \\{"type":"DuplicateValue","path":["mirrors","1"],"message":"is repeated"}
    );
}

test "checks run only for values that are read" {
    try expectProblems(Checked,
        \\{"even": "x", "name": 1, "ports": [80, "x"], "codes": {}, "numbers": [1, 1, -1],
        \\ "groups": [{"code": "a"}, {"code": "a", "size": 256}], "range": {"min": 5, "max": 3, "x": 1}}
    ,
        \\{"type":"InvalidType","path":["even"],"message":"expected an integer, got a string","expected":"integer","got":"string"}
        \\{"type":"InvalidType","path":["name"],"message":"expected a string, got a number","expected":"string","got":"number"}
        \\{"type":"InvalidType","path":["ports","1"],"message":"expected an integer, got a string","expected":"integer","got":"string"}
        \\{"type":"InvalidType","path":["codes"],"message":"expected an array, got an object","expected":"array","got":"object"}
        \\{"type":"OutOfRange","path":["numbers","2"],"message":"expected an integer from 0 to 4294967295","min":0,"max":4294967295}
        \\{"type":"OutOfRange","path":["groups","1","size"],"message":"expected an integer from 0 to 255","min":0,"max":255}
        \\{"type":"UnknownField","path":["range","x"],"message":"is unknown"}
    );
    try expectProblems(Checked, "{\"name\": \"abcde\"}",
        \\{"type":"InvalidLength","path":["name"],"message":"expected a string of 1 to 4 bytes","minLength":1,"maxLength":4}
    );
}

test "broken JSON hides other problems" {
    try expectProblems(Order, " \n",
        \\{"type":"EmptyBody","path":[],"message":"request body is empty"}
    );
    try expectProblems(Order, "{\"extra\": 1,\n  oops}",
        \\{"type":"InvalidJson","path":[],"message":"invalid JSON at line 2, column 3","line":2,"column":3}
    );
    try expectProblems(Order, "{\"name\": \"abc\"} 1",
        \\{"type":"InvalidJson","path":[],"message":"invalid JSON at line 1, column 17","line":1,"column":17}
    );
}

test "number of problems is limited" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var body: std.ArrayList(u8) = .empty;
    try body.append(arena.allocator(), '[');
    for (0..50) |_| try body.appendSlice(arena.allocator(), "null,");
    try body.appendSlice(arena.allocator(), "null]");

    var reader: Reader = .init(arena.allocator(), body.items, request);
    try std.testing.expectError(error.Invalid, reader.parse([]const bool));
    try std.testing.expectEqual(Reader.max_problems, reader.problems.items.len);

    const repeated = try std.mem.replaceOwned(u8, arena.allocator(), body.items, "null", "1");
    reader = .init(arena.allocator(), repeated, request);
    try std.testing.expectError(error.Invalid, reader.parse(v.Unique(u32)));
    try std.testing.expectEqual(Reader.max_problems, reader.problems.items.len);
}

const config_text =
    \\{
    \\  "http": { "port": 80 },
    \\  "shop": {
    \\    "name": "tea", "extra": { "a": [1] }, "size": "20",
    \\    "items": [{ "id": 1 }, { "id": 700 }],
    \\    "mode": 0, "limit": "5"
    \\  },
    \\  "none": null, "twice": 1, "twice": 2
    \\}
;

const Limited = struct { id: u16 };

fn checkLimited(item: Limited, problems: *v.Problems) void {
    if (item.id > 500) problems.add(.{"id"}, .{ .type = "TooBig", .message = "is too big" });
}

/// `expected` has a line per problem: path, message and position
fn expectConfigProblems(comptime T: type, path: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var reader: Reader = .init(arena.allocator(), config_text, config);
    try std.testing.expectError(error.Invalid, reader.parseAt(T, path));

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    for (reader.problems.items, 0..) |problem, i| {
        if (i != 0) try out.writer.writeByte('\n');
        try problem.writeLocation(&out.writer);
        try out.writer.print(": {s}", .{problem.message});
        if (problem.position) |position| try out.writer.print(" {d}:{d}", .{ position.line, position.column });
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

test "section of a config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    var reader: Reader = .init(arena.allocator(), config_text, config);
    const shop = try reader.parseAt(struct { name: v.String(.{ .min = 1, .max = 5 }), page: v.Range(u8, 1, 9) = .{ .value = 3 } }, "shop");
    try std.testing.expectEqualStrings("tea", shop.name.value);
    try std.testing.expectEqual(3, shop.page.value);

    reader = .init(arena.allocator(), config_text, config);
    try std.testing.expectEqual(80, try reader.parseAt(u16, "http.port"));

    for ([_][]const u8{ "none", "nope", "shop.nope", "http.port.nope" }) |path| {
        reader = .init(arena.allocator(), config_text, config);
        try std.testing.expectEqual(null, try reader.parseAt(?u16, path));
    }
}

test "problems of a config have positions" {
    try expectConfigProblems(struct {
        size: u32,
        items: []const struct { id: u8 },
        mode: enum { fast, slow },
        limit: v.Range(u8, 1, 9),
        currency: []const u8,
    }, "shop",
        \\shop.size: expected an integer, got a string 4:51
        \\shop.items[1].id: expected an integer from 0 to 255 5:36
        \\shop.mode: expected a string, got a number 6:13
        \\shop.limit: expected an integer, got a string 6:25
        \\shop.currency: is required
    );
    try expectConfigProblems(struct { items: v.CheckItems([]const Limited, checkLimited) }, "shop", "shop.items[1].id: is too big 5:14");
    try expectConfigProblems(u16, "shop.nope", "shop.nope: is required");
    try expectConfigProblems(u16, "none", "none: expected an integer, got null 8:11");
    try expectConfigProblems(u16, "twice", "twice: is duplicated 8:38");
}
