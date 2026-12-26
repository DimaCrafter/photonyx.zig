const std = @import("std");

const Reader = @import("./reader.zig").Reader;

const common = @import("./common.zig");
const c_str = common.c_str;
const Slice = common.Slice;

const string = @import("./string.zig");
const Str = string.Str;
const OptStr = string.OptStr;

const HttpCode = @import("./codes.zig").HttpCode;
const Json = @import("./json.zig").Json;
const Session = @import("./session.zig").Session;
const sse = @import("./sse.zig");
const locals = @import("./locals.zig");
const owned = @import("./owned.zig");
const diag = @import("./diag.zig");
const rate_limit = @import("./rate_limit.zig");
const RateLimit = rate_limit.RateLimit;
const query_json = @import("./query.zig");
const path_param = @import("./param.zig");
const Error = @import("./error.zig").Error;
const oom = diag.oom;

extern "C" fn http_context_set_response(ctx: *HttpContext, res: *Response) callconv(.c) void;
extern "C" fn http_context_get_body_ref(ctx: *const HttpContext) callconv(.c) Slice(u8);
extern "C" fn http_context_get_request(ctx: *HttpContext) callconv(.c) *Request;
extern "C" fn http_context_get_response(ctx: *HttpContext) callconv(.c) *Response;
extern "C" fn http_context_get_session(ctx: *HttpContext) callconv(.c) *Session;
extern "C" fn http_context_get_address(ctx: *HttpContext) callconv(.c) Slice(u8);
extern "C" fn http_context_get_peer_address(ctx: *HttpContext) callconv(.c) Slice(u8);
extern "C" fn http_context_get_ip(ctx: *const HttpContext) callconv(.c) CIpAddress;
extern "C" fn http_context_limit(ctx: *HttpContext, key: Slice(u8), max: u32, window_secs: u32) callconv(.c) bool;
extern "C" fn http_context_get_method(ctx: *const HttpContext) callconv(.c) HttpMethod;
extern "C" fn http_context_get_param(ctx: *const HttpContext, name: Str) callconv(.c) OptStr;
extern "C" fn http_context_get_query_string(ctx: *const HttpContext) callconv(.c) Str;
extern "C" fn http_context_get_query(ctx: *HttpContext, name: Str) callconv(.c) OptStr;
extern "C" fn http_context_query_count(ctx: *HttpContext) callconv(.c) usize;
extern "C" fn http_context_query_at(ctx: *HttpContext, index: usize) callconv(.c) CQueryPair;
extern "C" fn http_context_local_get(ctx: *HttpContext, key: Slice(u8), fingerprint: u64, status: ?*u8) callconv(.c) ?*anyopaque;
extern "C" fn http_context_local_set(ctx: *HttpContext, key: Slice(u8), fingerprint: u64, ptr: ?*anyopaque, destroy: ?*const fn (?*anyopaque) callconv(.c) void) callconv(.c) bool;
extern "C" fn http_context_local_remove(ctx: *HttpContext, key: Slice(u8)) callconv(.c) bool;
extern "C" fn http_context_get_response_state(ctx: *const HttpContext) callconv(.c) ResponseState;
extern "C" fn http_context_stream_begin(ctx: *HttpContext) callconv(.c) bool;
extern "C" fn http_context_stream_write(ctx: *HttpContext, ptr: [*]const u8, size: usize) callconv(.c) bool;

pub const HttpMethod = enum(u8) { GET, POST, OPTIONS, PUT, PATCH, DELETE };

pub const ResponseState = enum(u8) {
    pending,
    /// Any code below 400, started streams included
    sent,
    failed,
    client_gone,
};

const CIpAddress = extern struct {
    /// 4 or 6
    family: u8,
    /// IPv4 address takes the first 4 bytes
    bytes: [16]u8,
};

const CQueryPair = extern struct { name: OptStr, value: OptStr };

var arena_key: []const u8 = "";

/// The arena is not shared between modules: the layout of `ArenaAllocator` depends on the compiler
pub fn setModule(name: []const u8) void {
    arena_key = std.fmt.allocPrint(common.ra, locals.reserved_prefix ++ "arena.v1/{s}", .{name}) catch |err| oom(err);
}

/// A given `Json` stays owned by the caller
fn dumpJson(value: anytype) c_str {
    const T = @TypeOf(value);
    if (T == *Json or T == *const Json) return value.dump();

    const json = Json.from(value);
    defer json.deinit();

    return json.dump();
}

pub const HttpContext = opaque {
    /// Calls `value.deinit()` when the request ends and returns `value`; `null` is passed through.
    /// `p.String` is passed by value and gives `p.Str`, use only the result after that.
    /// A slice must be allocated with `p.ra`: its memory is freed, `deinit` of items is not called.
    /// Values are freed in reverse order. Do not free them yourself after that.
    pub fn own(self: *HttpContext, value: anytype) owned.Owned(@TypeOf(value)) {
        if (@typeInfo(@TypeOf(value)) == .optional) {
            return if (value) |inner| self.own(inner) else null;
        }

        if (@TypeOf(value) == string.String) {
            _ = self.own(value.allocated());
            return value.str();
        }

        const info = @typeInfo(@TypeOf(value));
        if (info == .pointer and info.pointer.size == .slice) {
            const Box = owned.SliceBox(@TypeOf(value));
            const box = Box.create(value) catch |err| oom(err);
            self.ownRaw(box, Box.destroy);
            return value;
        }

        const destroy = comptime owned.destroyFn(@TypeOf(value));
        self.ownRaw(value, destroy);
        return value;
    }

    /// Like `own`, but with a custom function
    pub fn ownRaw(self: *HttpContext, ptr: *anyopaque, destroy: owned.Destroy) void {
        self.ownedList().push(ptr, destroy) catch |err| oom(err);
    }

    /// Memory that lives until the request ends, do not free it. Every call returns the same arena.
    pub fn arena(self: *HttpContext) std.mem.Allocator {
        const key = Slice(u8).fromNative(arena_key);
        if (http_context_local_get(self, key, 0, null)) |raw| {
            const existing: *std.heap.ArenaAllocator = @ptrCast(@alignCast(raw));
            return existing.allocator();
        }

        const created = createArena();
        self.ownRaw(created, destroyArena);
        if (!http_context_local_set(self, key, 0, created, null)) {
            @panic("The core rejected the arena of the request");
        }

        return created.allocator();
    }

    fn ownedList(self: *HttpContext) *owned.OwnedList {
        const key = Slice(u8).fromNative(owned.OwnedList.key);
        const fingerprint = owned.OwnedList.fingerprint;

        if (http_context_local_get(self, key, fingerprint, null)) |raw| {
            return @ptrCast(@alignCast(raw));
        }

        const list = owned.OwnedList.create() catch |err| oom(err);
        if (!http_context_local_set(self, key, fingerprint, list, owned.OwnedList.destroyAll)) {
            @panic("The core rejected the list of owned values");
        }

        return list;
    }

    /// Stores a request-scoped value.
    /// `T` must be an `extern struct` (or a primitive). A value stored earlier under the same key is destroyed.
    /// The value is destroyed when the request ends.
    pub fn setLocal(self: *HttpContext, comptime T: type, value: T) void {
        const key = comptime locals.keyOf(T);
        const fingerprint = comptime locals.fingerprintOf(T);

        const destroy = struct {
            fn call(raw: ?*anyopaque) callconv(.c) void {
                const typed: *T = @ptrCast(@alignCast(raw.?));
                if (comptime locals.hasDeinit(T)) {
                    typed.deinit();
                }

                common.ra.destroy(typed);
            }
        }.call;

        const ptr = common.ra.create(T) catch |err| oom(err);
        ptr.* = value;

        if (!http_context_local_set(self, Slice(u8).fromNative(key), fingerprint, ptr, destroy)) {
            common.ra.destroy(ptr);
            std.debug.panic("The core rejected local `{s}`", .{key});
        }
    }

    /// Returns `null` when there is none, or when it was stored by a module that has another layout of the type.
    /// The pointer is valid until the request end or the next `setLocal` or `removeLocal` for `T`.
    pub fn local(self: *HttpContext, comptime T: type) ?*T {
        const key = comptime locals.keyOf(T);
        const fingerprint = comptime locals.fingerprintOf(T);

        const raw = http_context_local_get(self, Slice(u8).fromNative(key), fingerprint, null) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    /// Destroys the value of `T`. Returns `false` when there was none.
    pub fn removeLocal(self: *HttpContext, comptime T: type) bool {
        const key = comptime locals.keyOf(T);
        return http_context_local_remove(self, Slice(u8).fromNative(key));
    }

    pub inline fn body(self: *const HttpContext) []const u8 {
        return http_context_get_body_ref(self).intoNative();
    }

    pub fn validate(self: *HttpContext, comptime T: type) !T {
        return self.readInput(T, self.body(), "Invalid request body");
    }

    /// Like `validate`, but for the query string. A slice field takes all values of a repeated
    /// parameter, unknown parameters are ignored.
    pub fn validateQuery(self: *HttpContext, comptime T: type) !T {
        const allocator = self.arena();

        const pairs = allocator.alloc(query_json.Pair, http_context_query_count(self)) catch |err| oom(err);
        for (pairs, 0..) |*pair, i| {
            const raw = http_context_query_at(self, i);
            pair.* = .{ .name = raw.name.get().?.slice(), .value = raw.value.get().?.slice() };
        }

        const text = query_json.toJson(T, allocator, pairs) catch |err| oom(err);
        return self.readInput(T, text, "Invalid query string");
    }

    fn readInput(self: *HttpContext, comptime T: type, text: []const u8, failure_message: []const u8) !T {
        var reader: Reader = .init(self.arena(), text, .{
            .ignore_unknown_fields = false,
            .strict_types = false,
        });
        return reader.parse(T) catch {
            if (self.canRespond()) {
                http_context_get_response(self).headers().setDefault("content-type", "application/json");
            }

            self.send(.{ .code = HttpCode.bad_request, .bytes = validationResponse(&reader, failure_message) });
            return error.ValidationError;
        };
    }

    pub inline fn header(self: *HttpContext, name: []const u8) ?[]const u8 {
        const req = http_context_get_request(self);
        return req.headers().get(name);
    }

    pub inline fn setHeader(self: *HttpContext, name: c_str, value: c_str) void {
        const res = http_context_get_response(self);
        res.headers().set(name, value);
    }

    pub inline fn session(self: *HttpContext) *Session {
        return http_context_get_session(self);
    }

    /// Address of the client in text form, valid until the handler returns. Behind a proxy
    /// from `server.trustedProxies` it comes from `X-Forwarded-For`, otherwise it is `peerAddress`.
    pub inline fn address(self: *HttpContext) []const u8 {
        return http_context_get_address(self).intoNative();
    }

    /// Address of the connection in text form, valid until the handler returns
    pub inline fn peerAddress(self: *HttpContext) []const u8 {
        return http_context_get_peer_address(self).intoNative();
    }

    /// Address of the client, the same as `address`. The port is 0.
    pub fn ip(self: *const HttpContext) std.Io.net.IpAddress {
        const raw = http_context_get_ip(self);

        return switch (raw.family) {
            4 => .{ .ip4 = .{ .bytes = raw.bytes[0..4].*, .port = 0 } },
            else => .{ .ip6 = .{ .bytes = raw.bytes, .port = 0 } },
        };
    }

    pub inline fn method(self: *const HttpContext) HttpMethod {
        return http_context_get_method(self);
    }

    /// Value of `{name}` from the route path as it is in the URL (not percent-decoded),
    /// valid until the handler returns
    pub inline fn param(self: *const HttpContext, name: []const u8) ?[]const u8 {
        const value = http_context_get_param(self, .from(name));
        return if (value.get()) |found| found.slice() else null;
    }

    /// `param` as an integer or an enum, `null` if the value does not fit `T`.
    /// Integers have only digits and `-`: `+5` and `1_000` are not accepted.
    pub fn paramAs(self: *const HttpContext, comptime T: type, name: []const u8) ?T {
        return path_param.parse(T, self.param(name) orelse return null);
    }

    /// Decoded value of the first query parameter `name`, valid until the handler returns.
    /// `?name=` and `?name` give an empty string.
    pub inline fn query(self: *HttpContext, name: []const u8) ?[]const u8 {
        const value = http_context_get_query(self, .from(name));
        return if (value.get()) |found| found.slice() else null;
    }

    /// Query string as it is in the URL (not percent-decoded), without `?`
    pub inline fn queryString(self: *const HttpContext) []const u8 {
        return http_context_get_query_string(self).slice();
    }

    pub fn beginStream(self: *HttpContext, code: HttpCode) error{ClientGone}!ResponseStream {
        http_context_get_response(self).setCode(code);

        if (!http_context_stream_begin(self)) {
            return error.ClientGone;
        }

        return .{ .ctx = self };
    }

    pub fn beginSse(self: *HttpContext) error{ClientGone}!SseStream {
        self.setHeader("content-type", "text/event-stream");
        self.setHeader("cache-control", "no-cache");
        // Otherwise nginx holds events in its buffer
        self.setHeader("x-accel-buffering", "no");

        return .{ .stream = try self.beginStream(HttpCode.ok) };
    }

    /// The first answer is final: later calls are ignored and logged.
    /// - response.code: `HttpCode`
    /// - response.json: `*Json` or `anytype`
    /// - response.bytes: `[]const u8`, copied
    /// - response.raw: `[]const u8`, must be allocated with `p.ra`, Photonyx takes ownership
    pub fn send(self: *HttpContext, response: anytype) void {
        const S = @TypeOf(response);

        if (!self.canRespond()) {
            if (self.responseState() != .client_gone) {
                self.logIgnored(response);
            }

            if (@hasField(S, "raw")) {
                common.ra.free(@as([]const u8, @field(response, "raw")));
            }

            return;
        }

        const res = http_context_get_response(self);

        if (@hasField(S, "json")) {
            const msg = dumpJson(@field(response, "json"));
            defer common.strDeinit(msg);

            res.setPayloadCopy(msg[0..std.mem.len(msg)]);
            res.headers().setDefault("content-type", "application/json");
        }

        if (@hasField(S, "bytes")) {
            res.setPayloadCopy(@field(response, "bytes"));
        }

        if (@hasField(S, "raw")) {
            res.setPayload(@field(response, "raw"));
        }

        if (@hasField(S, "code")) {
            res.setCode(@field(response, "code"));
        } else {
            res.setCode(HttpCode.ok);
        }
    }

    /// Logs `failure` (`p.Error`, which is freed here, or a Zig error) and answers 500 without the reason
    /// if there was no answer yet.
    /// `headline` is the action that failed. Return the result from the handler: `return ctx.fail(...)`.
    pub fn fail(self: *HttpContext, headline: []const u8, failure: anytype) error{Reported} {
        diag.requestErr(self, headline, failure);
        if (self.canRespond()) {
            self.sendInternalError();
        }

        return error.Reported;
    }

    /// Answers with the standard error body and logs nothing: `problem` is a struct with `type`, `message`,
    /// optional `errors` and any other fields for the client.
    /// Return the result from the handler or middleware: `return ctx.reject(...)`.
    pub fn reject(self: *HttpContext, code: HttpCode, problem: anytype) error{Reported} {
        comptime checkProblem(@TypeOf(problem), &.{ "type", "message" });
        if (@hasField(@TypeOf(problem), "errors")) {
            comptime checkProblems(@TypeOf(problem.errors));
        }

        self.send(.{ .code = code, .json = problem });
        return error.Reported;
    }

    /// Counts requests to this route from the address of the client, separately for each `key`
    /// (tuple of strings, integers and enums). Over the limit answers 429 and returns `error.Reported`.
    pub fn limit(self: *HttpContext, key: anytype, options: RateLimit) error{ Reported, OutOfMemory }!void {
        var buffer: [256]u8 = undefined;
        const size = rate_limit.keySize(key);
        const bytes = if (size <= buffer.len) buffer[0..size] else try self.arena().alloc(u8, size);
        rate_limit.writeKey(bytes, key);

        if (!http_context_limit(self, .fromNative(bytes), options.max, options.window_secs)) {
            return error.Reported;
        }
    }

    /// `false` when an answer is already sent, a stream is started or the client is gone.
    /// A gone client is noticed only when writing to a stream.
    pub inline fn canRespond(self: *const HttpContext) bool {
        return self.responseState() == .pending;
    }

    pub inline fn responseState(self: *const HttpContext) ResponseState {
        return http_context_get_response_state(self);
    }

    pub fn sendInternalError(self: *HttpContext) void {
        self.send(.{
            .code = HttpCode.internal_server_error,
            .json = .{ .type = "InternalError", .message = "Internal server error" },
        });
    }

    fn logIgnored(self: *HttpContext, response: anytype) void {
        const S = @TypeOf(response);
        const code: HttpCode = if (@hasField(S, "code")) @field(response, "code") else .ok;
        const failure = Error.init(common.ra, "the request is already answered", .{});

        if (@hasField(S, "json")) {
            const msg = dumpJson(@field(response, "json"));
            defer common.strDeinit(msg);

            return self.logIgnoredBody(failure, code, msg[0..std.mem.len(msg)]);
        }

        if (@hasField(S, "raw")) {
            return self.logIgnoredBody(failure, code, @field(response, "raw"));
        }

        self.logIgnoredBody(failure, code, if (@hasField(S, "bytes")) @field(response, "bytes") else "");
    }

    fn logIgnoredBody(self: *HttpContext, failure: Error, code: HttpCode, body_text: []const u8) void {
        const max_logged = 1024;
        const shown = body_text[0..@min(body_text.len, max_logged)];
        const rest = if (body_text.len > max_logged) "..." else "";

        const line = std.fmt.allocPrint(common.ra, "ignored response: {d} {s}{s}", .{ @backingInt(code), shown, rest }) catch |err| oom(err);
        defer common.ra.free(line);

        diag.requestErr(self, "Send response", failure.detail(line));
    }

    pub fn sendJson(self: *HttpContext, code: HttpCode, value: anytype) void {
        self.send(.{ .code = code, .json = value });
    }
};

pub const ResponseStream = struct {
    ctx: *HttpContext,

    pub fn write(self: ResponseStream, chunk: []const u8) error{ClientGone}!void {
        if (!http_context_stream_write(self.ctx, chunk.ptr, chunk.len)) {
            return error.ClientGone;
        }
    }
};

pub const SseStream = struct {
    stream: ResponseStream,

    /// `data` can contain line breaks
    pub fn writeEvent(self: SseStream, name: []const u8, data: []const u8) error{ ClientGone, OutOfMemory }!void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(common.ra);

        try sse.appendEvent(&out, common.ra, name, data);
        try self.stream.write(out.items);
    }

    /// Clients ignore comments. Send one periodically during silence to notice a gone client
    pub fn writeComment(self: SseStream, text: []const u8) error{ ClientGone, OutOfMemory }!void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(common.ra);

        try sse.appendComment(&out, common.ra, text);
        try self.stream.write(out.items);
    }
};

fn checkProblem(comptime T: type, comptime required: []const []const u8) void {
    if (@typeInfo(T) != .@"struct") {
        @compileError("Expected a struct with the error description, got '" ++ @typeName(T) ++ "'");
    }

    for (required) |name| {
        if (!@hasField(T, name)) {
            @compileError("The error description must have the field `" ++ name ++ "`");
        }
    }
}

fn checkProblems(comptime T: type) void {
    switch (@typeInfo(T)) {
        .pointer => |ptr| if (ptr.size == .one) return checkProblems(ptr.child) else return checkProblem(ptr.child, item_fields),
        .array => |array| return checkProblem(array.child, item_fields),
        .@"struct" => |info| if (info.is_tuple) {
            for (info.field_types) |Item| checkProblem(Item, item_fields);
            return;
        },
        else => {},
    }

    @compileError("`errors` must be a list, got '" ++ @typeName(T) ++ "'");
}

const item_fields: []const []const u8 = &.{ "type", "path", "message" };

fn validationResponse(reader: *const Reader, message: []const u8) []const u8 {
    var out: std.Io.Writer.Allocating = .init(reader.arena);
    writeValidationResponse(&out.writer, message, reader.problems.items) catch |err| oom(err);
    return out.written();
}

fn writeValidationResponse(writer: *std.Io.Writer, message: []const u8, problems: []const Reader.Problem) !void {
    try writer.print(
        \\{{"type":"ValidationError","message":"{s}","errors":[
    , .{message});
    for (problems, 0..) |problem, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll(problem.json);
    }
    try writer.writeAll("]}");
}

fn createArena() *std.heap.ArenaAllocator {
    const arena = common.ra.create(std.heap.ArenaAllocator) catch |err| oom(err);
    arena.* = .init(common.ra);
    return arena;
}

fn destroyArena(raw: *anyopaque) callconv(.c) void {
    const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(raw));
    const allocator = arena.child_allocator;
    arena.deinit();
    allocator.destroy(arena);
}

extern "C" fn http_headers_get(headers: *const HttpHeaders, name: Str) callconv(.c) OptStr;
extern "C" fn http_headers_set(headers: *HttpHeaders, name: c_str, value: c_str) callconv(.c) void;
extern "C" fn http_headers_set_default(headers: *HttpHeaders, name: c_str, value: c_str) callconv(.c) void;
extern "C" fn http_headers_set_normal(headers: *HttpHeaders, name: c_str, value: c_str) callconv(.c) void;

pub const HttpHeaders = opaque {
    pub inline fn get(self: *const HttpHeaders, name: []const u8) ?[]const u8 {
        const value = http_headers_get(self, .from(name));
        return if (value.get()) |found| found.slice() else null;
    }

    pub inline fn set(self: *HttpHeaders, name: c_str, value: c_str) void {
        http_headers_set(self, name, value);
    }

    pub inline fn setDefault(self: *HttpHeaders, name: c_str, value: c_str) void {
        http_headers_set_default(self, name, value);
    }

    pub inline fn setNormal(self: *HttpHeaders, name: c_str, value: c_str) void {
        http_headers_set_normal(self, name, value);
    }
};

extern "C" fn response_new() callconv(.c) *Response;
extern "C" fn response_set_code(res: *Response, code: HttpCode) callconv(.c) void;
extern "C" fn response_headers(res: *Response) callconv(.c) *HttpHeaders;
extern "C" fn response_set_drop(res: *Response) callconv(.c) void;
extern "C" fn response_set_payload(res: *Response, r_ptr: [*]const u8, size: usize) callconv(.c) void;
extern "C" fn response_set_payload_copy(res: *Response, ptr: [*]const u8, size: usize) callconv(.c) void;
extern "C" fn response_drop(res: *Response) callconv(.c) void;

pub const Response = opaque {
    pub inline fn init() *Response {
        return response_new();
    }

    pub inline fn setCode(self: *Response, code: HttpCode) void {
        return response_set_code(self, code);
    }

    pub inline fn headers(self: *Response) *HttpHeaders {
        return response_headers(self);
    }

    pub inline fn dropReply(self: *Response) void {
        response_set_drop(self);
    }

    /// Set raw response body. Passed slice must be allocated with `p.ra`,
    /// and it will be `deinit`ed by Photonyx.
    pub inline fn setPayload(self: *Response, r_payload: []const u8) void {
        response_set_payload(self, r_payload.ptr, r_payload.len);
    }

    /// Set response body to a copy of `payload`
    pub inline fn setPayloadCopy(self: *Response, payload: []const u8) void {
        response_set_payload_copy(self, payload.ptr, payload.len);
    }

    pub inline fn deinit(self: *Response) void {
        response_drop(self);
    }
};

extern "C" fn request_headers(res: *const Request) callconv(.c) *const HttpHeaders;

pub const Request = opaque {
    pub inline fn headers(self: *const Request) *const HttpHeaders {
        return request_headers(self);
    }
};
