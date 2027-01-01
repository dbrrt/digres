//! Exponentials and logarithms of `f64` that are right to the last digit, computed in `f128`.
//! Those in `std` can be off by several units.

const std = @import("std");

const ln2: f128 = 0.693147180559945309417232121458176568075500134360255;
const ln10: f128 = 2.302585092994045684017991454684364207601101488628773;

/// For finite, positive numbers.
fn wideLog(a: f64) f128 {
    const parts = std.math.frexp(a);
    var exponent = parts.exponent;
    var mantissa: f128 = parts.significand;
    if (mantissa < std.math.sqrt1_2) {
        mantissa *= 2;
        exponent -= 1;
    }
    // ln m = 2 atanh((m - 1) / (m + 1)), where the argument is below 0.172.
    const x = (mantissa - 1) / (mantissa + 1);
    const square = x * x;
    var sum: f128 = 0;
    var n: u32 = 41;
    while (n > 1) : (n -= 2) sum = (sum + 1 / @as(f128, @floatFromInt(n))) * square;
    return 2 * x * (1 + sum) + @as(f128, @floatFromInt(exponent)) * ln2;
}

fn wideExp(x: f128) f64 {
    if (x > 710) return std.math.inf(f64);
    if (x < -746) return 0;
    const n = @round(x / ln2);
    const r = x - n * ln2;
    var sum: f128 = 1;
    var k: u32 = 26;
    while (k > 0) : (k -= 1) sum = 1 + sum * r / @as(f128, @floatFromInt(k));
    return @floatCast(std.math.scalbn(sum, @as(i32, @intFromFloat(n))));
}

pub fn exp(a: f64) f64 {
    return if (std.math.isFinite(a)) wideExp(a) else @exp(a);
}

/// For positive numbers.
pub fn log(a: f64) f64 {
    return if (std.math.isFinite(a)) @floatCast(wideLog(a)) else a;
}

pub fn log10(a: f64) f64 {
    return if (std.math.isFinite(a)) @floatCast(wideLog(a) / ln10) else a;
}

pub fn pow(a: f64, b: f64) f64 {
    if (a == 0 or b == 0 or !std.math.isFinite(a) or !std.math.isFinite(b)) return std.math.pow(f64, a, b);
    if (a < 0 and @trunc(b) != b) return std.math.nan(f64);
    const result = wideExp(wideLog(@abs(a)) * b);
    // Numbers from 2^53 are all even.
    const is_odd = @abs(b) < 0x1p53 and @mod(b, 2) == 1;
    return if (a < 0 and is_odd) -result else result;
}

test "powers and logarithms" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0.001, pow(100, -1.5));
    try expectEqual(1e200, pow(100, 100));
    try expectEqual(-8, pow(-2, 3));
    try expectEqual(0.25, pow(-2, -2));
    try expectEqual(0x1p-1074, pow(2, -1074));
    try expectEqual(0, pow(2, -1076));
    try expectEqual(std.math.inf(f64), pow(2, 1024));
    try expectEqual(3, log10(1000));
    try expectEqual(-5, log10(1e-5));
    try expectEqual(std.math.e, exp(1));
    try expectEqual(1, log(std.math.e));
    try expectEqual(0, log(1));
}
