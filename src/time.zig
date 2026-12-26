const std = @import("std");

const common = @import("./common.zig");
const Json = @import("./json.zig").Json;

/// A moment in UTC. There are no time zones: convert it yourself if you need the local time.
pub const Time = struct {
    /// Microseconds since 1970-01-01 UTC
    micros: i64,

    /// For `insert`, `update` and `upsert`: `CURRENT_TIMESTAMP` of the database
    pub const db_now: Time = .{ .micros = std.math.maxInt(i64) };

    pub const Parts = struct { year: i64, month: u8, day: u8, hour: u8, minute: u8, second: u8, micros: u32 };

    pub fn now() Time {
        const io = @import("./root.zig").io();
        return .{ .micros = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_us)) };
    }

    pub fn fromSeconds(value: i64) Time {
        return .{ .micros = value * std.time.us_per_s };
    }

    /// Whole seconds, rounded down
    pub fn seconds(self: Time) i64 {
        return @divFloor(self.micros, std.time.us_per_s);
    }

    pub fn addSeconds(self: Time, count: i64) Time {
        return .{ .micros = self.micros + count * std.time.us_per_s };
    }

    pub fn addDays(self: Time, count: i64) Time {
        return self.addSeconds(count * std.time.s_per_day);
    }

    pub fn parts(self: Time) Parts {
        const total = self.seconds();
        const of_day: u32 = @intCast(@mod(total, std.time.s_per_day));

        // http://howardhinnant.github.io/date_algorithms.html#civil_from_days
        const z = @divFloor(total, std.time.s_per_day) + 719468;
        const era = @divFloor(z, 146097);
        const day_of_era = z - era * 146097;
        const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) + @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
        const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
        const shifted_month = @divFloor(5 * day_of_year + 2, 153);
        const month = if (shifted_month < 10) shifted_month + 3 else shifted_month - 9;

        return .{
            .year = year_of_era + era * 400 + @intFromBool(month <= 2),
            .month = @intCast(month),
            .day = @intCast(day_of_year - @divFloor(153 * shifted_month + 2, 5) + 1),
            .hour = @intCast(of_day / 3600),
            .minute = @intCast(of_day / 60 % 60),
            .second = @intCast(of_day % 60),
            .micros = @intCast(@mod(self.micros, std.time.us_per_s)),
        };
    }

    /// RFC 3339: `2026-12-25T04:50:02Z`, a fraction is added only if there is one
    pub fn format(self: Time, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.write(writer, 'T');
        try writer.writeByte('Z');
    }

    /// `2026-12-25 04:50:02`
    pub fn formatSql(self: Time, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.write(writer, ' ');
    }

    fn write(self: Time, writer: *std.Io.Writer, separator: u8) std.Io.Writer.Error!void {
        const it = self.parts();
        if (it.year < 0) try writer.writeByte('-');
        try writer.print("{d:0>4}-{d:0>2}-{d:0>2}{c}{d:0>2}:{d:0>2}:{d:0>2}", .{ @abs(it.year), it.month, it.day, separator, it.hour, it.minute, it.second });

        if (it.micros == 0) return;
        if (it.micros % 1000 == 0) return writer.print(".{d:0>3}", .{it.micros / 1000});
        try writer.print(".{d:0>6}", .{it.micros});
    }

    pub fn intoJson(self: Time) *Json {
        var buffer: [max_len]u8 = undefined;
        return Json.initStr(std.fmt.bufPrint(&buffer, "{f}", .{self}) catch unreachable);
    }

    /// The year of `maxInt(i64)` has 6 digits
    pub const max_len = "-292277-01-09T04:00:54.775807Z".len;
};

test "format" {
    var buffer: [Time.max_len]u8 = undefined;
    const cases = [_]struct { i64, []const u8 }{
        .{ 0, "1970-01-01T00:00:00Z" },
        .{ -1, "1969-12-31T23:59:59.999999Z" },
        .{ 951782400 * std.time.us_per_s, "2000-02-29T00:00:00Z" },
        .{ 951868800 * std.time.us_per_s, "2000-03-01T00:00:00Z" },
        .{ 1709251199 * std.time.us_per_s, "2024-02-29T23:59:59Z" },
        .{ 1798174202 * std.time.us_per_s, "2026-12-25T04:50:02Z" },
        .{ 1_600_000_000_500_000, "2020-09-13T12:26:40.500Z" },
        .{ 1_600_000_000_000_007, "2020-09-13T12:26:40.000007Z" },
        .{ 253402300799 * std.time.us_per_s, "9999-12-31T23:59:59Z" },
    };
    for (cases) |case| {
        const time: Time = .{ .micros = case[0] };
        try std.testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buffer, "{f}", .{time}));
    }

    for ([_]i64{ std.math.minInt(i64), std.math.maxInt(i64) }) |micros| {
        _ = try std.fmt.bufPrint(&buffer, "{f}", .{Time{ .micros = micros }});
    }

    var writer: std.Io.Writer = .fixed(&buffer);
    try Time.fromSeconds(1798174202).addDays(-1).formatSql(&writer);
    try std.testing.expectEqualStrings("2026-12-24 04:50:02", writer.buffered());
}
