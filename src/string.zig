const std = @import("std");
const Allocator = std.mem.Allocator;

const common = @import("./common.zig");
const Json = @import("./json.zig").Json;

/// Borrowed bytes with a stable layout, usually UTF-8.
/// The layout must match with `StringRef` in `photonyx/bindings`.
pub const Str = extern struct {
    ptr: [*]const u8,
    len: usize,

    /// Takes `Str`, `String`, a slice, a pointer to an array (literals included) or a null-terminated pointer
    pub fn from(value: anytype) Str {
        const T = @TypeOf(value);
        if (T == Str) return value;
        if (T == String or T == *String or T == *const String) return value.str();

        const bytes: []const u8 = if (T == [*:0]const u8 or T == [*:0]u8) std.mem.span(value) else value;
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }

    pub fn slice(self: Str) []const u8 {
        return self.ptr[0..self.len];
    }

    pub fn isEmpty(self: Str) bool {
        return self.len == 0;
    }

    /// Don't use for secrets
    pub fn eq(self: Str, other: anytype) bool {
        return std.mem.eql(u8, self.slice(), from(other).slice());
    }

    /// Ignores case of ASCII letters only
    pub fn eqIgnoreCase(self: Str, other: anytype) bool {
        return std.ascii.eqlIgnoreCase(self.slice(), from(other).slice());
    }

    pub fn startsWith(self: Str, prefix: anytype) bool {
        return std.mem.startsWith(u8, self.slice(), from(prefix).slice());
    }

    pub fn endsWith(self: Str, suffix: anytype) bool {
        return std.mem.endsWith(u8, self.slice(), from(suffix).slice());
    }

    pub fn contains(self: Str, needle: anytype) bool {
        return std.mem.find(u8, self.slice(), from(needle).slice()) != null;
    }

    /// Strips ASCII whitespace, the result points to the same memory
    pub fn trim(self: Str) Str {
        return from(std.mem.trim(u8, self.slice(), &std.ascii.whitespace));
    }

    pub fn intoJson(self: Str) *Json {
        return Json.initStr(self);
    }
};

/// `?Str` for `extern struct` fields, where Zig optionals are not allowed.
/// `OptStringRef` in `photonyx/bindings`.
pub const OptStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    pub const none: OptStr = .{ .ptr = null, .len = 0 };

    /// Takes `null`, everything that `Str.from` takes and optionals of it
    pub fn from(value: anytype) OptStr {
        const T = @TypeOf(value);
        if (T == OptStr) {
            return value;
        }

        if (T == @TypeOf(null)) {
            return none;
        }

        if (@typeInfo(T) == .optional) {
            return if (value) |inner| from(inner) else none;
        }

        const string = Str.from(value);
        return .{ .ptr = string.ptr, .len = string.len };
    }

    pub fn get(self: OptStr) ?Str {
        const ptr = self.ptr orelse return null;
        return .{ .ptr = ptr, .len = self.len };
    }

    pub fn intoJson(self: OptStr) *Json {
        return Json.from(self.get());
    }
};

/// Mutable string that owns its memory, allocated with `p.ra`.
/// Free it with `deinit` or pass it to `ctx.own`. A copy of the structure is not a copy of the string.
pub const String = extern struct {
    ptr: [*]u8,
    len: usize,
    capacity: usize,

    const List = std.ArrayList(u8);
    pub const empty: String = fromList(.empty);

    /// Does not allocate, the text is copied on the first change
    pub fn literal(comptime text: []const u8) String {
        return .{ .ptr = @constCast(text.ptr), .len = text.len, .capacity = 0 };
    }

    /// Copies `value`, see `Str.from` for accepted types
    pub fn from(value: anytype) Allocator.Error!String {
        return fromOwned(try common.ra.dupe(u8, Str.from(value).slice()));
    }

    pub fn fmt(comptime format: []const u8, args: anytype) Allocator.Error!String {
        return fromOwned(try std.fmt.allocPrint(common.ra, format, args));
    }

    /// Takes ownership of a slice allocated with `p.ra`
    pub fn fromOwned(bytes: []u8) String {
        return fromList(.fromOwnedSlice(bytes));
    }

    pub fn deinit(self: *String) void {
        common.ra.free(self.allocated());
        self.* = empty;
    }

    /// `value` must not point into this string. References to the string are invalid after the call.
    pub fn append(self: *String, value: anytype) Allocator.Error!void {
        var list = self.toList();
        try list.appendSlice(common.ra, Str.from(value).slice());
        self.* = fromList(list);
    }

    /// `value` must not point into this string. References to the string are invalid after the call.
    pub fn prepend(self: *String, value: anytype) Allocator.Error!void {
        var list = self.toList();
        try list.insertSlice(common.ra, 0, Str.from(value).slice());
        self.* = fromList(list);
    }

    /// Replaces the text with a copy of `value`. References to the string are invalid after the call.
    pub fn set(self: *String, value: anytype) Allocator.Error!void {
        const new = try from(value);
        self.deinit();
        self.* = new;
    }

    /// `set` for an optional string, `value` can be `null`
    pub fn setOpt(target: *?String, value: anytype) Allocator.Error!void {
        const text = OptStr.from(value).get();
        const new: ?String = if (text) |inner| try from(inner) else null;
        if (target.*) |*old| old.deinit();
        target.* = new;
    }

    /// Valid until the string is changed or freed
    pub fn str(self: String) Str {
        return .{ .ptr = self.ptr, .len = self.len };
    }

    /// Valid until the string is changed or freed
    pub fn slice(self: String) []const u8 {
        return self.ptr[0..self.len];
    }

    /// The whole memory block, spare capacity included
    pub fn allocated(self: String) []u8 {
        return self.ptr[0..self.capacity];
    }

    pub fn isEmpty(self: String) bool {
        return self.len == 0;
    }

    /// Not for secrets: the time depends on the content
    pub fn eq(self: String, other: anytype) bool {
        return self.str().eq(other);
    }

    /// Ignores case of ASCII letters only
    pub fn eqIgnoreCase(self: String, other: anytype) bool {
        return self.str().eqIgnoreCase(other);
    }

    pub fn startsWith(self: String, prefix: anytype) bool {
        return self.str().startsWith(prefix);
    }

    pub fn endsWith(self: String, suffix: anytype) bool {
        return self.str().endsWith(suffix);
    }

    pub fn contains(self: String, needle: anytype) bool {
        return self.str().contains(needle);
    }

    /// Strips ASCII whitespace, the result points to the same memory
    pub fn trim(self: String) Str {
        return self.str().trim();
    }

    pub fn intoJson(self: String) *Json {
        return self.str().intoJson();
    }

    fn toList(self: String) List {
        var list: List = .fromOwnedSlice(self.allocated());
        list.items.len = self.len;
        return list;
    }

    fn fromList(list: List) String {
        return .{ .ptr = list.items.ptr, .len = list.items.len, .capacity = list.capacity };
    }
};
