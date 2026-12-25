const std = @import("std");

const string = @import("./string.zig");
const Str = string.Str;
const OptStr = string.OptStr;
const String = string.String;

// `p.ra` is provided by the core, here it is replaced to find leaks
export fn rs_alloc(size: usize, alignment: usize) callconv(.c) ?[*]u8 {
    return testing.allocator.rawAlloc(size, .fromByteUnits(alignment), @returnAddress());
}

export fn rs_realloc(ptr: [*]u8, old_size: usize, new_size: usize, alignment: usize) callconv(.c) ?[*]u8 {
    const new = rs_alloc(new_size, alignment) orelse return null;
    const kept = @min(old_size, new_size);
    @memcpy(new[0..kept], ptr[0..kept]);
    rs_dealloc(ptr, old_size, alignment);
    return new;
}

export fn rs_dealloc(ptr: [*]u8, size: usize, alignment: usize) callconv(.c) void {
    testing.allocator.rawFree(ptr[0..size], .fromByteUnits(alignment), @returnAddress());
}

const testing = std.testing;

test "from accepts every kind of string" {
    const terminated: [*:0]const u8 = "admin";
    const sentinel: [:0]const u8 = "admin";
    const plain: []const u8 = "admin";
    var buffer = "admin".*;

    const name = Str.from("admin");
    try testing.expect(name.eq(terminated));
    try testing.expect(name.eq(sentinel));
    try testing.expect(name.eq(plain));
    try testing.expect(name.eq(&buffer));
    try testing.expect(name.eq(@as([]u8, &buffer)));
    try testing.expect(name.eq(Str.from(terminated)));
    try testing.expect(!name.eq("Admin"));
}

test "helpers" {
    const header = Str.from(" Basic abc\n");
    try testing.expectEqualStrings("Basic abc", header.trim().slice());
    try testing.expect(header.trim().startsWith("Basic "));
    try testing.expect(header.trim().endsWith("abc"));
    try testing.expect(header.contains("sic"));
    try testing.expect(!header.contains("xyz"));
    try testing.expect(Str.from("BASIC").eqIgnoreCase("basic"));
    try testing.expect(Str.from(" ").trim().isEmpty());
}

test "zero byte does not end the string" {
    try testing.expectEqual(3, Str.from("a\x00b").len);
}

test "optional string" {
    const missing: ?[]const u8 = null;
    const present: ?[]const u8 = "a@b.c";

    try testing.expect(OptStr.from(missing).get() == null);
    try testing.expect(OptStr.from(null).get() == null);
    try testing.expect(OptStr.from(present).get().?.eq("a@b.c"));
    try testing.expect(OptStr.from("").get().?.isEmpty());
}

test "owned string" {
    var title = try String.fmt("#{d}", .{7});
    defer title.deinit();

    try title.append(" (draft)");
    try title.append(Str.from("!"));
    try testing.expectEqualStrings("#7 (draft)!", title.slice());
    try testing.expect(title.startsWith("#7") and title.endsWith("!") and title.contains("draft"));
    try testing.expect(title.eq("#7 (draft)!") and title.eqIgnoreCase("#7 (DRAFT)!"));

    var copy = try String.from(title);
    defer copy.deinit();
    try testing.expect(copy.eq(title) and copy.eq(&title) and title.str().eq(copy));
    try testing.expect(copy.ptr != title.ptr);
}

test "owned string can be empty and freed twice" {
    var text: String = .empty;
    try testing.expect(text.isEmpty());
    try text.append("");
    try text.append(" a ");
    try testing.expect(text.trim().eq("a"));

    text.deinit();
    text.deinit();
    try testing.expect(text.isEmpty());

    var none = try String.from("");
    none.deinit();
}

test "owned string is changed in place" {
    var name = try String.from("name");
    defer name.deinit();

    try name.prepend("group/");
    try testing.expectEqualStrings("group/name", name.slice());
    try name.set(name.trim());
    try name.set("other");
    try testing.expectEqualStrings("other", name.slice());
}

test "literal is copied on the first change" {
    const default: String = .literal("draft");
    const optional: ?String = .literal("draft");
    try testing.expect(optional.?.eq(default));

    var appended = default;
    defer appended.deinit();
    try appended.append("!");
    try testing.expect(appended.eq("draft!"));

    var prepended = default;
    defer prepended.deinit();
    try prepended.prepend("a ");
    try testing.expect(prepended.eq("a draft"));

    var replaced = default;
    try replaced.set("");
    replaced.deinit();
    try testing.expect(default.eq("draft"));
}

test "optional owned string" {
    var note: ?String = null;
    try String.setOpt(&note, "a");
    try String.setOpt(&note, note);
    try testing.expect(OptStr.from(note).get().?.eq("a"));

    const missing: ?[]const u8 = null;
    try String.setOpt(&note, missing);
    try testing.expect(note == null);
    try String.setOpt(&note, null);
}
