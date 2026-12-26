const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

// Finds database queries and records that are never freed, or are freed twice,
// strings of freed records that are stored with `setLocal`, and copies of record strings that are changed.
// There are no types in the AST, so models are recognized by names: `@import("db").<group>.<Model>`.
// When a value leaves the function in a way that is not understood, nothing is reported.

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.process.fatal("usage: leaks <dir>...", .{});
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var count: usize = 0;
    for (args[1..]) |root| {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
            std.process.fatal("failed to open {s}: {t}", .{ root, err });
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
            const tree = try Ast.parse(arena, source, .{ .mode = .zig });
            if (tree.errors.len != 0) {
                continue;
            }

            for (try analyze(arena, &tree)) |problem| {
                const location = tree.tokenLocation(0, problem.token);
                try out.writer.print("{s}{c}{s}:{d}:{d}: error: {s}\n{s}\n", .{
                    root,
                    std.fs.path.sep,
                    path,
                    location.line + 1,
                    location.column + 1,
                    problem.message,
                    source[location.line_start..location.line_end],
                });

                try out.writer.splatByteAll(' ', location.column);
                try out.writer.writeAll("^\n");
                count += 1;
            }
        }
    }

    if (count != 0) {
        try std.Io.File.stderr().writeStreamingAll(io, out.written());
        std.process.exit(1);
    }
}

pub const Problem = struct {
    token: Ast.TokenIndex,
    message: []const u8,
};

pub fn analyze(arena: Allocator, tree: *const Ast) Error![]const Problem {
    var globals: std.StringHashMapUnmanaged(Node) = .empty;
    for (tree.rootDecls()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        const value = decl.ast.init_node.unwrap() orelse continue;
        try globals.put(arena, tree.tokenSlice(decl.ast.mut_token + 1), value);
    }

    var problems: std.ArrayList(Problem) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node = @fromBackingInt(@as(u32, @intCast(i)));
        const body = switch (tree.nodeTag(node)) {
            .fn_decl => tree.nodeData(node).node_and_node[1],
            .test_decl => tree.nodeData(node).opt_token_and_node[1],
            else => continue,
        };

        var function: Function = .{ .arena = arena, .tree = tree, .globals = &globals };
        _ = try function.eval(body);
        for (function.resources.items) |resource| {
            if (resource.problem) |problem| {
                try function.problems.append(arena, problem.value);
            }
        }

        for (function.problems.items) |problem| {
            if (!isIgnored(tree, problem.token)) try problems.append(arena, problem);
        }
    }

    std.mem.sort(Problem, problems.items, {}, struct {
        fn lessThan(_: void, a: Problem, b: Problem) bool {
            return a.token < b.token;
        }
    }.lessThan);

    return problems.items;
}

/// `// lint: ignore` on the same line or on the line above
fn isIgnored(tree: *const Ast, token: Ast.TokenIndex) bool {
    const location = tree.tokenLocation(0, token);
    const above = std.mem.trimEnd(u8, tree.source[0..location.line_start], "\r\n");
    const start = if (std.mem.lastIndexOfScalar(u8, above, '\n')) |i| i + 1 else 0;
    const previous = std.mem.trim(u8, above[start..], " \t");

    return std.mem.indexOf(u8, tree.source[location.line_start..location.line_end], "// lint: ignore") != null or
        std.mem.startsWith(u8, previous, "// lint: ignore");
}

const Value = struct {
    kind: Kind = .other,
    /// Number of names after `@import("db")`
    depth: u8 = 0,
    resource: ?usize = null,
    /// Record that the value points into, for example `it.name`
    source: ?usize = null,
    /// `from` in `.from(it.name)`: a number copied from a record has no such token, a string has
    string_token: ?Ast.TokenIndex = null,

    /// `items` is the result of `list.items()`, `element` is one of them, both have only `source`
    const Kind = enum { other, null, path, query, owned_query, record, items, element };
    const other: Value = .{};

    fn isModel(self: Value) bool {
        return self.kind == .path and self.depth == 2;
    }
};

const Resource = struct {
    token: Ast.TokenIndex,
    is_query: bool,
    name: ?[]const u8 = null,
    /// Scope of the first variable that holds the value
    scope: ?usize = null,
    /// Where it was passed to `defer`, `moveTo` or `own`
    handled_at: ?Ast.TokenIndex = null,
    problem: ?struct { weight: Weight, value: Problem } = null,

    // a value that is never freed is not worth a separate message for each exit
    const Weight = enum(u8) { exit, never };

    fn what(self: Resource) []const u8 {
        return if (self.is_query) "query" else "result";
    }
};

const Status = enum {
    absent,
    live,
    /// `defer value.deinit()`
    deferred,
    freed,
    /// Belongs to the request
    owned,
    unknown,
};

const Slot = struct {
    status: Status = .absent,
    has_errdefer: bool = false,
    /// String of this record that is stored with `setLocal`
    stored_at: ?Ast.TokenIndex = null,
};

const State = struct {
    slots: std.ArrayList(Slot) = .empty,
    reachable: bool = true,

    fn clone(self: State, arena: Allocator) Error!State {
        return .{ .slots = try self.slots.clone(arena), .reachable = self.reachable };
    }
};

/// Target of `break` and `continue`
const Frame = struct {
    label: ?[]const u8,
    is_loop: bool,
    scope: usize,
    exits: ?State = null,
};

const Local = struct {
    name: []const u8,
    scope: usize,
    value: Value,
    /// Record field in `var name = it.name;`
    copy_of: ?Node = null,
};

const Function = struct {
    arena: Allocator,
    tree: *const Ast,
    globals: *const std.StringHashMapUnmanaged(Node),

    state: State = .{},
    resources: std.ArrayList(Resource) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    locals: std.ArrayList(Local) = .empty,
    frames: std.ArrayList(*Frame) = .empty,
    scope: usize = 0,
    in_defer: enum { no, always, on_error } = .no,
    global_depth: usize = 0,

    fn eval(self: *Function, node: Node) Error!Value {
        const tree = self.tree;
        const data = tree.nodeData(node);

        switch (tree.nodeTag(node)) {
            .identifier => {
                return self.evalIdentifier(tree.tokenSlice(tree.nodeMainToken(node)));
            },
            .grouped_expression, .unwrap_optional => {
                return self.eval(data.node_and_token[0]);
            },
            .@"comptime", .@"nosuspend" => {
                return self.eval(data.node);
            },

            .field_access => {
                const target = try self.eval(data.node_and_token[0]);
                if (target.kind == .path) return .{ .kind = .path, .depth = target.depth +| 1 };
                if (target.kind == .record) return .{ .source = target.resource };
                if (target.kind == .items) return .other;
                return .{ .source = target.source };
            },

            .call, .call_comma, .call_one, .call_one_comma => {
                return self.evalCall(node);
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                return self.evalBuiltin(node);
            },

            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                return self.evalBlock(node);
            },
            .@"if", .if_simple => {
                return self.evalIf(tree.fullIf(node).?);
            },
            .@"while", .while_simple, .while_cont => {
                return self.evalWhile(tree.fullWhile(node).?);
            },
            .@"for", .for_simple => {
                return self.evalFor(tree.fullFor(node).?);
            },
            .@"switch", .switch_comma => {
                return self.evalSwitch(tree.fullSwitch(node).?);
            },

            .local_var_decl, .simple_var_decl, .aligned_var_decl, .global_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                const value = if (decl.ast.init_node.unwrap()) |init_node| try self.eval(init_node) else Value.other;

                try self.bind(tree.tokenSlice(decl.ast.mut_token + 1), value);
                if (tree.tokenTag(decl.ast.mut_token) == .keyword_var and isFieldCopy(tree, value, decl.ast.init_node)) {
                    self.locals.items[self.locals.items.len - 1].copy_of = decl.ast.init_node.unwrap();
                }

                return .other;
            },

            .assign => {
                const target, const source = data.node_and_node;
                const value = try self.eval(source);
                if (self.isDiscard(target)) {
                    return .other;
                }

                if (tree.nodeTag(target) == .identifier) {
                    if (self.findLocal(tree.getNodeSource(target))) |local| local.copy_of = null;
                }

                const old = try self.eval(target);
                if (old.resource == null or old.resource != value.resource) {
                    self.escape(old);
                    self.escape(value);
                }

                return .other;
            },

            .@"defer", .@"errdefer" => {
                if (self.in_defer != .no) {
                    return .other;
                }

                self.in_defer = if (tree.nodeTag(node) == .@"defer") .always else .on_error;
                defer self.in_defer = .no;

                _ = try self.eval(data.node);
                return .other;
            },

            .@"return" => {
                var on_error = false;
                if (data.opt_node.unwrap()) |operand| {
                    on_error = tree.nodeTag(operand) == .error_value;
                    self.escape(try self.eval(operand));
                }

                // `return err` can not be told from `return value`
                try self.leave(node, 0, on_error or data.opt_node != .none);
                self.state.reachable = false;
                return .other;
            },

            .@"break", .@"continue" => {
                const label, const operand = data.opt_token_and_opt_node;
                if (operand.unwrap()) |value| {
                    self.escape(try self.eval(value));
                }

                if (self.findFrame(if (label.unwrap()) |token| tree.tokenSlice(token) else null)) |frame| {
                    try self.leave(node, frame.scope, false);
                    try self.addExit(frame);
                }

                self.state.reachable = false;
                return .other;
            },

            .@"try" => {
                const value = try self.eval(data.node);
                if (value.kind != .record) {
                    try self.leave(node, 0, true);
                    return value;
                }

                // On an error the record was not created
                const created = try self.state.clone(self.arena);
                self.setAbsent(value);
                try self.leave(node, 0, true);
                self.state = created;
                return value;
            },

            .@"orelse", .@"catch" => {
                const left, const right = data.node_and_node;
                const value = try self.eval(left);

                const before = try self.state.clone(self.arena);
                if (tree.nodeTag(node) == .@"orelse" or value.kind == .record) {
                    self.setAbsent(value);
                }

                const fallback = try self.eval(right);
                return self.join(value, before, fallback);
            },

            .bool_and, .bool_or => {
                const left, const right = data.node_and_node;
                _ = try self.eval(left);

                const before = try self.state.clone(self.arena);
                self.assume(left, tree.nodeTag(node) == .bool_and);
                _ = try self.eval(right);
                try self.merge(before);
                return .other;
            },

            .unreachable_literal => {
                self.state.reachable = false;
                return .other;
            },

            .address_of => {
                const value = try self.eval(data.node);
                self.escape(value);
                return .{ .source = value.source };
            },

            .array_access => {
                const target = try self.eval(data.node_and_node[0]);
                _ = try self.eval(data.node_and_node[1]);
                return elementOf(target);
            },

            .bool_not, .negation, .negation_wrap, .bit_not => {
                _ = try self.eval(data.node);
                return .other;
            },

            // zig fmt: off
            .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal,
            .mul, .div, .mod, .mul_wrap, .mul_sat, .add, .sub, .array_cat, .add_wrap, .sub_wrap, .add_sat, .sub_sat,
            .shl, .shl_sat, .shr, .bit_and, .bit_xor, .bit_or,
            // zig fmt: on
            => {
                _ = try self.eval(data.node_and_node[0]);
                _ = try self.eval(data.node_and_node[1]);
                return .other;
            },

            // zig fmt: off
            .struct_init, .struct_init_comma, .struct_init_one, .struct_init_one_comma,
            .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma,
            .array_init, .array_init_comma, .array_init_one, .array_init_one_comma,
            .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma,
            // zig fmt: on
            => {
                const value = try self.evalArgument(node, false);
                return .{ .source = value.source, .string_token = value.string_token };
            },

            // zig fmt: off
            .number_literal, .char_literal, .string_literal, .multiline_string_literal, .enum_literal, .error_value,
            .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing,
            .container_decl_arg, .container_decl_arg_trailing, .tagged_union, .tagged_union_trailing,
            .tagged_union_two, .tagged_union_two_trailing, .tagged_union_enum_tag, .tagged_union_enum_tag_trailing,
            // zig fmt: on
            => return .other,

            else => {
                self.escapeNames(node);
                return .other;
            },
        }
    }

    fn evalIdentifier(self: *Function, name: []const u8) Error!Value {
        if (std.mem.eql(u8, name, "null")) return .{ .kind = .null };
        if (self.findLocal(name)) |local| return local.value;

        const node = self.globals.get(name) orelse return .other;
        switch (self.tree.nodeTag(node)) {
            .identifier, .field_access, .builtin_call_two => {},
            else => return .other,
        }

        // `const a = a;` is an error, but it must not hang the tool
        if (self.global_depth > 16) {
            return .other;
        }

        self.global_depth += 1;
        defer self.global_depth -= 1;

        const value = try self.eval(node);
        return if (value.kind == .path) value else .other;
    }

    fn evalCall(self: *Function, node: Node) Error!Value {
        const tree = self.tree;
        var buffer: [1]Node = undefined;
        const call = tree.fullCall(&buffer, node).?;

        const callee = call.ast.fn_expr;
        if (tree.nodeTag(callee) != .field_access) {
            _ = try self.eval(callee);

            var last: Value = .other;
            for (call.ast.params) |param| {
                last = try self.evalArgument(param, false);
            }

            if (tree.nodeTag(callee) == .enum_literal and call.ast.params.len == 1) {
                return stringOf(last, tree.nodeMainToken(callee), tree);
            }

            return .other;
        }

        const target_node, const name_token = tree.nodeData(callee).node_and_token;
        const name = tree.tokenSlice(name_token);
        const target = try self.eval(target_node);

        if (is(name, &.{"own"}) and call.ast.params.len == 1) {
            const value = try self.eval(call.ast.params[0]);
            try self.free(value, name_token, .owned);
            return value;
        }

        const borrows = is(name, &.{ "send", "sendJson", "pick", "from", "print", "debug", "info", "warn", "err" });
        var last: Value = .other;
        for (call.ast.params) |param| {
            last = try self.evalArgument(param, borrows);
        }

        if (is(name, &.{"setLocal"})) {
            try self.storeString(last);
            return .other;
        }

        // `p.String.from` copies, unlike `p.Str.from`
        const copies = std.mem.eql(u8, tree.tokenSlice(name_token - 2), "String");
        if (call.ast.params.len == 1 and !copies) {
            const string = stringOf(last, name_token, tree);
            if (string.source != null) return string;
        }

        if (target.source != null and target.kind == .other) {
            if (is(name, &.{ "str", "trim" })) {
                return .{ .source = target.source, .string_token = target.string_token orelse name_token };
            }

            if (is(name, &.{"slice"})) return .{ .source = target.source };
        }

        if (target.kind == .record and is(name, &.{"items"})) {
            return .{ .kind = .items, .source = target.resource };
        }

        if (is(name, &.{ "append", "prepend", "set", "deinit" }) and tree.nodeTag(target_node) == .identifier) {
            try self.checkCopy(tree.getNodeSource(target_node), name_token);
        }

        if (is(name, &.{ "exit", "fatal", "panic" })) {
            self.state.reachable = false;
            return .other;
        }

        if (target.isModel()) {
            if (is(name, &.{ "on", "in" })) {
                return target;
            }

            if (is(name, &.{ "where", "select" })) {
                return self.create(.query, name_token, .live);
            }

            if (is(name, &.{"find"})) {
                return self.create(.record, name_token, .live);
            }

            return .other;
        }

        switch (target.kind) {
            .query => {
                if (is(name, &.{ "where", "select", "selectColumns", "limit", "orderBy", "forUpdate", "debug" })) {
                    return target;
                }

                if (is(name, &.{ "rows", "row" })) {
                    try self.free(target, name_token, .freed);
                    return .other;
                }

                if (is(name, &.{ "first", "all" })) {
                    return self.create(.record, name_token, .live);
                }

                if (is(name, &.{"moveTo"})) {
                    try self.free(target, name_token, .owned);
                    return .{ .kind = .owned_query, .resource = target.resource };
                }
            },
            .owned_query => {
                if (is(name, &.{ "first", "all" })) {
                    return self.create(.record, name_token, .owned);
                }
            },
            else => {},
        }

        if (is(name, &.{"deinit"})) {
            try self.free(target, name_token, .freed);
        }

        return .other;
    }

    /// For a structure returns the first string that points into a record
    fn evalArgument(self: *Function, node: Node, borrows: bool) Error!Value {
        var buffer: [2]Node = undefined;
        if (self.tree.fullStructInit(&buffer, node)) |init| {
            return self.evalItems(init.ast.fields, borrows);
        } else if (self.tree.fullArrayInit(&buffer, node)) |init| {
            return self.evalItems(init.ast.elements, borrows);
        }

        const value = try self.eval(node);
        if (!borrows) self.escape(value);
        return value;
    }

    fn evalItems(self: *Function, items: []const Node, borrows: bool) Error!Value {
        var result: Value = .other;
        for (items) |item| {
            const value = try self.evalArgument(item, borrows);
            if (result.string_token == null and value.string_token != null) {
                result = value;
            }
        }

        return result;
    }

    fn checkCopy(self: *Function, name: []const u8, token: Ast.TokenIndex) Error!void {
        const local = self.findLocal(name) orelse return;
        const field = self.tree.getNodeSource(local.copy_of orelse return);
        const message = try self.format(
            "`{s}` is a copy of `{s}`, changing it breaks the record: use `&{s}` or `p.String.from({s})`",
            .{ name, field, field, field },
        );
        try self.problems.append(self.arena, .{ .token = token, .message = message });
    }

    fn storeString(self: *Function, value: Value) Error!void {
        const token = value.string_token orelse return;
        const index = value.source orelse return;
        const current = self.slot(index);

        switch (current.status) {
            .live => current.stored_at = token,
            .deferred, .freed => try self.reportStored(index, token),
            .absent, .owned, .unknown => {},
        }
    }

    fn reportStored(self: *Function, index: usize, token: Ast.TokenIndex) Error!void {
        if (!self.state.reachable) return;

        const resource = self.resources.items[index];
        const message = try self.format(
            "string of `{s}` is stored until the request end, but `deinit` on line {d} frees it: use `ctx.own` or `.moveTo(ctx)` instead of `deinit`",
            .{ resource.name orelse "result", self.lineOf(resource.handled_at.?) },
        );
        try self.problems.append(self.arena, .{ .token = token, .message = message });
    }

    fn evalBuiltin(self: *Function, node: Node) Error!Value {
        const tree = self.tree;
        var buffer: [2]Node = undefined;
        const params = tree.builtinCallParams(&buffer, node).?;
        const name = tree.tokenSlice(tree.nodeMainToken(node));

        if (is(name, &.{"@import"})) {
            const is_db = params.len == 1 and std.mem.eql(u8, tree.getNodeSource(params[0]), "\"db\"");
            return if (is_db) .{ .kind = .path } else .other;
        }

        if (is(name, &.{"@as"}) and params.len == 2) {
            return self.eval(params[1]);
        }

        for (params) |param| {
            _ = try self.evalArgument(param, false);
        }

        if (is(name, &.{"@panic"})) {
            self.state.reachable = false;
        }

        return .other;
    }

    fn evalBlock(self: *Function, node: Node) Error!Value {
        const tree = self.tree;
        const brace = tree.nodeMainToken(node);
        const has_label = brace >= 2 and tree.tokenTag(brace - 1) == .colon and tree.tokenTag(brace - 2) == .identifier;

        var frame: Frame = .{
            .label = if (has_label) tree.tokenSlice(brace - 2) else null,
            .is_loop = false,
            .scope = self.scope,
        };
        try self.frames.append(self.arena, &frame);

        self.scope += 1;
        var buffer: [2]Node = undefined;
        for (tree.blockStatements(&buffer, node).?) |statement| {
            const first_new = self.resources.items.len;
            _ = try self.eval(statement);
            try self.reportUnbound(first_new);
        }
        try self.closeScope();

        _ = self.frames.pop();
        if (frame.exits) |exits| {
            try self.merge(exits);
        }

        return .other;
    }

    fn evalIf(self: *Function, info: Ast.full.If) Error!Value {
        const value = try self.eval(info.ast.cond_expr);
        var otherwise = try self.state.clone(self.arena);

        self.scope += 1;
        self.assume(info.ast.cond_expr, true);

        if (info.payload_token) |token| {
            try self.bind(self.payloadName(token), value);
        }

        const then_value = try self.eval(info.ast.then_expr);
        try self.closeScope();

        std.mem.swap(State, &self.state, &otherwise);
        self.assume(info.ast.cond_expr, false);
        if (info.payload_token != null) {
            self.setAbsent(value);
        }

        const else_value = if (info.ast.else_expr.unwrap()) |node| try self.eval(node) else Value{ .kind = .null };
        return self.join(then_value, otherwise, else_value);
    }

    fn evalWhile(self: *Function, info: Ast.full.While) Error!Value {
        const tree = self.tree;
        const condition = info.ast.cond_expr;
        const endless = std.mem.eql(u8, tree.getNodeSource(condition), "true");

        const value = try self.eval(condition);
        var before = try self.state.clone(self.arena);
        var frame: Frame = .{
            .label = if (info.label_token) |token| tree.tokenSlice(token) else null,
            .is_loop = true,
            .scope = self.scope,
        };
        try self.frames.append(self.arena, &frame);

        self.scope += 1;
        self.assume(condition, true);
        if (info.payload_token) |token| {
            try self.bind(self.payloadName(token), value);
        }

        _ = try self.eval(info.ast.then_expr);
        if (info.ast.cont_expr.unwrap()) |node| {
            _ = try self.eval(node);
        }

        try self.closeScope();
        _ = self.frames.pop();

        if (endless) {
            self.state.reachable = false;
        } else {
            std.mem.swap(State, &self.state, &before);
            self.assume(condition, false);
            if (info.payload_token != null) {
                self.setAbsent(value);
            }

            try self.merge(before);
        }

        if (info.ast.else_expr.unwrap()) |node| {
            self.escape(try self.eval(node));
        }

        if (frame.exits) |exits| {
            try self.merge(exits);
        }

        return .other;
    }

    fn evalFor(self: *Function, info: Ast.full.For) Error!Value {
        var elements: std.ArrayList(Value) = .empty;
        for (info.ast.inputs) |input| {
            const value = if (self.tree.nodeTag(input) == .for_range) Value.other else try self.eval(input);
            try elements.append(self.arena, elementOf(value));
        }

        const before = try self.state.clone(self.arena);
        var frame: Frame = .{
            .label = if (info.label_token) |token| self.tree.tokenSlice(token) else null,
            .is_loop = true,
            .scope = self.scope,
        };
        try self.frames.append(self.arena, &frame);

        self.scope += 1;
        var token = info.payload_token;
        for (elements.items) |element| {
            try self.bind(self.payloadName(token), element);
            token += if (self.tree.tokenTag(token) == .asterisk) 3 else 2;
        }

        _ = try self.eval(info.ast.then_expr);
        try self.closeScope();
        _ = self.frames.pop();

        try self.merge(before);
        if (info.ast.else_expr.unwrap()) |node| {
            self.escape(try self.eval(node));
        }

        if (frame.exits) |exits| {
            try self.merge(exits);
        }

        return .other;
    }

    fn evalSwitch(self: *Function, info: Ast.full.Switch) Error!Value {
        _ = try self.eval(info.ast.condition);

        const before = try self.state.clone(self.arena);
        var result: State = .{ .reachable = false };
        for (info.ast.cases) |node| {
            self.state = try before.clone(self.arena);
            self.scope += 1;
            self.escape(try self.eval(self.tree.fullSwitchCase(node).?.ast.target_expr));
            try self.closeScope();
            try self.merge(result);
            result = self.state;
        }

        self.state = result;
        return .other;
    }

    fn create(self: *Function, kind: Value.Kind, token: Ast.TokenIndex, status: Status) Error!Value {
        const index = self.resources.items.len;
        try self.resources.append(self.arena, .{
            .token = token,
            .is_query = kind == .query,
            .handled_at = if (status == .owned) token else null,
        });

        self.slot(index).* = .{ .status = status };

        return .{ .kind = kind, .resource = index };
    }

    fn slot(self: *Function, index: usize) *Slot {
        while (self.state.slots.items.len <= index) {
            self.state.slots.append(self.arena, .{}) catch @panic("OOM");
        }

        return &self.state.slots.items[index];
    }

    /// `deinit`, `moveTo` or `own`
    fn free(self: *Function, value: Value, token: Ast.TokenIndex, status: Status) Error!void {
        const index = value.resource orelse return;
        const resource = &self.resources.items[index];
        const current = self.slot(index);

        if (self.in_defer == .on_error) {
            if (current.status == .live) {
                current.has_errdefer = true;
                return;
            }
        }

        switch (current.status) {
            .live => {
                current.status = if (self.in_defer == .always) .deferred else status;
                resource.handled_at = token;

                if (current.status != .owned) {
                    if (current.stored_at) |stored_at| try self.reportStored(index, stored_at);
                }
            },
            .deferred, .freed, .owned => {
                if (self.state.reachable) {
                    const message = try self.freedTwiceMessage(resource.*, current.status);
                    try self.problems.append(self.arena, .{ .token = token, .message = message });
                }
                current.status = .unknown;
            },
            .absent, .unknown => {},
        }
    }

    fn freedTwiceMessage(self: *Function, resource: Resource, status: Status) Error![]const u8 {
        const line = self.lineOf(resource.handled_at.?);
        if (status == .owned) {
            return self.format("{s} is freed twice: it belongs to the request since line {d}", .{ resource.what(), line });
        }

        return self.format("{s} is freed twice: the first `deinit` is on line {d}", .{ resource.what(), line });
    }

    fn escape(self: *Function, value: Value) void {
        const index = value.resource orelse return;
        const current = self.slot(index);
        if (current.status == .live) current.status = .unknown;
    }

    fn setAbsent(self: *Function, value: Value) void {
        if (value.resource) |index| self.slot(index).* = .{};
    }

    /// Any mention of a tracked variable in code that is not understood
    fn escapeNames(self: *Function, node: Node) void {
        var token = self.tree.firstToken(node);
        const last = self.tree.lastToken(node);
        while (token <= last) : (token += 1) {
            if (self.tree.tokenTag(token) != .identifier) continue;
            if (self.findLocal(self.tree.tokenSlice(token))) |local| self.escape(local.value);
        }
    }

    fn bind(self: *Function, name: []const u8, value: Value) Error!void {
        try self.locals.append(self.arena, .{ .name = name, .scope = self.scope, .value = value });

        if (value.resource) |index| {
            const resource = &self.resources.items[index];
            if (resource.scope == null) {
                resource.scope = self.scope;
                resource.name = name;
            }
        }
    }

    fn findLocal(self: *Function, name: []const u8) ?*Local {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.locals.items[i].name, name)) {
                return &self.locals.items[i];
            }
        }

        return null;
    }

    fn findFrame(self: *Function, label: ?[]const u8) ?*Frame {
        var i = self.frames.items.len;
        while (i > 0) {
            i -= 1;

            const frame = self.frames.items[i];
            if (label) |name| {
                if (frame.label != null and std.mem.eql(u8, frame.label.?, name)) {
                    return frame;
                }
            } else if (frame.is_loop) {
                return frame;
            }
        }

        return null;
    }

    fn addExit(self: *Function, frame: *Frame) Error!void {
        const current = self.state;
        self.state = try current.clone(self.arena);
        if (frame.exits) |exits| {
            try self.merge(exits);
        }

        frame.exits = self.state;
        self.state = current;
    }

    fn closeScope(self: *Function) Error!void {
        for (self.resources.items, 0..) |*resource, index| {
            if (resource.scope != self.scope) {
                continue;
            }

            if (self.slot(index).status == .live) {
                try self.reportNever(index);
            }

            self.slot(index).* = .{};
            // A later scope of the same depth is another scope
            resource.scope = std.math.maxInt(usize);
        }

        while (self.locals.items.len > 0 and self.locals.items[self.locals.items.len - 1].scope == self.scope) {
            _ = self.locals.pop();
        }

        self.scope -= 1;
    }

    /// Values created by a statement that no variable refers to
    fn reportUnbound(self: *Function, first_new: usize) Error!void {
        for (self.resources.items[first_new..], first_new..) |resource, index| {
            if (resource.scope == null and self.slot(index).status == .live) {
                try self.reportNever(index);
                self.slot(index).status = .unknown;
            }
        }
    }

    fn reportNever(self: *Function, index: usize) Error!void {
        if (!self.state.reachable or self.in_defer != .no) return;

        const resource = &self.resources.items[index];
        const message = try self.neverFreedMessage(resource.*);
        resource.problem = .{ .weight = .never, .value = .{ .token = resource.token, .message = message } };
    }

    fn neverFreedMessage(self: *Function, resource: Resource) Error![]const u8 {
        const name = resource.name orelse {
            if (resource.is_query) return "query is never freed: add `.moveTo(ctx)` or keep it in a variable and `deinit` it";
            return "result is never freed: keep it in a variable and `deinit` it or use `ctx.own`";
        };

        if (resource.is_query) {
            return self.format("query `{s}` is never freed: add `defer {s}.deinit()` or `.moveTo(ctx)`", .{ name, name });
        }

        return self.format("result `{s}` is never freed: add `defer {s}.deinit()` or use `ctx.own`", .{ name, name });
    }

    /// The function or a block is left, values from the scopes deeper than `scope` must be freed
    fn leave(self: *Function, node: Node, scope: usize, on_error: bool) Error!void {
        if (!self.state.reachable or self.in_defer != .no) return;

        for (self.resources.items, 0..) |*resource, index| {
            const current = self.slot(index).*;
            if (current.status != .live or (on_error and current.has_errdefer)) continue;
            if (resource.scope != null and resource.scope.? <= scope) continue;
            if (resource.problem != null) continue;

            const message = try self.exitMessage(resource.*, node);
            resource.problem = .{ .weight = .exit, .value = .{ .token = resource.token, .message = message } };
        }
    }

    fn exitMessage(self: *Function, resource: Resource, exit: Node) Error![]const u8 {
        const token = self.tree.nodeMainToken(exit);
        const line = self.lineOf(token);

        if (self.tree.nodeTag(exit) == .@"try") {
            return self.format("{s} is not freed if `try` on line {d} fails", .{ resource.what(), line });
        }

        return self.format("{s} is not freed by `{s}` on line {d}", .{ resource.what(), self.tree.tokenSlice(token), line });
    }

    fn lineOf(self: *Function, token: Ast.TokenIndex) usize {
        return self.tree.tokenLocation(0, token).line + 1;
    }

    /// Values known to be `null` when `condition` is `outcome`
    fn assume(self: *Function, condition: Node, outcome: bool) void {
        const data = self.tree.nodeData(condition);
        switch (self.tree.nodeTag(condition)) {
            .grouped_expression => self.assume(data.node_and_token[0], outcome),
            .bool_not => self.assume(data.node, !outcome),
            .bool_and, .bool_or => |tag| {
                if ((tag == .bool_and) == outcome) {
                    self.assume(data.node_and_node[0], outcome);
                    self.assume(data.node_and_node[1], outcome);
                }
            },
            .equal_equal, .bang_equal => |tag| {
                if ((tag == .equal_equal) != outcome) return;

                const left, const right = data.node_and_node;
                if (self.tree.nodeTag(left) != .identifier or !std.mem.eql(u8, self.tree.getNodeSource(right), "null")) {
                    return;
                }

                if (self.findLocal(self.tree.getNodeSource(left))) |local| {
                    self.setAbsent(local.value);
                }
            },
            else => {},
        }
    }

    /// `self.state` is the state of the second branch
    fn join(self: *Function, first: Value, first_state: State, second: Value) Error!Value {
        const first_reachable = first_state.reachable;
        const second_reachable = self.state.reachable;
        try self.merge(first_state);

        if (!second_reachable) return first;
        if (!first_reachable) return second;
        if (second.resource == null) return first;
        if (first.resource == null or first.resource == second.resource) return second;

        // One variable holds one of two values
        self.escape(first);
        self.escape(second);
        return .other;
    }

    fn merge(self: *Function, other: State) Error!void {
        if (!other.reachable) return;
        if (!self.state.reachable) {
            self.state = try other.clone(self.arena);
            return;
        }

        for (other.slots.items, 0..) |theirs, index| {
            const ours = self.slot(index);
            if (ours.status == .absent) {
                ours.* = theirs;
            } else if (theirs.status != .absent) {
                if (ours.status != theirs.status) {
                    ours.status = .unknown;
                }

                ours.has_errdefer = ours.has_errdefer or theirs.has_errdefer;
                ours.stored_at = ours.stored_at orelse theirs.stored_at;
            }
        }
    }

    fn payloadName(self: *Function, token: Ast.TokenIndex) []const u8 {
        return self.tree.tokenSlice(if (self.tree.tokenTag(token) == .asterisk) token + 1 else token);
    }

    fn isDiscard(self: *Function, node: Node) bool {
        return std.mem.eql(u8, self.tree.getNodeSource(node), "_");
    }

    fn format(self: *Function, comptime fmt: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, fmt, args);
    }
};

fn elementOf(value: Value) Value {
    return if (value.kind == .items) .{ .kind = .element, .source = value.source } else .other;
}

/// `it.name` or `it.name.?`
fn isFieldCopy(tree: *const Ast, value: Value, init_node: Ast.Node.OptionalIndex) bool {
    const node = init_node.unwrap() orelse return false;
    if (value.source == null or value.kind != .other or value.string_token != null) return false;
    return switch (tree.nodeTag(node)) {
        .field_access, .unwrap_optional => true,
        else => false,
    };
}

/// Result of `from(value)` when `value` points into a record
fn stringOf(value: Value, token: Ast.TokenIndex, tree: *const Ast) Value {
    if (value.source == null or !is(tree.tokenSlice(token), &.{ "from", "fromNative" })) return .other;
    return .{ .source = value.source, .string_token = token };
}

fn is(name: []const u8, names: []const []const u8) bool {
    for (names) |item| {
        if (std.mem.eql(u8, item, name)) {
            return true;
        }
    }

    return false;
}
