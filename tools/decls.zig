const std = @import("std");
const Ast = std.zig.Ast;

const Function = struct {
    name: []const u8,
    line: usize,
    /// Takes only the request and returns nothing
    handler: bool,
};

const File = struct {
    path: []const u8,
    valid: bool,
    functions: []const Function,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.process.fatal("usage: decls <dir> <output>", .{});
    }

    var dir = try std.Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer dir.close(io);

    var files: std.ArrayList(File) = .empty;
    var walker = try dir.walk(arena);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) {
            continue;
        }

        const path = try arena.dupe(u8, entry.path);
        const source = try dir.readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0);
        std.mem.replaceScalar(u8, path, '\\', '/');

        try files.append(arena, try parse(arena, path, source));
    }

    std.mem.sort(File, files.items, {}, struct {
        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);

    const json = try std.json.Stringify.valueAlloc(arena, .{ .files = files.items }, .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = json });
}

fn parse(arena: std.mem.Allocator, path: []const u8, source: [:0]const u8) !File {
    const ast = try Ast.parse(arena, source, .{ .mode = .zig });
    if (ast.errors.len != 0) {
        return .{ .path = path, .valid = false, .functions = &.{} };
    }

    var functions: std.ArrayList(Function) = .empty;
    for (ast.rootDecls()) |node| {
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = ast.fullFnProto(&buffer, node) orelse continue;
        const visibility = proto.visib_token orelse continue;
        if (!std.mem.eql(u8, ast.tokenSlice(visibility), "pub")) continue;

        const token = proto.name_token orelse continue;
        const raw = ast.tokenSlice(token);
        try functions.append(arena, .{
            .name = if (raw[0] == '@') try std.zig.string_literal.parseAlloc(arena, raw[1..]) else raw,
            .line = ast.tokenLocation(0, token).line + 1,
            .handler = isHandler(&ast, proto),
        });
    }

    return .{ .path = path, .valid = true, .functions = functions.items };
}

/// Types are compared as text, so aliases of `HttpContext` are not recognized
fn isHandler(ast: *const Ast, proto: Ast.full.FnProto) bool {
    var params = proto.iterate(ast);
    const param = params.next() orelse return false;
    if (params.next() != null) return false;

    const param_type = ast.getNodeSource(param.type_expr orelse return false);
    if (param_type[0] != '*' or !std.mem.endsWith(u8, param_type, "HttpContext")) return false;

    // `!` of an inferred error set is not a part of the node
    const result = ast.getNodeSource(proto.ast.return_type.unwrap() orelse return false);
    return std.mem.eql(u8, result, "void") or std.mem.endsWith(u8, result, "!void");
}
