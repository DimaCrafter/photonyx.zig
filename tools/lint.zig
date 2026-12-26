const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const leaks = @import("leaks.zig");
const exports = @import("exports.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.process.fatal("usage: lint <root file> <dir>...", .{});
    }

    var report: Report = .{ .arena = arena, .out = .init(arena) };
    const root = std.Io.Dir.cwd().readFileAllocOptions(io, args[1], arena, .unlimited, .of(u8), 0) catch |err| {
        std.process.fatal("failed to read the root file of the module {s}: {t}, set `.root` of `addLint`", .{ args[1], err });
    };
    try report.check(args[1], root, exports.analyze);

    for (args[2..]) |dir_path| {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| {
            std.process.fatal("failed to open {s}: {t}", .{ dir_path, err });
        };
        defer dir.close(io);

        var paths: std.ArrayList([]const u8) = .empty;
        var walker = try dir.walk(arena);
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".zig")) {
                try paths.append(arena, try arena.dupe(u8, entry.path));
            }
        }

        std.mem.sort([]const u8, paths.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        for (paths.items) |path| {
            const source = try dir.readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0);
            try report.check(try std.fs.path.join(arena, &.{ dir_path, path }), source, leaks.analyze);
        }
    }

    if (report.count != 0) {
        try std.Io.File.stderr().writeStreamingAll(io, report.out.written());
        std.process.exit(1);
    }
}

pub const Problem = struct {
    token: Ast.TokenIndex,
    message: []const u8,
};

const Report = struct {
    arena: Allocator,
    out: std.Io.Writer.Allocating,
    count: usize = 0,

    fn check(self: *Report, path: []const u8, source: [:0]const u8, analyze: *const fn (Allocator, *const Ast) Allocator.Error![]const Problem) !void {
        const tree = try Ast.parse(self.arena, source, .{ .mode = .zig });
        // The compiler reports them
        if (tree.errors.len != 0) return;

        const writer = &self.out.writer;
        for (try analyze(self.arena, &tree)) |problem| {
            const location = tree.tokenLocation(0, problem.token);
            try writer.print("{s}:{d}:{d}: error: {s}\n{s}\n", .{
                path,
                location.line + 1,
                location.column + 1,
                problem.message,
                source[location.line_start..location.line_end],
            });

            try writer.splatByteAll(' ', location.column);
            try writer.writeAll("^\n");
            self.count += 1;
        }
    }
};

/// `// lint: ignore` on the same line or on the line above
pub fn isIgnored(tree: *const Ast, token: Ast.TokenIndex) bool {
    const location = tree.tokenLocation(0, token);
    const above = std.mem.trimEnd(u8, tree.source[0..location.line_start], "\r\n");
    const start = if (std.mem.lastIndexOfScalar(u8, above, '\n')) |i| i + 1 else 0;
    const previous = std.mem.trim(u8, above[start..], " \t");

    return std.mem.indexOf(u8, tree.source[location.line_start..location.line_end], "// lint: ignore") != null or
        std.mem.startsWith(u8, previous, "// lint: ignore");
}
