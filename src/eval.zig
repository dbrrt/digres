//! Computes bound expressions for one row.

const std = @import("std");
const Expr = @import("bound.zig").Expr;
const SqlError = @import("diag.zig").Error;
const value = @import("value.zig");
const Value = value.Value;

pub const Evaluator = struct {
    /// Results are allocated in its arena, or point into the row or the expression.
    rt: *value.Runtime,
    row: []const Value = &.{},
    /// Of the innermost `let` around the expression.
    let_value: Value = .null,

    pub fn eval(e: *Evaluator, expr: *const Expr) SqlError!Value {
        switch (expr.node) {
            .constant => |constant| return constant,
            .column => |column| return e.row[column.index],
            // The binder turns these into columns of the row that GROUP BY gives.
            .aggregate => unreachable,
            .call => |call| {
                var few: [4]Value = undefined;
                const arguments = if (call.arguments.len <= few.len) few[0..call.arguments.len] else try e.rt.alloc(Value, call.arguments.len);
                for (call.arguments, arguments) |*argument, *result| {
                    result.* = try e.eval(argument);
                    if (call.is_strict and result.* == .null) return .null;
                }
                return call.function(e.rt, arguments);
            },
            .through_text => |conversion| {
                const operand = try e.eval(conversion.operand);
                if (operand == .null) return .null;
                var text: std.Io.Writer.Allocating = .init(e.rt.arena);
                conversion.from.output(e.rt, &text.writer, operand) catch return e.rt.diag.outOfMemory();
                return conversion.to.input(e.rt, text.written());
            },
            .reinterpret => |conversion| {
                const operand = try e.eval(conversion.operand);
                if (operand == .null) return .null;
                const bits: u32 = @truncate(@as(u64, @bitCast(operand.int)));
                return .{ .int = if (conversion.is_signed) @as(i32, @bitCast(bits)) else bits };
            },
            .all => |operands| return e.combine(operands, false),
            .any => |operands| return e.combine(operands, true),
            .not => |operand| {
                const result = try e.eval(operand);
                return if (result == .null) .null else .{ .boolean = !result.boolean };
            },
            .is => |is| {
                const operand = try e.eval(is.operand);
                const matches = switch (is.what) {
                    .null, .unknown => operand == .null,
                    .true => operand != .null and operand.boolean,
                    .false => operand != .null and !operand.boolean,
                };
                return .{ .boolean = matches != is.negated };
            },
            .is_distinct => |distinct| {
                const pair = [2]Value{ try e.eval(distinct.left), try e.eval(distinct.right) };
                const is_distinct = if (pair[0] == .null or pair[1] == .null)
                    (pair[0] == .null) != (pair[1] == .null)
                else
                    !(try distinct.equals(e.rt, &pair)).boolean;
                return .{ .boolean = is_distinct != distinct.negated };
            },
            .case => |case| {
                for (case.whens) |*when| if (try e.holds(&when.condition)) return e.eval(&when.result);
                return e.eval(case.otherwise);
            },
            .coalesce => |operands| {
                for (operands) |*operand| {
                    const result = try e.eval(operand);
                    if (result != .null) return result;
                }
                return .null;
            },
            .extreme => |extreme| {
                var best: Value = .null;
                for (extreme.operands) |*operand| {
                    const other = try e.eval(operand);
                    if (other == .null) continue;
                    if (best == .null or extreme.compare(other, best) == @as(std.math.Order, if (extreme.is_greatest) .gt else .lt)) best = other;
                }
                return best;
            },
            .let => |let| {
                const inner = try e.eval(let.value);
                const outer = e.let_value;
                defer e.let_value = outer;
                e.let_value = inner;
                return e.eval(let.body);
            },
            .let_value => return e.let_value,
        }
    }

    /// Whether a condition is true, rather than false or null.
    pub fn holds(e: *Evaluator, condition: *const Expr) SqlError!bool {
        const result = try e.eval(condition);
        return result != .null and result.boolean;
    }

    /// AND and OR. `decisive` makes the result certain whatever the other operands are.
    fn combine(e: *Evaluator, operands: []const Expr, decisive: bool) SqlError!Value {
        var has_null = false;
        for (operands) |*operand| {
            const result = try e.eval(operand);
            if (result == .null) {
                has_null = true;
            } else if (result.boolean == decisive) return result;
        }
        return if (has_null) .null else .{ .boolean = !decisive };
    }
};
