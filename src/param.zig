const std = @import("std");

/// `null` if `text` is not a value of `T`
pub fn parse(comptime T: type, text: []const u8) ?T {
    switch (@typeInfo(T)) {
        .int => |int| {
            // `parseInt` also accepts `+5` and `1_000`, so one resource would have several addresses
            const digits = if (int.signedness == .signed and std.mem.startsWith(u8, text, "-")) text[1..] else text;
            for (digits) |char| {
                if (!std.ascii.isDigit(char)) return null;
            }

            return std.fmt.parseInt(T, text, 10) catch null;
        },
        .@"enum" => return std.meta.stringToEnum(T, text),
        else => @compileError("Path parameter can not have the type '" ++ @typeName(T) ++ "', expected an integer or an enum"),
    }
}

test "integers" {
    try std.testing.expectEqual(14, parse(u32, "14"));
    try std.testing.expectEqual(255, parse(u8, "255"));
    try std.testing.expectEqual(-14, parse(i32, "-14"));

    for ([_][]const u8{ "", "+5", "1_4", "256", "-1", "1.5", "abc", " 1", "%31" }) |text| {
        try std.testing.expectEqual(null, parse(u8, text));
    }
    for ([_][]const u8{ "-", "--1", "-+1", "128" }) |text| {
        try std.testing.expectEqual(null, parse(i8, text));
    }
}

test "enums" {
    const Kind = enum { full, partial };
    try std.testing.expectEqual(.full, parse(Kind, "full"));
    try std.testing.expectEqual(null, parse(Kind, "Full"));
    try std.testing.expectEqual(null, parse(Kind, ""));
}
