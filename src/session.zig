const c_str = @import("./common.zig").c_str;
const Json = @import("./json.zig").Json;

extern "C" fn session_get_data(session: *Session) callconv(.c) *Json;
extern "C" fn session_get_value(session: *const Session, key: c_str) callconv(.c) ?*const Json;
extern "C" fn session_destroy(session: *Session) callconv(.c) void;
extern "C" fn session_is_none(session: *const Session) callconv(.c) bool;

pub const Session = opaque {
    pub inline fn get(self: *const Session, key: c_str) ?*const Json {
        return session_get_value(self, key);
    }

    pub inline fn set(self: *Session, key: c_str, value: anytype) void {
        // The session takes ownership, so `*const Json` must be copied
        const json = Json.from(value);
        _ = session_get_data(self).set(key, json);
    }

    pub inline fn destroy(self: *Session) void {
        session_destroy(self);
    }

    pub inline fn isNone(self: *const Session) bool {
        return session_is_none(self);
    }
};
