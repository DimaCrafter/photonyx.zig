const std = @import("std");
const Type = std.builtin.Type;

const common = @import("./common.zig");
const c_str = common.c_str;
const Shared = common.Shared;
const DateTime = @import("./datetime.zig").DateTime;

extern "C" fn datetime_to_iso(value: *const DateTime) callconv(.c) c_str;

extern "C" fn json_get(obj: *const Json, key: c_str) callconv(.c) ?*const Json;
extern "C" fn json_at(value: *const Json, index: usize) callconv(.c) ?*const Json;
extern "C" fn json_len(value: *const Json) callconv(.c) usize;
extern "C" fn json_clone(value: *const Json) callconv(.c) *Json;
extern "C" fn json_as_str(obj: *const Json) callconv(.c) ?c_str;
extern "C" fn json_as_str_ref(obj: *const Json, len: *usize) callconv(.c) ?[*]const u8;
extern "C" fn json_kind(obj: *const Json) callconv(.c) Json.Kind;
extern "C" fn json_is_null(obj: *const Json) callconv(.c) bool;
extern "C" fn json_as_bool(obj: *const Json, out: *bool) callconv(.c) bool;
extern "C" fn json_as_f64(obj: *const Json, out: *f64) callconv(.c) bool;
extern "C" fn json_as_i64(obj: *const Json, out: *i64) callconv(.c) bool;
extern "C" fn json_as_u64(obj: *const Json, out: *u64) callconv(.c) bool;

extern "C" fn json_new_object() callconv(.c) *Json;
extern "C" fn json_set(obj: *Json, key: c_str, value: *Json) callconv(.c) bool;
extern "C" fn json_dump(value: *const Json) callconv(.c) c_str;
extern "C" fn json_dump_pretty(value: *const Json, ident: u16) callconv(.c) c_str;

extern "C" fn json_new_array() callconv(.c) *Json;
extern "C" fn json_push(list: *Json, value: *Json) callconv(.c) bool;

extern "C" fn json_new_null() callconv(.c) *Json;
extern "C" fn json_new_number(value: f64) callconv(.c) *Json;
extern "C" fn json_new_integer(positive: bool, magnitude: u64) callconv(.c) *Json;
extern "C" fn json_new_bool(value: bool) callconv(.c) *Json;
extern "C" fn json_new_str(value: c_str) callconv(.c) *Json;
extern "C" fn json_drop(value: *Json) callconv(.c) void;

/// Leaves only the listed fields in zero-copy shell when `value` is converted to JSON.
/// `value can be a struct, pointer, slice, array or optional of it.
/// Ex.: `pick(user, .{ .id, .name })`
pub fn pick(value: anytype, comptime fields: anytype) Pick(@TypeOf(value), fields) {
    return .{ .value = value };
}

fn Pick(comptime T: type, comptime fields: anytype) type {
    const Target = PickTarget(T);
    for (fields) |field| {
        if (!@hasField(Target, @tagName(field))) {
            @compileError("No field '" ++ @tagName(field) ++ "' in '" ++ @typeName(Target) ++ "'");
        }
    }

    return struct {
        pub const photonyx_pick = {};
        value: T,

        fn intoJson(self: @This()) *Json {
            return convert(self.value);
        }

        fn convert(value: anytype) *Json {
            switch (@typeInfo(@TypeOf(value))) {
                .optional => {
                    return if (value) |inner| convert(inner) else Json.initNull();
                },
                .pointer => |ptr| {
                    if (ptr.size == .one) return convert(value.*);
                },
                .@"struct" => {
                    const obj = Json.initObject();
                    inline for (fields) |field| {
                        _ = obj.set(@tagName(field), Json.from(@field(value, @tagName(field))));
                    }

                    return obj;
                },
                else => {},
            }

            const list = Json.initArray();
            for (value) |item| {
                _ = list.push(convert(item));
            }

            return list;
        }
    };
}

fn PickTarget(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .@"struct" => T,
        .optional => |optional| PickTarget(optional.child),
        .array => |array| PickTarget(array.child),
        .pointer => |ptr| switch (ptr.size) {
            .one, .slice => PickTarget(ptr.child),
            else => @compileError("Unable to pick fields of '" ++ @typeName(T) ++ "'"),
        },
        else => @compileError("Unable to pick fields of '" ++ @typeName(T) ++ "'"),
    };
}

pub const Json = opaque {
    pub const Kind = enum(u8) { null, bool, number, string, array, object };

    pub inline fn kind(self: *const Json) Kind {
        return json_kind(self);
    }

    pub inline fn initObject() *Json {
        return json_new_object();
    }

    pub inline fn get(self: *const Json, key: c_str) ?*const Json {
        return json_get(self, key);
    }

    /// `null` if the value is not an array or the index is out of bounds
    pub inline fn at(self: *const Json, index: usize) ?*const Json {
        return json_at(self, index);
    }

    /// Number of array items or object keys, 0 for other values
    pub inline fn len(self: *const Json) usize {
        return json_len(self);
    }

    pub inline fn asStr(self: *const Json) ?c_str {
        return json_as_str(self);
    }

    pub inline fn asEnum(self: *const Json, comptime E: type) AsError!E {
        comptime std.debug.assert(@typeInfo(E) == .@"enum");
        return self.as(E);
    }

    pub const AsError = error{ InvalidType, InvalidNumber, InvalidEnumString };

    /// `[]const u8` points into this value and is valid until it is changed or freed.
    /// `error.InvalidNumber`: the number is fractional or out of range for the integer `T`.
    pub fn as(self: *const Json, comptime T: type) AsError!T {
        if (T == []const u8) {
            var str_len: usize = undefined;
            const ptr = json_as_str_ref(self, &str_len) orelse return error.InvalidType;
            return ptr[0..str_len];
        }

        switch (@typeInfo(T)) {
            .bool => {
                var value: bool = undefined;
                return if (json_as_bool(self, &value)) value else error.InvalidType;
            },
            .float => {
                var value: f64 = undefined;
                return if (json_as_f64(self, &value)) @floatCast(value) else error.InvalidType;
            },
            .int => |int| {
                _ = try self.as(f64);

                if (int.signedness == .signed) {
                    var value: i64 = undefined;
                    if (!json_as_i64(self, &value)) return error.InvalidNumber;
                    return std.math.cast(T, value) orelse error.InvalidNumber;
                } else {
                    var value: u64 = undefined;
                    if (!json_as_u64(self, &value)) return error.InvalidNumber;
                    return std.math.cast(T, value) orelse error.InvalidNumber;
                }
            },
            .@"enum" => |enum_meta| {
                const name = try self.as([]const u8);
                inline for (enum_meta.field_names) |field_name| {
                    if (std.mem.eql(u8, field_name, name)) {
                        return @field(T, field_name);
                    }
                }

                return error.InvalidEnumString;
            },
            .optional => |optional| {
                if (json_is_null(self)) return null;
                return try self.as(optional.child);
            },
            else => @compileError("Unable to read a JSON value as '" ++ @typeName(T) ++ "'"),
        }
    }

    /// Set value for object key. Passed `value` will be managed by the object.
    pub inline fn set(self: *Json, key: c_str, value: *Json) bool {
        return json_set(self, key, value);
    }

    pub inline fn dump(self: *const Json) c_str {
        return json_dump(self);
    }

    pub inline fn dumpPretty(self: *const Json, ident: u16) c_str {
        return json_dump_pretty(self, ident);
    }

    pub fn initArray() *Json {
        return json_new_array();
    }

    /// Push value into array. Passed `value` will be managed by the array.
    pub inline fn push(self: *Json, value: *Json) bool {
        return json_push(self, value);
    }

    pub fn initNull() *Json {
        return json_new_null();
    }

    pub fn initNumber(value: f64) *Json {
        return json_new_number(value);
    }

    pub fn initBool(value: bool) *Json {
        return json_new_bool(value);
    }

    pub fn initStr(value: c_str) *Json {
        return json_new_str(value);
    }

    pub fn deinit(self: *Json) void {
        return json_drop(self);
    }

    /// Creates new `Json` instance for given structure
    pub fn from(value: anytype) *Json {
        const T = @TypeOf(value);
        const info = @typeInfo(T);
        switch (info) {
            .bool => {
                return initBool(value);
            },
            .int, .comptime_int => {
                if (std.math.cast(u64, @abs(value))) |magnitude| {
                    return json_new_integer(value >= 0, magnitude);
                }

                return initNumber(@as(f64, @floatFromInt(value)));
            },
            .float, .comptime_float => {
                return initNumber(@as(f64, @floatCast(value)));
            },
            .@"struct" => |struct_meta| {
                if (@hasDecl(T, "photonyx_pick")) {
                    return value.intoJson();
                } else if (struct_meta.is_tuple) {
                    var list = initArray();
                    inline for (struct_meta.field_names) |field_name| {
                        _ = list.push(from(@field(value, field_name)));
                    }

                    return list;
                } else {
                    var obj = initObject();
                    inline for (struct_meta.field_names) |field_name| {
                        _ = obj.set(field_name, from(@field(value, field_name)));
                    }

                    return obj;
                }
            },
            .array => |arrayInfo| {
                if (arrayInfo.child == u8) {
                    return from(@as([]const u8, &value));
                }

                return fromItems(&value);
            },
            .pointer => |ptrInfo| {
                switch (ptrInfo.size) {
                    .one => {
                        if (T == *Json) {
                            return value;
                        } else if (ptrInfo.child == Json) {
                            return json_clone(value);
                        } else if (ptrInfo.child == DateTime) {
                            const raw = datetime_to_iso(value);
                            defer common.strDeinit(raw);

                            return initStr(raw);
                        } else if (@typeInfo(ptrInfo.child) == .@"opaque") {
                            @compileError("Unable to interpret '" ++ @typeName(T) ++ "' as a JSON value");
                        } else {
                            return from(value.*);
                        }
                    },
                    .slice => {
                        if (ptrInfo.child != u8) {
                            return fromItems(value);
                        }

                        if (ptrInfo.sentinel()) |sentinel| {
                            if (sentinel == 0) {
                                return initStr(value);
                            }
                        }

                        const tmp = common.ra.dupeSentinel(u8, value, 0) catch {
                            // todo! remove this when c_str will be replaced with slice
                            return initNull();
                        };
                        defer common.ra.free(tmp);

                        return initStr(tmp);
                    },
                    .many => {
                        if (ptrInfo.child == u8 and ptrInfo.sentinel() == 0) {
                            return initStr(value);
                        }
                    },
                    else => {},
                }

                @compileError("Unable to interpret pointer '" ++ @typeName(T) ++ "' as a JSON value");
            },
            .@"enum" => {
                return from(@tagName(value));
            },
            .enum_literal => {
                return from(@tagName(value));
            },
            .optional => {
                if (value) |inner| {
                    return from(inner);
                } else {
                    return initNull();
                }
            },
            else => {
                if (value == null) {
                    return initNull();
                } else {
                    @compileError("Unable to interpret '" ++ @typeName(T) ++ "' as a JSON value");
                }
            },
        }
    }

    fn fromItems(items: anytype) *Json {
        const list = initArray();
        for (items) |item| {
            _ = list.push(from(item));
        }

        return list;
    }

    /// Creates new owned `Json` instance for `anytype` or reference for `*Json`
    pub fn fromOrRef(json_like: anytype) Shared(*Json) {
        if (@TypeOf(json_like) == *Json) {
            return Shared(*Json).fromBorrowed(json_like);
        } else if (@TypeOf(json_like) == *const Json) {
            return Shared(*Json).fromBorrowed(@constCast(json_like));
        } else {
            const json = Json.from(json_like);
            return Shared(*Json).fromOwned(json);
        }
    }
};
