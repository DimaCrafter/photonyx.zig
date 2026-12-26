const std = @import("std");
const Ast = std.zig.Ast;

const analyze = @import("leaks.zig").analyze;

const prelude =
    \\const p = @import("photonyx");
    \\const main = @import("db").main;
    \\const Item = main.Item;
    \\const w = .{ .id = .eq(1) };
    \\fn f(ctx: *p.HttpContext, flag: bool) !void {
    \\
;

/// `expected`: pairs of a line in `body` and a part of the message
fn expect(body: []const u8, expected: []const struct { usize, []const u8 }) !void {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const source = try std.mem.concatWithSentinel(arena, u8, &.{ prelude, body, "\n}\n" }, 0);
    const tree = try Ast.parse(arena, source, .{ .mode = .zig });
    try std.testing.expectEqual(0, tree.errors.len);

    const problems = try analyze(arena, &tree);
    errdefer {
        std.debug.print("{s}\n", .{body});
        for (problems) |problem| std.debug.print("-> {d}: {s}\n", .{ tree.tokenLocation(0, problem.token).line - 4, problem.message });
    }

    try std.testing.expectEqual(expected.len, problems.len);
    for (expected, problems) |want, got| {
        try std.testing.expectEqual(want[0], tree.tokenLocation(0, got.token).line - 4);
        try std.testing.expect(std.mem.indexOf(u8, got.message, want[1]) != null);
    }
}

test "query is never freed" {
    try expect(
        \\const it = Item.where(w).first() orelse return;
        \\defer it.deinit();
    , &.{.{ 1, "query is n" }});
    try expect(
        \\const q = Item.where(w);
        \\const it = q.first() orelse return;
        \\defer it.deinit();
    , &.{.{ 1, "query `q` is never freed" }});
    try expect("_ = Item.on(\"replica\").select(&.{.id}).where(w).limit(0, 1);", &.{.{ 1, "query is never freed" }});
}

test "result is never freed" {
    try expect(
        \\const q = Item.where(w);
        \\defer q.deinit();
        \\const it = q.first() orelse return;
        \\ctx.sendJson(.ok, .{ .item = p.pick(it, .{.id}) });
    , &.{.{ 3, "result `it` is never freed" }});
    try expect(
        \\const it = Item.find(w) orelse return;
        \\ctx.sendJson(.ok, it);
    , &.{.{ 1, "result `it` is never freed" }});
    try expect(
        \\if (Item.find(w)) |it| {
        \\    ctx.sendJson(.ok, it);
        \\}
    , &.{.{ 1, "result `it` is never freed" }});
    try expect("const it = main.Item.find(w).?; ctx.sendJson(.ok, it);", &.{.{ 1, "never freed" }});
    try expect("ctx.sendJson(.ok, Item.find(w));", &.{.{ 1, "result is never freed" }});
    try expect("const id = Item.find(w).?.id; _ = id;", &.{.{ 1, "result is never freed" }});
    try expect("if (Item.find(w) != null) return;", &.{.{ 1, "result is n" }});
    try expect(
        \\const Local = @import("db").main.Item;
        \\const list = Local.where(w).moveTo(ctx);
        \\_ = list;
        \\const it = Local.find(w);
        \\_ = it;
    , &.{.{ 4, "result `it` is never freed" }});
}

test "exit before defer" {
    try expect(
        \\const q = Item.where(w);
        \\if (flag) return;
        \\defer q.deinit();
    , &.{.{ 1, "not freed by `return` on line 7" }});
    try expect(
        \\const q = Item.where(w);
        \\try check();
        \\defer q.deinit();
    , &.{.{ 1, "if `try` on line 7 fails" }});
    try expect("_ = Item.select(&.{.id}).where(.{ .id = .eq(try parse()) }).moveTo(ctx);", &.{.{ 1, "if `try`" }});
    try expect("_ = Item.where(.{ .id = .eq(try parse()) }).moveTo(ctx);", &.{});
    try expect(
        \\while (flag) {
        \\    const q = Item.where(w);
        \\    if (check()) break;
        \\    q.deinit();
        \\}
    , &.{.{ 2, "not freed by `break`" }});
}

test "freed twice" {
    try expect(
        \\const it = Item.where(w).moveTo(ctx).first() orelse return;
        \\defer it.deinit();
    , &.{.{ 2, "belongs to the request since line 6" }});
    try expect(
        \\const it = ctx.own(Item.find(w)) orelse return;
        \\defer it.deinit();
    , &.{.{ 2, "belongs to the request" }});
    try expect(
        \\const q = Item.where(w);
        \\defer q.deinit();
        \\_ = q.moveTo(ctx).all();
    , &.{.{ 3, "query is freed twice" }});
    try expect(
        \\const q = Item.where(w);
        \\defer q.deinit();
        \\q.deinit();
    , &.{.{ 3, "the first `deinit` is on line 7" }});
}

test "string of a freed record in a local value" {
    try expect(
        \\const it = Item.find(w) orelse return;
        \\defer it.deinit();
        \\ctx.setLocal(User, .{
        \\    .id = it.id,
        \\    .name = .from(it.name),
        \\});
    , &.{.{ 5, "string of `it` is stored until the request end, but `deinit` on line 7" }});
    try expect(
        \\const it = Item.find(w) orelse return;
        \\ctx.setLocal(User, .{ .name = p.Str.from(it.name).trim() });
        \\it.deinit();
    , &.{.{ 2, "`deinit` on line 8" }});
    try expect(
        \\const it = Item.find(w) orelse return;
        \\defer it.deinit();
        \\const name = it.name;
        \\const user: User = .{ .name = .from(name) };
        \\ctx.setLocal(User, user);
    , &.{.{ 4, "string of `it`" }});
    try expect(
        \\const it = Item.find(w) orelse return;
        \\defer it.deinit();
        \\if (it.email) |email| ctx.setLocal(User, .{ .email = .from(email) });
        \\ctx.setLocal(User, .{ .email = .from(it.email orelse "none") });
        \\ctx.setLocal(User, .{ .email = p.Slice(u8).fromNative(it.email.?) });
    , &.{ .{ 3, "string of `it`" }, .{ 4, "string of `it`" }, .{ 5, "string of `it`" } });
    try expect(
        \\const it = Item.find(w) orelse return;
        \\if (flag) ctx.setLocal(User, .{ .name = .from(it.name) });
        \\it.deinit();
    , &.{.{ 2, "string of `it`" }});
}

test "string of a list item in a local value" {
    try expect(
        \\const q = Item.where(w);
        \\defer q.deinit();
        \\const list = q.all();
        \\defer list.deinit();
        \\for (0.., list.items()) |i, it| {
        \\    ctx.setLocal(User, .{ .id = i, .name = it.name.str() });
        \\}
        \\ctx.setLocal(User, .{ .name = .from(list.items()[0].name) });
    , &.{ .{ 6, "string of `list`" }, .{ 8, "string of `list`" } });
    try expect(
        \\const it = Item.find(w) orelse return;
        \\defer it.deinit();
        \\ctx.setLocal(User, .{ .name = it.name.trim() });
        \\ctx.setLocal(User, .{ .name = .from(&it.name) });
        \\ctx.setLocal(User, .{ .name = .from(it.name.slice()) });
    , &.{ .{ 3, "string of `it`" }, .{ 4, "string of `it`" }, .{ 5, "string of `it`" } });
}

test "copy of a record string is changed" {
    try expect(
        \\const it = ctx.own(Item.find(w)) orelse return;
        \\var name = it.name;
        \\try name.append("x");
    , &.{.{ 3, "`name` is a copy of `it.name`, changing it breaks the record: use `&it.name`" }});
    try expect(
        \\const list = Item.where(w).moveTo(ctx).all();
        \\for (list.items()) |it| {
        \\    var note = it.note.?;
        \\    note.deinit();
        \\}
    , &.{.{ 4, "`note` is a copy of `it.note.?`" }});
}

test "queries that return errors" {
    try expect(
        \\const it = try Item.find(w) orelse return;
        \\defer it.deinit();
        \\const other = try Item.in(tx.conn).find(w) orelse return;
        \\defer other.deinit();
        \\const last = Item.find(w) catch return orelse return;
        \\last.deinit();
        \\const owned = ctx.own(try Item.find(w)) orelse return;
        \\const list = try Item.where(w).moveTo(ctx).all();
        \\ctx.sendJson(.ok, .{ owned, list });
    , &.{});
    try expect(
        \\const it = try Item.find(w) orelse return;
        \\ctx.sendJson(.ok, it);
    , &.{.{ 1, "result `it` is never freed" }});
    try expect(
        \\const it = try Item.find(w) orelse return;
        \\const other = try Item.find(w) orelse return;
        \\it.deinit();
        \\other.deinit();
    , &.{.{ 1, "result is not freed if `try` on line 7 fails" }});
}

test "rows free the query" {
    try expect(
        \\const rows = try Item.in(conn).where(w).orderBy(&.{.desc(.id)}).rows(ctx.arena(), Row);
        \\const row = try Item.where(w).forUpdate().row(ctx.arena(), Row) orelse return;
        \\ctx.sendJson(.ok, .{ rows, row });
    , &.{});
    try expect(
        \\const q = Item.where(w).orderBy(&.{.desc(.id)});
        \\defer q.deinit();
        \\_ = try q.rows(ctx.arena(), Row);
    , &.{.{ 3, "freed twice" }});
}

test "correct code" {
    const cases: []const []const u8 = &.{
        \\const q = Item.where(w);
        \\defer q.deinit();
        \\const it = q.first() orelse return;
        \\defer it.deinit();
        \\ctx.sendJson(.ok, it);
        ,
        \\const it = Item.where(w).moveTo(ctx).first() orelse return;
        \\ctx.sendJson(.ok, it);
        ,
        \\const it = ctx.own(Item.find(w)) orelse {
        \\    ctx.sendJson(.not_found, null);
        \\    return;
        \\};
        \\ctx.sendJson(.ok, it);
        ,
        \\if (Item.find(w)) |it| {
        \\    defer it.deinit();
        \\    try check(it.id);
        \\} else return error.NotFound;
        ,
        \\const opt = Item.find(w);
        \\const it = opt orelse return;
        \\defer it.deinit();
        ,
        \\const opt = Item.find(w);
        \\if (opt == null) return;
        \\defer opt.?.deinit();
        ,
        \\const opt = Item.find(w);
        \\defer if (opt) |it| it.deinit();
        \\try check();
        ,
        \\const q = Item.where(w).moveTo(ctx);
        \\const it = q.first() orelse return;
        \\ctx.sendJson(.ok, it);
        ,
        \\const q = Item.where(w);
        \\errdefer q.deinit();
        \\try check();
        \\return q;
        ,
        \\const opt = if (flag) Item.find(w) else null;
        \\defer if (opt) |it| it.deinit();
        ,
        \\const it = Item.find(w) orelse Item.find(.{}) orelse return;
        \\it.deinit();
        ,
        \\const it = blk: {
        \\    const q = Item.where(w);
        \\    defer q.deinit();
        \\    break :blk q.first() orelse return;
        \\};
        \\defer it.deinit();
        ,
        \\while (true) {
        \\    const it = Item.find(w) orelse break;
        \\    defer it.deinit();
        \\    if (flag) continue;
        \\}
        ,
        \\const q = Item.where(w);
        \\while (true) {
        \\    if (flag) {
        \\        q.deinit();
        \\        break;
        \\    }
        \\}
        ,
        \\const q = Item.where(w);
        \\switch (flag) {
        \\    true => q.deinit(),
        \\    false => {
        \\        q.deinit();
        \\        return;
        \\    },
        \\}
        ,
        \\const q = Item.where(w);
        \\defer q.deinit();
        \\const list = q.all();
        \\defer list.deinit();
        \\for (list.items()) |it| {
        \\    if (it.id == 0) continue;
        \\    ctx.sendJson(.ok, it);
        \\}
        ,
        \\var q = Item.where(w);
        \\defer q.deinit();
        \\q = q.limit(0, 10);
        ,
        \\const it = Item.where(w).moveTo(ctx).first() orelse return;
        \\ctx.setLocal(User, .{ .id = it.id, .name = .from(it.name) });
        ,
        \\const it = ctx.own(Item.find(w)) orelse return;
        \\ctx.setLocal(User, .{ .name = .from(it.name) });
        ,
        \\const it = Item.find(w) orelse return;
        \\ctx.setLocal(User, .{ .name = .from(it.name) });
        \\_ = ctx.own(it);
        ,
        // numbers and copies do not point into the record
        \\const it = Item.find(w) orelse return;
        \\defer it.deinit();
        \\ctx.setLocal(User, .{ .id = it.id, .name = .from("admin") });
        \\ctx.setLocal(User, .{ .name = .from(ctx.own(try p.ra.dupe(u8, it.name))) });
        \\const user: User = .{ .id = it.id, .name = .from(it.name) };
        \\ctx.setLocal(Id, .{ .id = user.id });
        \\ctx.sendJson(.ok, .{ .name = p.Str.from(it.name) });
        \\ctx.setLocal(User, .{ .name = ctx.own(try p.String.from(it.name)) });
        ,
        \\const it = Item.find(w) orelse return;
        \\defer it.deinit();
        \\// lint: ignore
        \\ctx.setLocal(User, .{ .name = .from(it.name) });
        ,
        // strings are changed in place or copied
        \\const list = Item.where(w).moveTo(ctx).all();
        \\for (list.items()) |it| {
        \\    try it.name.prepend("x");
        \\    const name = &it.name;
        \\    try name.append("x");
        \\    if (it.note) |*note| try note.set("x");
        \\    var copy = try p.String.from(it.name);
        \\    defer copy.deinit();
        \\    try copy.append("x");
        \\    var count = it.count;
        \\    count += 1;
        \\    var other = it.name;
        \\    other = try p.String.from("x");
        \\    other.deinit();
        \\}
        ,
        // passed to unknown code
        "const it = Item.find(w); store(it);",
        "const it = Item.find(w); self.item = it;",
        "return Item.find(w);",
        "return .{ .item = Item.find(w), .ok = true };",
        "var list = std.ArrayList(*Item).empty; try list.append(p.ra, Item.find(w).?);",
        // not models
        "const it = main.Other.count(w); _ = it;",
        "const it = cache.find(w); _ = it;",
        "const it = Item.find(w); // lint: ignore\n_ = it;",
        "// lint: ignore: freed by a callback\nconst it = Item.find(w);\n_ = it;",
    };

    for (cases) |case| try expect(case, &.{});
}
