//! `real` and `double precision`

const std = @import("std");
const Order = std.math.Order;
const Writer = std.Io.Writer;
const precise_math = @import("../precise_math.zig");
const value = @import("../value.zig");
const Runtime = value.Runtime;
const Value = value.Value;
const SqlError = @import("../diag.zig").Error;
const comparisons = @import("integer.zig").comparisons;
const implement = value.implement;

pub const types = [_]value.Type{ typeOf(700, f32, "real"), typeOf(701, f64, "double precision") };

fn typeOf(oid: u32, comptime T: type, comptime name: []const u8) value.Type {
    const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
    const ops = struct {
        fn input(rt: *Runtime, text: []const u8) SqlError!Value {
            return .of(parse(T, text) catch |err| return switch (err) {
                error.InvalidCharacter => value.invalidText(rt, name, text),
                error.Overflow => rt.diag.fail(.numeric_value_out_of_range, "\"{s}\" is out of range for type {s}", .{ value.trim(text), name }),
            });
        }
        fn output(rt: *Runtime, w: *Writer, v: Value) Writer.Error!void {
            try write(T, w, @floatCast(v.float), rt.extra_float_digits);
        }
        fn receive(rt: *Runtime, bytes: []const u8) SqlError!Value {
            if (bytes.len != @sizeOf(T)) return value.invalidBinary(rt);
            return .of(@as(T, @bitCast(std.mem.readInt(Bits, bytes[0..@sizeOf(T)], .big))));
        }
        fn send(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
            try w.writeInt(Bits, @bitCast(@as(T, @floatCast(v.float))), .big);
        }
    };
    return .{
        .oid = oid,
        .storage = if (T == f32) .float4 else .float8,
        .input = ops.input,
        .output = ops.output,
        .receive = ops.receive,
        .send = ops.send,
        .compare = compare,
        .hash = hash,
    };
}

pub fn parse(comptime T: type, text: []const u8) error{ InvalidCharacter, Overflow }!T {
    const word = value.trim(text);
    // Zig would take underscores.
    if (std.mem.indexOfScalar(u8, word, '_') != null) return error.InvalidCharacter;
    const result = std.fmt.parseFloat(T, word) catch return error.InvalidCharacter;
    const has_letters = word.len > 0 and std.mem.indexOfAny(u8, word, "iInN") != null;
    if (std.math.isInf(result) and !has_letters) return error.Overflow;
    if (result == 0) {
        // Too small to be anything but zero.
        const mantissa = word[0 .. std.mem.indexOfAny(u8, word, "eEpP") orelse word.len];
        const is_hex = std.mem.indexOfAny(u8, word, "xX") != null;
        if (!is_hex and std.mem.indexOfAny(u8, mantissa, "123456789") != null) return error.Overflow;
    }
    return result;
}

/// The shortest text that gives the same number, or with fewer digits if `extra_digits` < 1.
pub fn write(comptime T: type, w: *Writer, number: T, extra_digits: i32) Writer.Error!void {
    if (std.math.isNan(number)) return w.writeAll("NaN");
    if (std.math.isInf(number)) return w.writeAll(if (number < 0) "-Infinity" else "Infinity");
    const normal_digits = if (T == f32) 6 else 15;
    const digit_count: ?usize = if (extra_digits > 0) null else @intCast(@max(1, normal_digits + extra_digits));
    var decimal: Decimal = undefined;
    if (digit_count) |count| {
        decimal.setExact(number);
        decimal.round(count);
    } else decimal.setShortest(T, number);
    const digits = decimal.digits();
    const exponent = decimal.exponent;

    if (std.math.signbit(number)) try w.writeByte('-');
    const limit: i32 = if (digit_count) |count| @intCast(count) else normal_digits;
    if (exponent < -4 or exponent >= limit) {
        try w.writeByte(digits[0]);
        if (digits.len > 1) try w.print(".{s}", .{digits[1..]});
        return w.print("e{c}{d:0>2}", .{ @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    }
    if (exponent < 0) {
        try w.writeAll("0.");
        try w.splatByteAll('0', @intCast(-exponent - 1));
        return w.writeAll(digits);
    }
    const whole: usize = @intCast(exponent + 1);
    if (digits.len <= whole) {
        try w.writeAll(digits);
        return w.splatByteAll('0', whole - digits.len);
    }
    try w.print("{s}.{s}", .{ digits[0..whole], digits[whole..] });
}

/// `d.ddd` times a power of ten, without zeros at the end.
const Decimal = struct {
    buffer: [1100]u8,
    len: usize,
    exponent: i32,

    fn digits(d: *const Decimal) []const u8 {
        return d.buffer[0..d.len];
    }

    fn set(d: *Decimal, all_digits: []const u8, exponent: i32) void {
        d.len = @max(1, std.mem.trimEnd(u8, all_digits, "0").len);
        @memmove(d.buffer[0..d.len], all_digits[0..d.len]);
        d.exponent = exponent;
    }

    fn setShortest(d: *Decimal, comptime T: type, number: T) void {
        var text_buffer: [std.fmt.float.bufferSize(.scientific, f64)]u8 = undefined;
        const text = std.fmt.float.render(&text_buffer, @abs(number), .{ .mode = .scientific }) catch unreachable;
        const e = std.mem.indexOfScalar(u8, text, 'e').?;
        var found: [32]u8 = undefined;
        found[0] = text[0];
        const fraction = if (e > 1) text[2..e] else "";
        @memcpy(found[1..][0..fraction.len], fraction);
        d.set(found[0 .. 1 + fraction.len], std.fmt.parseInt(i32, text[e + 1 ..], 10) catch unreachable);
        if (!d.isHalfway(T, @abs(number))) return;
        // PostgreSQL does not count on a tie being read as the even number.
        var count = d.len + 1;
        while (true) : (count += 1) {
            d.setExact(number);
            d.round(count);
            if (d.reads(T, @abs(number)) and !d.isHalfway(T, @abs(number))) return;
        }
    }

    /// Whether this lies exactly between `number` and a neighbor of it.
    fn isHalfway(d: *const Decimal, comptime T: type, number: T) bool {
        if (d.len > 17 or number == 0) return false;
        const shift = d.exponent - @as(i32, @intCast(d.len - 1));
        // Beyond this, the power of five has too many bits for a number in the middle.
        if (@abs(shift) > 24) return false;
        const integer: f128 = @floatFromInt(std.fmt.parseInt(u64, d.digits(), 10) catch unreachable);
        var power: f128 = 1;
        for (0..@abs(shift)) |_| power *= 10;
        for ([_]T{ std.math.inf(T), -std.math.inf(T) }) |direction| {
            const middle = (@as(f128, number) + std.math.nextAfter(T, number, direction)) / 2;
            if (if (shift >= 0) integer * power == middle else integer == middle * power) return true;
        }
        return false;
    }

    fn reads(d: *const Decimal, comptime T: type, number: T) bool {
        var buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{s}e{d}", .{ d.digits(), d.exponent - @as(i32, @intCast(d.len - 1)) }) catch unreachable;
        return (std.fmt.parseFloat(T, text) catch unreachable) == number;
    }

    /// All digits of the binary number.
    fn setExact(d: *Decimal, number: f64) void {
        if (number == 0) return d.set("0", 0);
        const bits: u64 = @bitCast(@abs(number));
        const fraction = bits & ((1 << 52) - 1);
        const biased: i32 = @intCast(bits >> 52);
        const mantissa = if (biased == 0) fraction else fraction | 1 << 52;
        const shift = @as(i32, @max(1, biased)) - 1075;
        // The largest and the smallest number fit.
        var memory: [32 << 10]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        d.expand(fixed.allocator(), mantissa, shift) catch unreachable;
    }

    fn expand(d: *Decimal, gpa: std.mem.Allocator, mantissa: u64, shift: i32) !void {
        var integer: std.math.big.int.Managed = try .initSet(gpa, mantissa);
        if (shift >= 0) {
            try integer.shiftLeft(&integer, @intCast(shift));
        } else {
            // m / 2^n = m 5^n / 10^n
            var five: std.math.big.int.Managed = try .initSet(gpa, 5);
            var power: std.math.big.int.Managed = try .init(gpa);
            try power.pow(&five, @intCast(-shift));
            var product: std.math.big.int.Managed = try .init(gpa);
            try product.mul(&integer, &power);
            integer = product;
        }
        const text = try integer.toString(gpa, 10, .lower);
        d.set(text, @as(i32, @intCast(text.len)) - 1 + @min(0, shift));
    }

    /// Keeps `count` digits. Halves go to the even digit.
    fn round(d: *Decimal, count: usize) void {
        if (d.len <= count) return;
        const rest = d.buffer[count..d.len];
        const is_odd = d.buffer[count - 1] % 2 == 1;
        const goes_up = rest[0] > '5' or (rest[0] == '5' and (rest.len > 1 or is_odd));
        var end = count;
        if (goes_up) {
            while (end > 0 and d.buffer[end - 1] == '9') end -= 1;
            if (end == 0) return d.set("1", d.exponent + 1);
            d.buffer[end - 1] += 1;
        }
        d.set(d.buffer[0..end], d.exponent);
    }
};

/// NaN is equal to itself and above everything else.
fn order(a: f64, b: f64) Order {
    if (std.math.isNan(a)) return if (std.math.isNan(b)) .eq else .gt;
    if (std.math.isNan(b)) return .lt;
    return std.math.order(a, b);
}

fn compare(a: Value, b: Value) Order {
    return order(a.float, b.float);
}

fn hash(v: Value) u64 {
    const number = if (v.float == 0) 0 else if (std.math.isNan(v.float)) std.math.nan(f64) else v.float;
    return std.hash.int(@as(u64, @bitCast(number)));
}

fn arithmetic(comptime A: type, comptime B: type) type {
    const R = if (A == f32 and B == f32) f32 else f64;
    return struct {
        fn checked(result: R, is_exact_zero: bool, has_infinity: bool) !R {
            if (std.math.isInf(result) and !has_infinity) return error.Overflow;
            if (result == 0 and !is_exact_zero) return error.Underflow;
            return result;
        }
        fn add(a: A, b: B) !R {
            return checked(@as(R, a) + b, true, std.math.isInf(a) or std.math.isInf(b));
        }
        fn subtract(a: A, b: B) !R {
            return checked(@as(R, a) - b, true, std.math.isInf(a) or std.math.isInf(b));
        }
        fn multiply(a: A, b: B) !R {
            return checked(@as(R, a) * b, a == 0 or b == 0, std.math.isInf(a) or std.math.isInf(b));
        }
        fn divide(a: A, b: B) !R {
            if (b == 0 and !std.math.isNan(a)) return error.DivisionByZero;
            return checked(@as(R, a) / b, a == 0 or std.math.isInf(b), std.math.isInf(a));
        }
    };
}

fn comparison(comptime A: type, comptime B: type, comptime operator: std.math.CompareOperator) fn (A, B) bool {
    return struct {
        fn f(a: A, b: B) bool {
            return order(a, b).compare(operator);
        }
    }.f;
}

fn single(comptime T: type) type {
    return struct {
        fn negate(a: T) T {
            return -a;
        }
        fn plus(a: T) T {
            return a;
        }
        fn absolute(a: T) T {
            return @abs(a);
        }
        fn larger(a: T, b: T) T {
            return if (order(a, b) == .gt) a else b;
        }
        fn smaller(a: T, b: T) T {
            return if (order(a, b) == .lt) a else b;
        }
        fn cmp(a: T, b: T) i32 {
            return value.sign(order(a, b));
        }
    };
}

/// Halves go to the even number.
pub fn roundEven(number: f64) f64 {
    const rounded = @round(number);
    if (@abs(number - @trunc(number)) != 0.5) return rounded;
    return 2 * @round(number / 2);
}

fn toInt(comptime From: type, comptime To: type) fn (From) error{Overflow}!To {
    return struct {
        fn f(a: From) error{Overflow}!To {
            const rounded = roundEven(a);
            const low: f64 = @floatFromInt(std.math.minInt(To));
            // The highest number may not be exact, but the one after it is.
            if (!(rounded >= low and rounded < -low)) return error.Overflow;
            return @intFromFloat(rounded);
        }
    }.f;
}

fn fromInt(comptime From: type, comptime To: type) fn (From) To {
    return struct {
        fn f(a: From) To {
            return @floatFromInt(a);
        }
    }.f;
}

const math = struct {
    fn widen(a: f32) f64 {
        return a;
    }
    fn narrow(a: f64) !f32 {
        const result: f32 = @floatCast(a);
        if (std.math.isInf(result) and !std.math.isInf(a)) return error.Overflow;
        if (result == 0 and a != 0) return error.Underflow;
        return result;
    }
    fn ceil(a: f64) f64 {
        return @ceil(a);
    }
    fn floor(a: f64) f64 {
        return @floor(a);
    }
    fn trunc(a: f64) f64 {
        return @trunc(a);
    }
    fn sign(a: f64) f64 {
        return if (a > 0) 1 else if (a < 0) -1 else 0;
    }
    fn sqrt(rt: *Runtime, a: f64) !f64 {
        if (a < 0) return rt.diag.fail(.invalid_argument_for_power_function, "cannot take square root of a negative number", .{});
        return @sqrt(a);
    }
    fn exp(a: f64) !f64 {
        const result = precise_math.exp(a);
        if (std.math.isInf(result) and !std.math.isInf(a)) return error.Overflow;
        if (result == 0 and !std.math.isInf(a)) return error.Underflow;
        return result;
    }
    fn checkLogarithm(rt: *Runtime, a: f64) !void {
        if (a == 0) return rt.diag.fail(.invalid_argument_for_logarithm, "cannot take logarithm of zero", .{});
        if (a < 0) return rt.diag.fail(.invalid_argument_for_logarithm, "cannot take logarithm of a negative number", .{});
    }
    fn ln(rt: *Runtime, a: f64) !f64 {
        try checkLogarithm(rt, a);
        return precise_math.log(a);
    }
    fn log10(rt: *Runtime, a: f64) !f64 {
        try checkLogarithm(rt, a);
        return precise_math.log10(a);
    }
    fn pow(rt: *Runtime, a: f64, b: f64) !f64 {
        if (a == 0 and b < 0)
            return rt.diag.fail(.invalid_argument_for_power_function, "zero raised to a negative power is undefined", .{});
        if (a < 0 and std.math.isFinite(b) and @floor(b) != b)
            return rt.diag.fail(.invalid_argument_for_power_function, "a negative number raised to a non-integer power yields a complex result", .{});
        const result = precise_math.pow(a, b);
        if (std.math.isInf(result) and std.math.isFinite(a) and std.math.isFinite(b)) return error.Overflow;
        if (result == 0 and a != 0 and std.math.isFinite(a) and std.math.isFinite(b)) return error.Underflow;
        return result;
    }
    fn pi() f64 {
        return std.math.pi;
    }
};

pub const functions = functions: {
    @setEvalBranchQuota(10_000);
    var all: []const value.Implementation = &.{
        implement("ftod", math.widen),                   implement("dtof", math.narrow),
        implement("i2tof", fromInt(i16, f32)),           implement("i4tof", fromInt(i32, f32)),
        implement("i8tof", fromInt(i64, f32)),           implement("i2tod", fromInt(i16, f64)),
        implement("i4tod", fromInt(i32, f64)),           implement("i8tod", fromInt(i64, f64)),
        implement("ftoi2", toInt(f32, i16)),             implement("ftoi4", toInt(f32, i32)),
        implement("ftoi8", toInt(f32, i64)),             implement("dtoi2", toInt(f64, i16)),
        implement("dtoi4", toInt(f64, i32)),             implement("dtoi8", toInt(f64, i64)),
        implement("dround", roundEven),                  implement("dceil", math.ceil),
        implement("dfloor", math.floor),                 implement("dtrunc", math.trunc),
        implement("dsign", math.sign),                   implement("dsqrt", math.sqrt),
        implement("dexp", math.exp),                     implement("dlog1", math.ln),
        implement("dlog10", math.log10),                 implement("dpow", math.pow),
        implement("dpi", math.pi),                       implement("btfloat48cmp", mixedOrder(f32, f64)),
        implement("btfloat84cmp", mixedOrder(f64, f32)),
    };
    const names = [_]struct { []const u8, type }{ .{ "4", f32 }, .{ "8", f64 } };
    for (names) |a| {
        const S = single(a[1]);
        const name = "float" ++ a[0];
        all = all ++ .{
            implement(name ++ "um", S.negate),       implement(name ++ "up", S.plus),
            implement(name ++ "abs", S.absolute),    implement(name ++ "larger", S.larger),
            implement(name ++ "smaller", S.smaller), implement("bt" ++ name ++ "cmp", S.cmp),
        };
        for (names) |b| {
            const A = arithmetic(a[1], b[1]);
            const pair = name ++ if (a[1] == b[1]) "" else b[0];
            all = all ++ .{
                implement(pair ++ "pl", A.add),       implement(pair ++ "mi", A.subtract),
                implement(pair ++ "mul", A.multiply), implement(pair ++ "div", A.divide),
            };
            for (comparisons) |c| all = all ++ .{implement(pair ++ c[0], comparison(a[1], b[1], c[1]))};
        }
    }
    break :functions all[0..all.len].*;
};

fn mixedOrder(comptime A: type, comptime B: type) fn (A, B) i32 {
    return struct {
        fn f(a: A, b: B) i32 {
            return value.sign(order(a, b));
        }
    }.f;
}

test "text with fewer digits" {
    const cases = [_]struct { f64, i32, []const u8 }{
        .{ 0.1, 0, "0.1" },
        .{ 0.1, 1, "0.1" },
        .{ 2.0 / 3.0, 0, "0.666666666666667" },
        .{ 2.0 / 3.0, -12, "0.667" },
        .{ 2.0 / 3.0, -15, "0.7" },
        .{ 999999.5, -9, "1e+06" },
        .{ 2.5, -14, "2" },
        .{ 1e23, 0, "1e+23" },
        .{ 1e23, 1, "9.999999999999999e+22" },
        .{ std.math.floatTrueMin(f64), 0, "4.94065645841247e-324" },
        .{ std.math.floatMax(f64), 0, "1.79769313486232e+308" },
        .{ 0, 0, "0" },
        .{ -0.0, 1, "-0" },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        try write(f64, &w, case[0], case[1]);
        try std.testing.expectEqualStrings(case[2], w.buffered());
    }
}
