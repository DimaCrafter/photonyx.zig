const std = @import("std");
const Allocator = std.mem.Allocator;

const DateTime = @import("../datetime.zig").DateTime;
const String = @import("../string.zig").String;
const Time = @import("../time.zig").Time;

/// Copies the fields of `Row` from a record of the model
pub fn copy(comptime Row: type, arena: Allocator, record: anytype) Allocator.Error!Row {
    var result: Row = undefined;
    inline for (@typeInfo(Row).@"struct".field_names) |name| {
        @field(result, name) = try copyValue(@FieldType(Row, name), name, arena, @field(record, name));
    }

    return result;
}

fn copyValue(comptime F: type, comptime name: []const u8, arena: Allocator, value: anytype) Allocator.Error!F {
    const V = @TypeOf(value);
    if (@typeInfo(V) == .optional) {
        if (@typeInfo(F) != .optional) @compileError("Field `" ++ name ++ "` can be NULL, use ?" ++ @typeName(F));
        return if (value) |inner| try copyValue(F, name, arena, inner) else null;
    }

    if (@typeInfo(F) == .optional) return try copyValue(@typeInfo(F).optional.child, name, arena, value);
    if (V == String and F == []const u8) return arena.dupe(u8, value.slice());
    if (V == *DateTime and F == Time) return value.time();
    if (V == F and V != String and V != *DateTime) return value;

    const expected = switch (V) {
        String => "[]const u8",
        *DateTime => "p.Time",
        else => @typeName(V),
    };
    @compileError("Field `" ++ name ++ "` must be " ++ expected ++ ", not " ++ @typeName(F));
}
