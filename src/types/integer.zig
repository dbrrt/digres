//! `smallint`, `integer`, `bigint` and `oid`, and types that are stored like them.

const std = @import("std");
const Order = std.math.Order;
const Writer = std.Io.Writer;
const value = @import("../value.zig");
const Runtime = value.Runtime;
const Value = value.Value;
const SqlError = @import("../diag.zig").Error;
const implement = value.implement;

pub const types = [_]value.Type{
    typeOf(21, i16, "smallint"),
    typeOf(23, i32, "integer"),
    typeOf(20, i64, "bigint"),
    typeOf(26, u32, "oid"),
    typeOf(28, u32, "xid"),
};

fn typeOf(oid: u32, comptime T: type, comptime name: []const u8) value.Type {
    const ops = struct {
        fn input(rt: *Runtime, text: []const u8) SqlError!Value {
            return .of(parse(T, text) catch |err| return switch (err) {
                error.InvalidCharacter => value.invalidText(rt, name, text),
                error.Overflow => rt.diag.fail(.numeric_value_out_of_range, "value \"{s}\" is out of range for type {s}", .{ text, name }),
            });
        }
        fn receive(rt: *Runtime, bytes: []const u8) SqlError!Value {
            if (bytes.len != @sizeOf(T)) return value.invalidBinary(rt);
            return .of(std.mem.readInt(T, bytes[0..@sizeOf(T)], .big));
        }
        fn send(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
            try w.writeInt(T, @intCast(v.int), .big);
        }
    };
    return .{
        .oid = oid,
        .storage = .{ .int = .{ .len = @sizeOf(T), .is_signed = T != u32 } },
        .input = ops.input,
        .output = output,
        .receive = ops.receive,
        .send = ops.send,
        .compare = compare,
        .hash = hash,
    };
}

fn output(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    try w.printInt(v.int, 10, .lower, .{});
}

pub fn compare(a: Value, b: Value) Order {
    return std.math.order(a.int, b.int);
}

pub fn hash(v: Value) u64 {
    return std.hash.int(@as(u64, @bitCast(v.int)));
}

/// Decimal, or with a prefix `0x`, `0o` or `0b`, and with single underscores between digits.
pub fn parse(comptime T: type, text: []const u8) error{ InvalidCharacter, Overflow }!T {
    var digits = value.trim(text);
    const is_negative = std.mem.startsWith(u8, digits, "-");
    if (is_negative or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    var base: u8 = 10;
    if (digits.len > 2 and digits[0] == '0') {
        base = switch (digits[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 10,
        };
        if (base != 10) digits = digits[2..];
    }
    var result: i128 = 0;
    var can_separate = base != 10;
    var overflows = false;
    for (digits, 1..) |c, next| {
        if (c == '_' and can_separate and next < digits.len) {
            can_separate = false;
            continue;
        }
        can_separate = true;
        const digit = try std.fmt.charToDigit(c, base);
        if (!overflows) result = result * base + digit;
        if (result > std.math.maxInt(u64)) overflows = true;
    }
    if (digits.len == 0) return error.InvalidCharacter;
    if (overflows) return error.Overflow;
    if (is_negative) result = -result;
    // Negative identifiers wrap around.
    if (T == u32 and result < 0 and result >= std.math.minInt(i32)) return @bitCast(@as(i32, @intCast(result)));
    return std.math.cast(T, result) orelse error.Overflow;
}

fn arithmetic(comptime A: type, comptime B: type) type {
    const R = if (@bitSizeOf(A) > @bitSizeOf(B)) A else B;
    return struct {
        fn add(a: A, b: B) !R {
            return std.math.add(R, a, b);
        }
        fn subtract(a: A, b: B) !R {
            return std.math.sub(R, a, b);
        }
        fn multiply(a: A, b: B) !R {
            return std.math.mul(R, a, b);
        }
        fn divide(a: A, b: B) !R {
            return std.math.divTrunc(R, a, b);
        }
        fn remainder(a: A, b: B) !R {
            if (b == 0) return error.DivisionByZero;
            // Would trap for the lowest number.
            if (b == -1) return 0;
            return @rem(@as(R, a), @as(R, b));
        }
    };
}

fn comparison(comptime A: type, comptime B: type, comptime operator: std.math.CompareOperator) fn (A, B) bool {
    return struct {
        fn f(a: A, b: B) bool {
            return std.math.compare(a, operator, b);
        }
    }.f;
}

fn comparisonCall(comptime A: type, comptime B: type) fn (A, B) i32 {
    return struct {
        fn f(a: A, b: B) i32 {
            return value.sign(std.math.order(@as(i64, a), @as(i64, b)));
        }
    }.f;
}

fn single(comptime T: type) type {
    return struct {
        fn negate(a: T) !T {
            return std.math.negate(a);
        }
        fn plus(a: T) T {
            return a;
        }
        fn absolute(a: T) !T {
            return if (a < 0) std.math.negate(a) else a;
        }
        fn bitNot(a: T) T {
            return ~a;
        }
        fn bitAnd(a: T, b: T) T {
            return a & b;
        }
        fn bitOr(a: T, b: T) T {
            return a | b;
        }
        fn bitXor(a: T, b: T) T {
            return a ^ b;
        }
        // Distances wrap around at the width, which is at least 32 bits as in C.
        const Wide = if (T == i64) i64 else i32;
        fn shiftLeft(a: T, b: i32) T {
            return @truncate(@as(Wide, a) << @truncate(@as(u32, @bitCast(b))));
        }
        fn shiftRight(a: T, b: i32) T {
            return @truncate(@as(Wide, a) >> @truncate(@as(u32, @bitCast(b))));
        }
        fn larger(a: T, b: T) T {
            return @max(a, b);
        }
        fn smaller(a: T, b: T) T {
            return @min(a, b);
        }
    };
}

fn conversion(comptime From: type, comptime To: type) fn (From) error{Overflow}!To {
    return struct {
        fn f(a: From) error{Overflow}!To {
            return std.math.cast(To, a) orelse error.Overflow;
        }
    }.f;
}

const Comparison = struct { []const u8, std.math.CompareOperator };
pub const comparisons = [_]Comparison{ .{ "eq", .eq }, .{ "ne", .neq }, .{ "lt", .lt }, .{ "le", .lte }, .{ "gt", .gt }, .{ "ge", .gte } };

pub const functions = functions: {
    @setEvalBranchQuota(10_000);
    const names = [_]struct { []const u8, type }{ .{ "2", i16 }, .{ "4", i32 }, .{ "8", i64 } };
    var all: []const value.Implementation = &.{
        implement("int28", conversion(i16, i64)),
        implement("i2toi4", conversion(i16, i32)),
        implement("i4toi2", conversion(i32, i16)),
        implement("int48", conversion(i32, i64)),
        implement("int84", conversion(i64, i32)),
        implement("int82", conversion(i64, i16)),
        implement("i8tooid", conversion(i64, u32)),
        implement("oidtoi8", conversion(u32, i64)),
        implement("oidlarger", struct {
            fn f(a: u32, b: u32) u32 {
                return @max(a, b);
            }
        }.f),
        implement("oidsmaller", struct {
            fn f(a: u32, b: u32) u32 {
                return @min(a, b);
            }
        }.f),
        implement("btoidcmp", comparisonCall(u32, u32)),
    };
    for (comparisons) |c| all = all ++ .{implement("oid" ++ c[0], comparison(u32, u32, c[1]))};
    for (names) |a| {
        const S = single(a[1]);
        const name = "int" ++ a[0];
        all = all ++ .{
            implement(name ++ "um", S.negate),       implement(name ++ "up", S.plus),
            implement(name ++ "abs", S.absolute),    implement(name ++ "not", S.bitNot),
            implement(name ++ "and", S.bitAnd),      implement(name ++ "or", S.bitOr),
            implement(name ++ "xor", S.bitXor),      implement(name ++ "shl", S.shiftLeft),
            implement(name ++ "shr", S.shiftRight),  implement(name ++ "larger", S.larger),
            implement(name ++ "smaller", S.smaller),
        };
        for (names) |b| {
            const A = arithmetic(a[1], b[1]);
            // Operators of one type are named after it, those of two types after both.
            const pair = "int" ++ a[0] ++ if (a[1] == b[1]) "" else b[0];
            all = all ++ .{
                implement(pair ++ "pl", A.add),
                implement(pair ++ "mi", A.subtract),
                implement(pair ++ "mul", A.multiply),
                implement(pair ++ "div", A.divide),
                implement("btint" ++ a[0] ++ (if (a[1] == b[1]) "" else b[0]) ++ "cmp", comparisonCall(a[1], b[1])),
            };
            if (a[1] == b[1]) all = all ++ .{implement(pair ++ "mod", A.remainder)};
            for (comparisons) |c| all = all ++ .{implement(pair ++ c[0], comparison(a[1], b[1], c[1]))};
        }
    }
    break :functions all[0..all.len].*;
};

test "text" {
    const cases = [_]struct { []const u8, anyerror!i32 }{
        .{ " 12 ", 12 },
        .{ "-2147483648", -2147483648 },
        .{ "2147483648", error.Overflow },
        .{ "99999999999999999999999999999999999999999999999999", error.Overflow },
        .{ "9999999999999999999999999999999999999999999999999x", error.InvalidCharacter },
        .{ "0x1F", 31 },
        .{ "-0b101", -5 },
        .{ "0o17", 15 },
        .{ "1_000", 1000 },
        .{ "0x_1", 1 },
        .{ "1__0", error.InvalidCharacter },
        .{ "_1", error.InvalidCharacter },
        .{ "1_", error.InvalidCharacter },
        .{ "", error.InvalidCharacter },
        .{ "- 1", error.InvalidCharacter },
        .{ "0x", error.InvalidCharacter },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], parse(i32, case[0]));
    try std.testing.expectEqual(4294967295, parse(u32, "-1"));
}
