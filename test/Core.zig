const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const io = std.testing.io;

const build_options = @import("build_options");

const Core = @This();

const start_timeout: Io.Timeout = .{
    .duration = .{ .raw = .fromSeconds(10), .clock = .awake },
};

pub const default_config =
    \\{"http": {"port": $port}}
;

var is_missing_reported = false;

arena: Allocator,
tmp: std.testing.TmpDir,
port: u16,
child: std.process.Child,
output_buffer: Io.File.MultiReader.Buffer(2),
output: Io.File.MultiReader,
client: std.http.Client,

pub const Options = struct {
    /// Path to the built module
    module: []const u8,
    /// Path to the built driver
    driver: ?[]const u8 = null,
    /// `$port` is replaced with a free port
    config: []const u8 = default_config,
};

/// Waits until the server accepts connections
pub fn start(arena: Allocator, options: Options) !*Core {
    const port = try freePort();
    const self = try arena.create(Core);
    self.arena = arena;
    self.port = port;
    self.tmp = try prepare(arena, options, port);
    errdefer self.tmp.cleanup();

    self.child = std.process.spawn(io, .{
        .argv = &.{try corePath(arena)},
        .cwd = .{ .dir = self.tmp.dir },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        return explain(err);
    };
    errdefer self.child.kill(io);

    self.output.init(arena, io, self.output_buffer.toStreams(), &.{ self.child.stdout.?, self.child.stderr.? });
    errdefer self.output.deinit();
    errdefer self.printLog();

    try self.waitLog("Listening on");

    self.client = .{ .allocator = arena, .io = io };
    return self;
}

pub fn stop(self: *Core) void {
    self.client.deinit();
    self.output.deinit();
    self.child.kill(io);
    self.tmp.cleanup();
}

/// As after a power failure, but `stop` is still required
pub fn crash(self: *Core) !void {
    try std.posix.kill(self.child.id.?, .KILL);
}

pub fn waitLog(self: *Core, text: []const u8) !void {
    const deadline = start_timeout.toDeadline(io);
    while (!self.hasLog(text)) {
        self.output.fill(64, deadline) catch |err| {
            return if (err == error.EndOfStream) error.CoreExited else err;
        };
    }
}

fn hasLog(self: *Core, text: []const u8) bool {
    for (0..2) |stream| {
        if (std.mem.find(u8, self.output.reader(stream).buffered(), text) != null) {
            return true;
        }
    }

    return false;
}

pub fn printLog(self: *Core) void {
    for (0..2) |stream| {
        std.debug.print("{s}", .{self.output.reader(stream).buffered()});
    }
}

pub const Response = struct {
    status: u16,
    /// With the status line
    head: []const u8,
    body: []const u8,

    pub fn header(self: Response, name: []const u8) ?[]const u8 {
        var headers: std.http.HeaderIterator = .init(self.head);
        while (headers.next()) |item| {
            if (std.ascii.eqlIgnoreCase(item.name, name)) {
                return item.value;
            }
        }

        return null;
    }

    pub fn expect(self: Response, status: u16, body: []const u8) !void {
        try std.testing.expectEqualStrings(body, self.body);
        try std.testing.expectEqual(status, self.status);
    }
};

pub fn get(self: *Core, path: []const u8) !Response {
    return self.request(.GET, path, null);
}

pub fn postJson(self: *Core, path: []const u8, body: []const u8) !Response {
    return self.request(.POST, path, body);
}

pub fn request(self: *Core, method: std.http.Method, path: []const u8, json: ?[]const u8) !Response {
    const url = try std.fmt.allocPrint(self.arena, "http://127.0.0.1:{d}{s}", .{ self.port, path });

    var req = try self.client.request(method, try .parse(url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .accept_encoding = .omit,
            .content_type = if (json == null) .omit else .{ .override = "application/json" },
        },
    });
    defer req.deinit();

    if (json) |body| {
        try req.sendBodyComplete(try self.arena.dupe(u8, body));
    } else {
        try req.sendBodiless();
    }

    var response = try req.receiveHead(&.{});
    // Reading of the body overwrites the head
    const head = try self.arena.dupe(u8, response.head.bytes);
    const status = @backingInt(response.head.status);
    const body = try response.reader(&.{}).allocRemaining(self.arena, .limited(1 << 20));

    return .{
        .status = status,
        .head = head,
        .body = body,
    };
}

pub const Exit = struct {
    code: u8,
    log: []const u8,

    pub fn expect(self: Exit, code: u8, text: []const u8) !void {
        errdefer std.debug.print("{s}", .{self.log});
        try std.testing.expectEqual(code, self.code);
        try std.testing.expect(std.mem.find(u8, self.log, text) != null);
        try std.testing.expect(std.mem.find(u8, self.log, "Listening on") == null);
    }
};

/// For modules and configs that the core must not start with
pub fn runToExit(arena: Allocator, options: Options) !Exit {
    return runOnPort(arena, options, try freePort());
}

pub fn runOnPort(arena: Allocator, options: Options, port: u16) !Exit {
    var tmp = try prepare(arena, options, port);
    defer tmp.cleanup();

    const result = std.process.run(arena, io, .{
        .argv = &.{try corePath(arena)},
        .cwd = .{ .dir = tmp.dir },
        .timeout = start_timeout,
    }) catch |err| {
        return explain(err);
    };

    const code = switch (result.term) {
        .exited => |code| code,
        else => return error.CoreCrashed,
    };

    return .{
        .code = code,
        .log = try std.mem.concat(arena, u8, &.{ result.stdout, result.stderr }),
    };
}

fn prepare(arena: Allocator, options: Options, port: u16) !std.testing.TmpDir {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();

    const module = try Io.Dir.cwd().realPathFileAlloc(io, options.module, arena);
    const link = try std.fmt.allocPrint(arena, "modules/test{s}", .{std.fs.path.extension(module)});
    try tmp.dir.createDir(io, "modules", .default_dir);
    try tmp.dir.symLink(io, module, link, .{});

    if (options.driver) |path| {
        const driver = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
        const driver_link = try std.fmt.allocPrint(arena, "modules/driver{s}", .{std.fs.path.extension(driver)});
        try tmp.dir.symLink(io, driver, driver_link, .{});
    }

    const config = try std.mem.replaceOwned(u8, arena, options.config, "$port", try std.fmt.allocPrint(arena, "{d}", .{port}));
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = config });
    return tmp;
}

/// The core runs in another directory, so a path from the command line has to be absolute
fn corePath(arena: Allocator) ![]const u8 {
    const path = build_options.core;
    if (std.mem.findScalar(u8, path, std.fs.path.sep) == null) {
        return path;
    }

    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| explain(err);
}

fn explain(err: anyerror) anyerror {
    if (err != error.FileNotFound) {
        return err;
    }

    if (!is_missing_reported) {
        is_missing_reported = true;
        std.debug.print("The core `{s}` is not found, set the path to it with -Dcore\n", .{build_options.core});
    }

    return error.CoreNotFound;
}

fn freePort() !u16 {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };

    var server = try address.listen(io, .{});
    defer server.deinit(io);

    return server.socket.address.getPort();
}
