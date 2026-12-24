const std = @import("std");
const common = @import("./common.zig");
const c_str = common.c_str;

const Json = @import("./json.zig").Json;
const Reader = @import("./reader.zig").Reader;
const diag = @import("./diag.zig");

extern "C" fn get_config() callconv(.c) *const Config;
extern "C" fn config_get_path(config: *const Config, path: c_str) callconv(.c) *const Json;

pub const Config = opaque {
    pub inline fn borrow() *const Config {
        return get_config();
    }

    /// Returned value is owned by Photonyx
    pub inline fn get(self: *const Config, path: c_str) *const Json {
        return config_get_path(self, path);
    }

    /// Logs every invalid or missing key with its path. The result lives until the process ends.
    pub fn load(self: *const Config, comptime T: type, path: c_str) error{Reported}!T {
        var arena: std.heap.ArenaAllocator = .init(common.ra);
        var reader: Reader = .{ .arena = arena.allocator() };
        const json = self.get(path);

        if (json.kind() == .null and @typeInfo(T) != .optional) {
            reader.addProblem(std.mem.span(path), "is required", .{});
        } else if (reader.read(T, json, std.mem.span(path))) |value| {
            return value;
        } else |_| {}

        diag.err("Read config.json", reader.intoError(common.ra));
        arena.deinit();
        return error.Reported;
    }

    pub fn parse(self: *const Config, comptime T: type, path: c_str) !T {
        const raw = self.get(path).dump();
        defer common.strDeinit(raw);

        const parsed = try std.json.parseFromSlice(T, common.ra, raw[0..std.mem.len(raw)], .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });

        return parsed.value;
    }
};
