const std = @import("std");

pub const RateLimit = struct {
    max: u32,
    window_secs: u32,
};

const number_size = @sizeOf(i128);

pub fn keySize(parts: anytype) usize {
    var size: usize = 0;
    inline for (parts) |part| {
        size += number_size;
        if (comptime !isNumber(@TypeOf(part))) {
            size += asText(part).len;
        }
    }

    return size;
}

/// Strings go after their length, otherwise `.{ "ab", "c" }` and `.{ "a", "bc" }` would be the same key.
/// `buffer` has `keySize(parts)` bytes.
pub fn writeKey(buffer: []u8, parts: anytype) void {
    var rest = buffer;
    inline for (parts) |part| {
        const is_number = comptime isNumber(@TypeOf(part));
        const number: i128 = if (is_number) asNumber(part) else asText(part).len;
        @memcpy(rest[0..number_size], std.mem.asBytes(&number));
        rest = rest[number_size..];

        if (!is_number) {
            const text = asText(part);
            @memcpy(rest[0..text.len], text);
            rest = rest[text.len..];
        }
    }
}

fn isNumber(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .@"enum" => true,
        else => false,
    };
}

fn asNumber(part: anytype) i128 {
    return if (@typeInfo(@TypeOf(part)) == .@"enum") @backingInt(part) else part;
}

fn asText(part: anytype) []const u8 {
    const T = @TypeOf(part);
    const is_text = switch (@typeInfo(T)) {
        .pointer => |pointer| pointer.child == u8 or (@typeInfo(pointer.child) == .array and @typeInfo(pointer.child).array.child == u8),
        else => false,
    };

    if (!is_text) {
        @compileError("Part of a limit key can not have the type '" ++ @typeName(T) ++ "', expected a string, an integer or an enum");
    }

    return part;
}
