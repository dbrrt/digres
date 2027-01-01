//! Values while a query runs, and what a type or function must provide to work with them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const Writer = std.Io.Writer;
const Catalog = @import("catalog.zig").Catalog;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;
const Interrupt = @import("interrupt.zig").Interrupt;

/// The type of an expression decides which member its values use. Anything that is not a number
/// or boolean is `bytes`, in a form that only the type knows.
pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i64,
    float: f64,
    bytes: []const u8,

    pub fn of(value: anytype) Value {
        return switch (@typeInfo(@TypeOf(value))) {
            .bool => .{ .boolean = value },
            .int, .comptime_int => .{ .int = value },
            .float, .comptime_float => .{ .float = value },
            .optional => if (value) |v| of(v) else .null,
            .@"union" => value,
            else => .{ .bytes = value },
        };
    }

    fn as(value: Value, comptime T: type) T {
        return switch (@typeInfo(T)) {
            .bool => value.boolean,
            // The type of the expression promises that it fits.
            .int => @intCast(value.int),
            .float => @floatCast(value.float),
            .optional => |o| if (value == .null) null else value.as(o.child),
            .@"union" => value,
            else => value.bytes,
        };
    }
};

/// What functions may need besides their arguments.
pub const Runtime = struct {
    diag: *Diagnostics,
    /// For results. They live until the next row.
    arena: Allocator,
    interrupt: *Interrupt,
    catalog: *const Catalog,
    user: []const u8 = "",
    database: []const u8 = "",
    /// The first schema of the search path that exists.
    schema: ?[]const u8 = null,
    process_id: u32 = 0,
    extra_float_digits: i32 = 1,
    escapes_bytea: bool = false,

    pub fn dupe(rt: *Runtime, bytes: []const u8) SqlError![]u8 {
        return rt.arena.dupe(u8, bytes) catch rt.diag.outOfMemory();
    }

    pub fn alloc(rt: *Runtime, comptime T: type, len: usize) SqlError![]T {
        return rt.arena.alloc(T, len) catch rt.diag.outOfMemory();
    }
};

pub const Call = *const fn (*Runtime, []const Value) SqlError!Value;

/// Code for all built-in functions with this `source`.
pub const Implementation = struct { []const u8, Call };

/// How values of a type are stored in rows.
pub const Storage = union(enum) {
    boolean,
    /// Bytes of an integer. Those of 8 bytes and `oid` need no sign.
    int: struct { len: u4, is_signed: bool = true },
    float4,
    float8,
    bytes,

    pub fn len(storage: Storage) ?u16 {
        return switch (storage) {
            .boolean => 1,
            .int => |int| int.len,
            .float4 => 4,
            .float8 => 8,
            .bytes => null,
        };
    }

    /// The stored bytes, or null. Uses `buffer` for short values.
    pub fn encode(storage: Storage, value: Value, buffer: *[8]u8) ?[]const u8 {
        switch (value) {
            .null => return null,
            .boolean => |b| {
                buffer[0] = @intFromBool(b);
                return buffer[0..1];
            },
            .int => |int| {
                std.mem.writeInt(i64, buffer, int, .little);
                return buffer[0..storage.int.len];
            },
            .float => |float| {
                if (storage == .float4) {
                    std.mem.writeInt(u32, buffer[0..4], @bitCast(@as(f32, @floatCast(float))), .little);
                    return buffer[0..4];
                }
                std.mem.writeInt(u64, buffer, @bitCast(float), .little);
                return buffer;
            },
            .bytes => |bytes| return bytes,
        }
    }

    /// `stored` has the length for this storage.
    pub fn decode(storage: Storage, stored: ?[]const u8) Value {
        const bytes = stored orelse return .null;
        return switch (storage) {
            .boolean => .{ .boolean = bytes[0] != 0 },
            .int => |int| .{ .int = switch (int.len) {
                1 => bytes[0],
                2 => std.mem.readInt(i16, bytes[0..2], .little),
                4 => if (int.is_signed) std.mem.readInt(i32, bytes[0..4], .little) else std.mem.readInt(u32, bytes[0..4], .little),
                8 => std.mem.readInt(i64, bytes[0..8], .little),
                else => unreachable,
            } },
            .float4 => .{ .float = @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little))) },
            .float8 => .{ .float = @bitCast(std.mem.readInt(u64, bytes[0..8], .little)) },
            .bytes => .{ .bytes = bytes },
        };
    }
};

/// A type that works. Values given to these functions are never null.
pub const Type = struct {
    oid: u32,
    storage: Storage,
    /// Reads the text form.
    input: *const fn (*Runtime, []const u8) SqlError!Value,
    output: *const fn (*Runtime, *Writer, Value) Writer.Error!void,
    /// Reads and writes the binary form of the protocol.
    receive: *const fn (*Runtime, []const u8) SqlError!Value,
    send: *const fn (*Runtime, *Writer, Value) Writer.Error!void,
    /// Missing for types without an order.
    compare: ?*const fn (Value, Value) Order = null,
    /// Equal values have equal hashes.
    hash: ?*const fn (Value) u64 = null,
};

/// What each file in `types/` declares as `types` and `functions`.
pub const Module = struct { types: []const Type = &.{}, functions: []const Implementation = &.{} };

/// Makes an implementation of an ordinary function. Its parameters are numbers, booleans, strings,
/// optionals of those or `Value`; a `*Runtime` is passed along. It may fail with `SqlError`,
/// `Overflow`, `Underflow` or `DivisionByZero`.
pub fn implement(source: []const u8, comptime f: anytype) Implementation {
    const F = @TypeOf(f);
    const params = @typeInfo(F).@"fn".params;
    return .{ source, struct {
        fn call(rt: *Runtime, arguments: []const Value) SqlError!Value {
            var converted: std.meta.ArgsTuple(F) = undefined;
            comptime var next: usize = 0;
            inline for (params, 0..) |param, i| {
                if (param.type.? == *Runtime) {
                    converted[i] = rt;
                } else {
                    converted[i] = arguments[next].as(param.type.?);
                    next += 1;
                }
            }
            const result = @call(.auto, f, converted);
            if (@typeInfo(@TypeOf(result)) != .error_union) return .of(result);
            const Result = @typeInfo(@TypeOf(result)).error_union.payload;
            return .of(result catch |err| return arithmeticFailure(rt.diag, Result, err));
        }
    }.call };
}

fn arithmeticFailure(diag: *Diagnostics, comptime Result: type, err: anyerror) SqlError {
    return switch (err) {
        error.SqlError => error.SqlError,
        error.DivisionByZero => diag.fail(.division_by_zero, "division by zero", .{}),
        error.Underflow => diag.fail(.numeric_value_out_of_range, "value out of range: underflow", .{}),
        error.Overflow => outOfRange(diag, Result),
        else => unreachable,
    };
}

pub fn outOfRange(diag: *Diagnostics, comptime T: type) SqlError {
    return diag.fail(.numeric_value_out_of_range, "{s}", .{switch (T) {
        i16 => "smallint out of range",
        i32 => "integer out of range",
        i64 => "bigint out of range",
        u32 => "OID out of range",
        else => "value out of range: overflow",
    }});
}

/// What comparison functions return.
pub fn sign(order: Order) i32 {
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// For input functions.
pub fn invalidText(rt: *Runtime, type_name: []const u8, text: []const u8) SqlError {
    return rt.diag.fail(.invalid_text_representation, "invalid input syntax for type {s}: \"{s}\"", .{ type_name, text });
}

pub fn invalidBinary(rt: *Runtime) SqlError {
    return rt.diag.fail(.invalid_binary_representation, "incorrect binary data format", .{});
}

/// Spaces that may surround numbers and the like.
pub fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
}
