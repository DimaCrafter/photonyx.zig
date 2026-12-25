const std = @import("std");
const common = @import("./common.zig");
const c_str = common.c_str;

const Json = @import("./json.zig").Json;
const Reader = @import("./reader.zig").Reader;
const Error = @import("./error.zig").Error;
const diag = @import("./diag.zig");

extern "C" fn get_config() callconv(.c) *const Config;
extern "C" fn config_get_path(config: *const Config, path: c_str) callconv(.c) *const Json;
extern "C" fn config_get_text(config: *const Config) callconv(.c) common.Slice(u8);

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
        var reader: Reader = .init(arena.allocator(), config_get_text(self).intoNative(), .{
            .ignore_unknown_fields = true,
            .strict_types = true,
        });

        return reader.parseAt(T, std.mem.span(path)) catch {
            defer arena.deinit();
            diag.err("Read config.json", describe(&reader));
            return error.Reported;
        };
    }
};

fn describe(reader: *const Reader) Error {
    const problems = reader.problems.items;
    if (problems.len == 1) {
        return Error.init(common.ra, "{s}", .{describeProblem(reader.arena, problems[0])});
    }

    var result = Error.init(common.ra, "{d} invalid values", .{problems.len});
    for (problems) |problem| {
        result = result.detail(describeProblem(reader.arena, problem));
    }

    return result;
}

/// Values are not shown: a config contains secrets
fn describeProblem(arena: std.mem.Allocator, problem: Reader.Problem) []const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeProblem(&out.writer, problem) catch @panic("OOM");
    return out.written();
}

fn writeProblem(writer: *std.Io.Writer, problem: Reader.Problem) !void {
    if (problem.path.len != 0) {
        try writer.writeByte('`');
        try problem.writeLocation(writer);
        try writer.writeAll("`: ");
    }

    try writer.writeAll(problem.message);
    if (problem.position) |position| {
        try writer.print(" (line {d}, column {d})", .{ position.line, position.column });
    }
}
