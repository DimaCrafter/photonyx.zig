const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const photonyx = b.addModule("photonyx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Omit tests when imported as a library
    if (b.dep_prefix.len == 0) {
        addTests(b, photonyx, target, optimize);
    }
}

fn addTests(
    b: *std.Build,
    photonyx: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const step = b.step("test", "Run all tests, the ones in `test/` need the core");

    for ([_][]const u8{ "src/tests.zig", "tools/tests.zig" }) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        step.dependOn(&b.addRunArtifact(tests).step);
    }

    const options = b.addOptions();
    const core = b.option([]const u8, "core", "Path to the core for `test` (default: photonyx from PATH)");
    options.addOption([]const u8, "core", core orelse "photonyx");
    const mysql = b.option([]const u8, "mysql", "Path to the built photonyx-mysql for `test`, tests with a database are skipped without it");
    options.addOption(?[]const u8, "mysql", mysql);

    for ([_][2][]const u8{
        .{ "module", "test/module.zig" },
        .{ "jobs", "test/jobs/module.zig" },
        .{ "bad_jobs", "test/jobs/bad.zig" },
        .{ "startup_error", "test/startup/error.zig" },
        .{ "startup_void", "test/startup/void.zig" },
        .{ "startup_export", "test/startup/export.zig" },
        .{ "empty_limit", "test/startup/empty_limit.zig" },
        .{ "newer_core", "test/startup/newer_core.zig" },
    }) |item| {
        const name, const path = item;
        const module = b.addLibrary(.{
            .name = name,
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "photonyx", .module = photonyx }},
            }),
        });
        module.linker_allow_shlib_undefined = true;
        options.addOptionPath(name, module.getEmittedBin());
    }

    const tests = b.addTest(.{
        .name = "core",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/run.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addOptions("build_options", options);

    const run = b.addRunArtifact(tests);
    // The core is not an input of the step
    run.has_side_effects = true;
    step.dependOn(&run.step);
}

const onyx_protocol = "2";

pub const ModuleOptions = struct {
    /// Name of the built file, the core shows it in the log. `.name` of `build.zig.zon` by default.
    name: ?[]const u8 = null,
    /// Paths are relative to `build.zig`
    root: []const u8 = "src/root.zig",
    /// `photonyx.json` if it exists
    project: ?[]const u8 = null,
    /// `src/tests.zig` if it exists
    tests: ?[]const u8 = null,
    /// `false` to call `addModels` with other options or not at all
    models: bool = true,
    /// `false` to call `addLint` with other options or not at all
    lint: bool = true,
};

/// Adds everything that a usual module needs (models, routes, jobs, lint, test).
/// Returns dynamic library compile step.
///
///     _ = @import("photonyx").addModule(b, .{});
pub fn addModule(b: *std.Build, options: ModuleOptions) *std.Build.Step.Compile {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const photonyx = b.dependencyFromBuildZig(@This(), .{ .target = target, .optimize = optimize }).module("photonyx");

    const name = options.name orelse packageName(b);
    const lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(options.root),
            .target = target,
            .optimize = optimize,
            // Threads of the module must be threads of libc, which the core uses
            .link_libc = true,
            .imports = &.{.{ .name = "photonyx", .module = photonyx }},
        }),
    });
    lib.linker_allow_shlib_undefined = true;

    if (options.project orelse findFile(b, "photonyx.json")) |path| {
        const project = b.path(path);
        const file = readProject(b, "addModule", project);

        if (options.models and hasModels(file)) {
            const models = addModels(b, .{ .project = project, .photonyx = photonyx, .target = target, .optimize = optimize });
            lib.root_module.addImport("db", models.module);
            lib.step.dependOn(models.step);
        }

        if (hasSources(b, project, file, "controllers")) lib.step.dependOn(addRoutes(b, .{ .project = project }));
        if (hasSources(b, project, file, "jobs")) lib.step.dependOn(addJobs(b, .{ .project = project }));
    }

    // Without the `lib` prefix, as the core takes the name of the module from the file
    const file_name = b.fmt("{s}{s}", .{ name, target.result.os.tag.dynamicLibSuffix() });
    b.getInstallStep().dependOn(&b.addInstallArtifact(lib, .{ .dest_sub_path = file_name }).step);

    // ZLS build-on-save runs `check` in --watch mode
    b.step("check", "Check step for ZLS").dependOn(&lib.step);

    if (options.lint) {
        const sources = std.fs.path.dirname(options.root) orelse "src";
        _ = addLint(b, .{ .root = options.root, .paths = &.{sources} });
    }

    if (options.tests orelse findFile(b, "src/tests.zig")) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.step("test", "Test the files that do not need the core").dependOn(&b.addRunArtifact(tests).step);
    }

    return lib;
}

/// `@import("build.zig.zon")` would be the file of this library, not of the project
fn packageName(b: *std.Build) []const u8 {
    const arena = b.graph.arena;
    b.dependOnFileContents(b.path("build.zig.zon"));

    const path = b.root.joinString(arena, "build.zig.zon") catch @panic("OOM");
    const source = std.Io.Dir.cwd().readFileAllocOptions(b.graph.io, path, arena, .limited(1 << 20), .of(u8), 0) catch |err|
        std.process.fatal("addModule: failed to read {s}: {t}, set `.name`", .{ path, err });

    const ast = std.zig.Ast.parse(arena, source, .{ .mode = .zon }) catch @panic("OOM");
    const zoir = std.zig.ZonGen.generate(arena, ast, .{}) catch @panic("OOM");
    const root: std.zig.Zoir.Node.Index = .root;

    // Zig has already checked the file, `name` is required there
    const fields = root.get(&zoir).struct_literal;
    for (fields.names, 0..) |field, i| {
        if (std.mem.eql(u8, field.get(&zoir), "name")) {
            return fields.vals.at(@intCast(i)).get(&zoir).enum_literal.get(&zoir);
        }
    }

    unreachable;
}

fn findFile(b: *std.Build, comptime path: []const u8) ?[]const u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    if (!watchDir(b, b.path(dir), b.root.joinString(b.graph.arena, dir) catch @panic("OOM"))) return null;

    b.root.access(b.graph.io, path, .{}) catch return null;
    return path;
}

fn hasModels(project: Project) bool {
    const dbs = project.root.get("db") orelse return false;
    return dbs != .object or dbs.object.count() != 0;
}

fn hasSources(b: *std.Build, project: std.Build.LazyPath, file: Project, comptime key: []const u8) bool {
    if (file.root.contains(key)) return true;

    if (!watchDir(b, project.dirname().path(b, "src"), b.pathJoin(&.{ file.dir, "src" }))) return false;
    return isDir(b, b.pathJoin(&.{ file.dir, "src/" ++ key }));
}

/// The configuration is cached, so it has to be repeated when files appear in the directory or disappear.
/// Returns `false` if there is no such directory.
fn watchDir(b: *std.Build, dir: std.Build.LazyPath, path: []const u8) bool {
    if (isDir(b, path)) {
        b.dependOnDirectoryContents(dir);
        return true;
    }

    b.graph.poisonCache();
    return false;
}

fn isDir(b: *std.Build, path: []const u8) bool {
    const handle = std.Io.Dir.cwd().openDir(b.graph.io, path, .{}) catch return false;
    handle.close(b.graph.io);
    return true;
}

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
    const step = addCollector(b, "addRoutes", options.project, "controllers", "routes");
    b.step("routes", "Generate route registration").dependOn(step);
    return step;
}

pub const JobsOptions = struct {
    /// Project file `photonyx.json` location
    project: std.Build.LazyPath,
};

/// Generates `jobs.gen.zig` next to the jobs directory (`jobs` of the project file, default
/// `src/jobs`) from its files with a public `setup`. Compile steps of the module must depend on
/// the result.
///
///     lib.step.dependOn(@import("photonyx").addJobs(b, .{ .project = b.path("photonyx.json") }));
///
/// Then in `src/root.zig`:
///
///     pub export fn provide_jobs(jobs: *p.Jobs) void {
///         @import("jobs.gen.zig").register(jobs);
///     }
pub fn addJobs(b: *std.Build, options: JobsOptions) *std.Build.Step {
    const step = addCollector(b, "addJobs", options.project, "jobs", "jobs");
    b.step("jobs", "Generate job registration").dependOn(step);
    return step;
}

/// Runs `onyx <command> generate` for files of the directory from `key` of the project file
fn addCollector(
    b: *std.Build,
    comptime caller: []const u8,
    project_path: std.Build.LazyPath,
    comptime key: []const u8,
    comptime command: []const u8,
) *std.Build.Step {
    const project = readProject(b, caller, project_path);
    const sub_path = if (project.root.get(key)) |value|
        switch (value) {
            .string => |string| string,
            else => std.process.fatal(caller ++ ": {s}: `" ++ key ++ "` must be a string", .{project.path}),
        }
    else
        "src/" ++ key;

    const absolute = std.fs.path.isAbsolute(sub_path);
    const sources = if (absolute) b.graph.cwdRelativePath(sub_path) else project_path.dirname().path(b, sub_path);

    const dir_path = if (absolute) sub_path else b.pathJoin(&.{ project.dir, sub_path });
    const handle = std.Io.Dir.cwd().openDir(b.graph.io, dir_path, .{}) catch |err| {
        std.process.fatal(caller ++ ": failed to open the " ++ key ++ " directory {s}: {t}", .{ dir_path, err });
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
    parse.addDirectoryArg2(b.addWriteFiles().addCopyDirectory(sources, key, .{}), .{});
    const decls_json = parse.addOutputFileArg("decls.json");

    const gen = std.Build.Step.Run.create(b, "onyx " ++ command ++ " generate");
    gen.has_side_effects = true;
    gen.addArgs(&.{ onyxPath(b), command, "generate", "--lang", "zig", "--protocol", onyx_protocol });
    gen.addArg("--project");
    gen.addFileArg(project_path);
    gen.addFileArg(decls_json);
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
