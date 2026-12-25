const std = @import("std");
const Type = std.builtin.Type;
// Possible innerParse errors: BufferUnderrun, DuplicateField, InvalidCharacter, InvalidEnumTag, InvalidNumber, LengthMismatch, MissingField, OutOfMemory, Overflow, SyntaxError, UnexpectedEndOfInput, UnexpectedToken, UnknownField, ValueTooLong

const common = @import("../common.zig");
const Slice = common.Slice;

const errors = @import("error.zig");
pub const ValidationError = errors.ValidationError;
const reader = @import("../reader.zig");

pub fn Range(comptime T: type, min: T, max: T) type {
    if (min > max) {
        @compileLog(min, max);
        @compileError("range min > max");
    }

    return struct {
        pub const Raw = T;
        pub const problem = reader.rangeProblem(T, min, max);

        value: T,
        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse(T, allocator, source, options);
            if (value < min or value > max) {
                return error.Overflow;
            }

            return .{ .value = value };
        }
    };
}

extern "C" fn validation_check_email(input: Slice(u8)) callconv(.c) bool;

pub const Email = struct {
    const T = []const u8;
    pub const Raw = T;
    pub const problem = .{ .type = "InvalidEmail", .message = "expected an email address" };

    value: T,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
        const value = try std.json.innerParse(T, allocator, source, options);
        if (!validation_check_email(Slice(u8).fromNative(value))) {
            return error.SyntaxError;
        }

        return .{ .value = value };
    }
};

/// Validates `[:0]const u8`:
/// - `min` - Minimal string length (optional = `0`)
/// - `max` - Maximal string length (optional = `0`)
pub fn String(min: usize, max: usize) type {
    const T = [:0]const u8;

    if (min != 0 and max != 0 and min > max) {
        @compileLog(min, max);
        @compileError("string length min > max");
    }

    return struct {
        pub const Raw = T;
        pub const problem = lengthProblem(min, max);

        value: T,
        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse(T, allocator, source, options);
            if (min != 0 and value.len < min or max != 0 and value.len > max) {
                return error.LengthMismatch;
            }

            return .{ .value = value };
        }
    };
}

/// A missing limit is left out of the response
fn lengthProblem(comptime min: usize, comptime max: usize) LengthProblem(min, max) {
    const expected = "expected a string of ";
    if (max == 0) return .{
        .message = std.fmt.comptimePrint(expected ++ "at least {d} bytes", .{min}),
        .minLength = min,
    };
    if (min == 0) return .{
        .message = std.fmt.comptimePrint(expected ++ "at most {d} bytes", .{max}),
        .maxLength = max,
    };

    return .{
        .message = if (min == max)
            std.fmt.comptimePrint(expected ++ "exactly {d} bytes", .{min})
        else
            std.fmt.comptimePrint(expected ++ "{d} to {d} bytes", .{ min, max }),
        .minLength = min,
        .maxLength = max,
    };
}

fn LengthProblem(comptime min: usize, comptime max: usize) type {
    if (max == 0) return struct { type: []const u8 = "InvalidLength", message: []const u8, minLength: usize };
    if (min == 0) return struct { type: []const u8 = "InvalidLength", message: []const u8, maxLength: usize };
    return struct { type: []const u8 = "InvalidLength", message: []const u8, minLength: usize, maxLength: usize };
}
