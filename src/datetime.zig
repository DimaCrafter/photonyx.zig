const std = @import("std");

const common = @import("./common.zig");
const Json = @import("./json.zig").Json;
const Time = @import("./time.zig").Time;

extern fn datetime_from_micros(timestamp: i64) callconv(.c) *DateTime;
extern fn datetime_deinit(value: *DateTime) callconv(.c) void;
extern fn datetime_to_micros(value: *const DateTime) callconv(.c) i64;
extern fn datetime_to_iso(value: *const DateTime) callconv(.c) common.c_str;

pub const DateTime = opaque {
    pub inline fn fromMicros(timestamp: i64) *DateTime {
        return datetime_from_micros(timestamp);
    }

    pub inline fn deinit(self: *DateTime) void {
        datetime_deinit(self);
    }

    pub fn time(self: *const DateTime) Time {
        return .{ .micros = datetime_to_micros(self) };
    }

    pub fn intoJson(self: *const DateTime) *Json {
        const raw = datetime_to_iso(self);
        defer common.strDeinit(raw);

        return Json.initStr(raw);
    }
};

pub const current_date: *DateTime = @ptrFromInt(std.math.maxInt(usize));
