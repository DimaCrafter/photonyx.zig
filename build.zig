const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    _ = b.addModule("photonyx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}

const onyx_protocol = "2";

pub const ModelsOptions = struct {
    /// Project file `photonyx.json` location
    project: std.Build.LazyPath,
    /// The `photonyx` module of the project, imported by the generated code
    photonyx: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
};

pub const Models = struct {
    module: *std.Build.Module,
    /// The generator step. Compile steps that import `module` must depend on it.
    step: *std.Build.Step,
};

/// Call it once per build
///
///     const photonyx = b.dependency("photonyx", .{ .target = target, .optimize = optimize }).module("photonyx");
///     const models = @import("photonyx").addModels(b, .{
///         .project = b.path("photonyx.json"),
///         .photonyx = photonyx,
///         .target = target,
///         .optimize = optimize,
///     });
///     lib_mod.addImport("db", models.module);
///     lib.step.dependOn(models.step);
pub fn addModels(b: *std.Build, options: ModelsOptions) Models {
    const onyx = onyxPath(b);

    const gen = std.Build.Step.Run.create(b, "onyx models generate");
    gen.has_side_effects = true;
    gen.addArgs(&.{ onyx, "models", "generate", "--lang", "zig", "--protocol", onyx_protocol });
    gen.addArg("--project");
    gen.addFileArg(options.project);

    for (modelDirs(b, options.project), 0..) |dir, i| {
        const models_copy = b.addWriteFiles().addCopyDirectory(dir, b.fmt("models-{d}", .{i}), .{});
        gen.addDirectoryArg2(models_copy, .{ .prefix = "--watch-dir=" });
    }

    const gen_dir = std.Build.LazyPath.cache_root.path(b, "onyx/models");
    gen.addDirectoryArg2(gen_dir, .{});
    _ = gen.addDepFileOutputArg2("models.d", .{});

    b.step("models", "Generate model bindings").dependOn(&gen.step);

    const module = b.createModule(.{
        .root_source_file = gen_dir.path(b, "db.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    module.addImport("photonyx", options.photonyx);

    return .{ .module = module, .step = &gen.step };
}

pub const RoutesOptions = struct {
    /// Project file `photonyx.json` location
    project: std.Build.LazyPath,
};

/// Generates `routes.gen.zig` next to the controllers directory (`controllers` of the project
/// file, default `src/controllers`). Compile steps of the module must depend on the result.
///
///     lib.step.dependOn(@import("photonyx").addRoutes(b, .{ .project = b.path("photonyx.json") }));
///
/// Then in `src/root.zig`:
///
///     pub export fn provide_routes(router: *p.Router) void {
///         @import("routes.gen.zig").register(router);
///     }
pub fn addRoutes(b: *std.Build, options: RoutesOptions) *std.Build.Step {
    const project = readProject(b, "addRoutes", options.project);
    const sub_path = if (project.root.get("controllers")) |value|
        switch (value) {
            .string => |string| string,
            else => std.process.fatal("addRoutes: {s}: `controllers` must be a string", .{project.path}),
        }
    else
        "src/controllers";

    const absolute = std.fs.path.isAbsolute(sub_path);
    const controllers = if (absolute) b.graph.cwdRelativePath(sub_path) else options.project.dirname().path(b, sub_path);

    const dir_path = if (absolute) sub_path else b.pathJoin(&.{ project.dir, sub_path });
    const handle = std.Io.Dir.cwd().openDir(b.graph.io, dir_path, .{}) catch |err| {
        std.process.fatal("addRoutes: failed to open the controllers directory {s}: {t}", .{ dir_path, err });
    };
    handle.close(b.graph.io);

    const decls = b.addExecutable(.{
        .name = "photonyx-decls",
        .root_module = b.createModule(.{
            .root_source_file = b.dependencyFromBuildZig(@This(), .{}).path("tools/decls.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    // The copy makes contents of the directory an input of the step, new files included
    const parse = b.addRunArtifact(decls);
    parse.addDirectoryArg2(b.addWriteFiles().addCopyDirectory(controllers, "controllers", .{}), .{});
    const decls_json = parse.addOutputFileArg("decls.json");

    const gen = std.Build.Step.Run.create(b, "onyx routes generate");
    gen.has_side_effects = true;
    gen.addArgs(&.{ onyxPath(b), "routes", "generate", "--lang", "zig", "--protocol", onyx_protocol });
    gen.addArg("--project");
    gen.addFileArg(options.project);
    gen.addFileArg(decls_json);

    b.step("routes", "Generate route registration").dependOn(&gen.step);
    return &gen.step;
}

pub const LintOptions = struct {
    /// Root file of the module, relative to `build.zig`
    root: []const u8 = "src/root.zig",
    /// Directories with the module sources, relative to `build.zig`
    paths: []const []const u8 = &.{"src"},
};

/// Adds the `lint` step: finds queries and records that are not freed or are freed twice,
/// strings of freed records in local values, and functions for the core that it never calls
///
///     _ = @import("photonyx").addLint(b, .{});
pub fn addLint(b: *std.Build, options: LintOptions) *std.Build.Step {
    const lint = b.addExecutable(.{
        .name = "photonyx-lint",
        .root_module = b.createModule(.{
            .root_source_file = b.dependencyFromBuildZig(@This(), .{}).path("tools/lint.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    const run = b.addRunArtifact(lint);
    // Sources are not inputs of the step, so it can not be cached
    run.has_side_effects = true;
    run.setCwd(b.path("."));
    run.addArg(options.root);
    run.addArgs(options.paths);

    const step = b.step("lint", "Find records that are not freed and exports that are never called");
    step.dependOn(&run.step);
    return step;
}

fn onyxPath(b: *std.Build) []const u8 {
    if (b.available_options_map.contains("onyx")) {
        const value = b.user_input_options.get("onyx") orelse return "onyx";
        if (value == .scalar) {
            return value.scalar;
        } else {
            return "onyx";
        }
    }

    return b.option([]const u8, "onyx", "Path to the onyx executable (default: onyx from PATH)") orelse "onyx";
}

const Project = struct {
    path: []const u8,
    dir: []const u8,
    root: std.json.ObjectMap,
};

fn readProject(b: *std.Build, comptime caller: []const u8, project: std.Build.LazyPath) Project {
    const arena = b.graph.arena;

    const project_path = switch (project) {
        .src_path => |sp| sp.owner.root.joinString(arena, sp.sub_path) catch @panic("OOM"),
        .dependency => |dep| dep.dependency.builder.root.joinString(arena, dep.sub_path) catch @panic("OOM"),
        .cwd_relative => |p| p,
        .relative => |r| if (r.base == .cwd) r.sub_path else std.process.fatal(caller ++ ": .project must be a source path (b.path), not {f}", .{project}),
        .generated => std.process.fatal(caller ++ ": .project must be a source path (b.path), not a generated file", .{}),
    };
    b.dependOnFileContents(project);

    const source = std.Io.Dir.cwd().readFileAlloc(b.graph.io, project_path, arena, .limited(1 << 20)) catch |err|
        std.process.fatal(caller ++ ": failed to read the project file {s}: {t}", .{ project_path, err });
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, source, .{}) catch |err|
        std.process.fatal(caller ++ ": {s}: invalid JSON: {t}", .{ project_path, err });

    return .{
        .path = project_path,
        .dir = std.fs.path.dirname(project_path) orelse ".",
        .root = switch (root) {
            .object => |object| object,
            else => std.process.fatal(caller ++ ": {s}: expected an object", .{project_path}),
        },
    };
}

fn modelDirs(b: *std.Build, project: std.Build.LazyPath) []const std.Build.LazyPath {
    const graph = b.graph;
    const io = graph.io;
    const arena = graph.arena;

    const file = readProject(b, "addModels", project);
    const project_path = file.path;
    const project_dir = file.dir;

    const dbs = file.root.get("db") orelse return &.{};
    if (dbs != .object) std.process.fatal("addModels: {s}: `db` must be an object", .{project_path});

    var result: std.ArrayList(std.Build.LazyPath) = .empty;
    var it = dbs.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const explicit = switch (entry.value_ptr.*) {
            .object => |db| db.get("models"),
            else => std.process.fatal("addModels: {s}: db.{s} must be an object", .{ project_path, name }),
        };
        const sub_path = if (explicit) |value| switch (value) {
            .string => |string| string,
            else => std.process.fatal("addModels: {s}: db.{s}.models must be a string", .{ project_path, name }),
        } else b.fmt("src/models/{s}", .{name});

        const absolute = std.fs.path.isAbsolute(sub_path);
        const dir = if (absolute) graph.cwdRelativePath(sub_path) else project.dirname().path(b, sub_path);
        const dir_path = if (absolute) sub_path else b.pathJoin(&.{ project_dir, sub_path });

        if (std.Io.Dir.cwd().openDir(io, dir_path, .{})) |handle| {
            handle.close(io);
        } else |_| {
            if (explicit != null) continue;

            const parent = std.fs.path.dirname(sub_path) orelse "";
            if (std.Io.Dir.cwd().openDir(io, b.pathJoin(&.{ project_dir, parent }), .{})) |handle| {
                handle.close(io);
                b.dependOnDirectoryContents(project.dirname().path(b, parent));
            } else |_| graph.poisonCache();
            continue;
        }

        result.append(arena, dir) catch @panic("OOM");
    }

    return result.items;
}
