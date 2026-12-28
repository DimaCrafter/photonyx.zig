const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const lint = @import("lint.zig");
const Problem = lint.Problem;

// Finds functions of the root file that have a name known to the core, but are never called by it.
// In other files such names mean nothing.

const Rule = enum {
    /// Exported by photonyx.zig if it is public
    public,
    exported,
    /// The library has its own
    library,
    /// Uses the ABI of Rust
    rust,
};

const rules: std.StaticStringMap(Rule) = .initComptime(.{
    .{ "startup", .public },
    .{ "provide_routes", .exported },
    .{ "provide_middlewares", .exported },
    .{ "provide_jobs", .exported },
    .{ "provide_models", .exported },
    .{ "init_module", .library },
    .{ "rs_link", .rust },
    .{ "provide_database", .rust },
    .{ "provide_job_store", .rust },
    .{ "provide_session_store", .rust },
});

pub fn analyze(arena: Allocator, tree: *const Ast) Allocator.Error![]const Problem {
    var problems: std.ArrayList(Problem) = .empty;
    for (tree.rootDecls()) |node| {
        if (tree.nodeTag(node) != .fn_decl) continue;

        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node).?;
        const token = proto.name_token orelse continue;
        const name = tree.tokenSlice(token);
        const rule = rules.get(name) orelse continue;

        const advice = findProblem(tree, proto, rule) orelse continue;
        if (lint.isIgnored(tree, token)) continue;

        try problems.append(arena, .{
            .token = token,
            .message = try std.fmt.allocPrint(arena, "`{s}` {s}", .{ name, advice }),
        });
    }

    return problems.items;
}

fn findProblem(tree: *const Ast, proto: Ast.full.FnProto, rule: Rule) ?[]const u8 {
    const is_exported = if (proto.extern_export_inline_token) |token| tree.tokenTag(token) == .keyword_export else false;

    return switch (rule) {
        .public => if (is_exported or proto.visib_token != null) null else "is never called: add `pub`",
        .exported => if (is_exported) null else "is never called: add `export`",
        .library => "is already exported by photonyx.zig: rename the function",
        .rust => "is supported only in Rust modules: rename the function",
    };
}
