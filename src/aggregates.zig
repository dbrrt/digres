//! The running state of aggregate functions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Aggregate = @import("bound.zig").Aggregate;
const SqlError = @import("diag.zig").Error;
const numeric = @import("types/numeric.zig");
const rows = @import("rows.zig");
const value = @import("value.zig");
const Value = value.Value;

/// One aggregate of one group.
pub const Accumulator = struct {
    count: i64 = 0,
    /// Enough for more values of 64 bits than there can be.
    int: i128 = 0,
    float: f64 = 0,
    numeric: numeric.Numeric = .zero,
    digits: std.ArrayList(u16) = .empty,
    best: Value = .null,
    best_bytes: std.ArrayList(u8) = .empty,
    seen: rows.Set,

    /// `aggregate` outlives the result.
    pub fn init(aggregate: *const Aggregate) Accumulator {
        return .{ .seen = .init(if (aggregate.is_distinct) (&aggregate.argument_type.?)[0..1] else &.{}) };
    }

    /// Takes one more argument. What must last goes to `arena`.
    pub fn add(a: *Accumulator, rt: *value.Runtime, arena: Allocator, aggregate: *const Aggregate, argument: Value) SqlError!void {
        if (aggregate.argument != null and argument == .null) return;
        if (aggregate.is_distinct) {
            const is_new = a.seen.add(arena, &.{argument}) catch return rt.diag.outOfMemory();
            if (!is_new) return;
        }
        a.count += 1;
        switch (aggregate.kind) {
            .count => {},
            .min, .max => |kind| {
                const keeps: std.math.Order = if (kind == .min) .lt else .gt;
                // PostgreSQL takes the later one of equal values, such as 1.0 and 1.00.
                if (a.best != .null and aggregate.argument_type.?.compare.?(a.best, argument) == keeps) return;
                if (argument == .bytes) {
                    a.best_bytes.clearRetainingCapacity();
                    a.best_bytes.appendSlice(arena, argument.bytes) catch return rt.diag.outOfMemory();
                    a.best = .{ .bytes = a.best_bytes.items };
                } else a.best = argument;
            },
            .sum_int, .sum_bigint, .avg_int => a.int += argument.int,
            .sum_float4 => a.float = try sumFloat(f32, rt, a.float, argument.float),
            .sum_float8, .avg_float => a.float = try sumFloat(f64, rt, a.float, argument.float),
            .sum_numeric, .avg_numeric => {
                const sum = try numeric.add(rt, a.numeric, numeric.decode(argument.bytes));
                a.numeric = sum;
                // The digits of `sum` may be those of either operand.
                if (sum.digits.ptr == @as([*]align(1) const u16, a.digits.items.ptr)) return;
                a.digits.clearRetainingCapacity();
                const copy = a.digits.addManyAsSlice(arena, sum.digits.len) catch return rt.diag.outOfMemory();
                @memcpy(copy, sum.digits);
                a.numeric.digits = copy;
            },
        }
    }

    /// Allocates with `rt`, or points into the state.
    pub fn result(a: *const Accumulator, rt: *value.Runtime, kind: Aggregate.Kind) SqlError!Value {
        if (kind == .count) return .{ .int = a.count };
        if (a.count == 0) return .null;
        return switch (kind) {
            .count => unreachable,
            .min, .max => a.best,
            .sum_int => .{ .int = std.math.cast(i64, a.int) orelse return value.outOfRange(rt.diag, i64) },
            .sum_float4, .sum_float8 => .{ .float = a.float },
            .avg_float => .{ .float = a.float / @as(f64, @floatFromInt(a.count)) },
            .sum_bigint => encoded(rt, try numeric.fromInt(rt, a.int)),
            .sum_numeric => encoded(rt, a.numeric),
            .avg_int => average(rt, try numeric.fromInt(rt, a.int), a.count),
            .avg_numeric => average(rt, a.numeric, a.count),
        };
    }
};

fn sumFloat(comptime T: type, rt: *value.Runtime, sum: f64, argument: f64) SqlError!f64 {
    const result = @as(T, @floatCast(sum)) + @as(T, @floatCast(argument));
    if (std.math.isInf(result) and !std.math.isInf(sum) and !std.math.isInf(argument)) return value.outOfRange(rt.diag, T);
    return result;
}

fn average(rt: *value.Runtime, sum: numeric.Numeric, count: i64) SqlError!Value {
    return encoded(rt, try numeric.divide(rt, sum, try numeric.fromInt(rt, count)));
}

fn encoded(rt: *value.Runtime, number: numeric.Numeric) SqlError!Value {
    return .{ .bytes = try numeric.encode(rt, number) };
}
