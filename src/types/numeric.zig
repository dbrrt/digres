//! `numeric`: decimal numbers of any precision. Digits are in base 10000, like in PostgreSQL,
//! because the number of decimals in a quotient depends on that.

const std = @import("std");
const assert = std.debug.assert;
const Order = std.math.Order;
const Writer = std.Io.Writer;
const float = @import("float.zig");
const integer = @import("integer.zig");
const value = @import("../value.zig");
const Runtime = value.Runtime;
const Value = value.Value;
const SqlError = @import("../diag.zig").Error;
const implement = value.implement;

pub const types = [_]value.Type{.{
    .oid = 1700,
    .storage = .bytes,
    .input = input,
    .output = output,
    .receive = receive,
    .send = send,
    .compare = compareValues,
    .hash = hash,
}};

const base = 10_000;
const max_scale = 16383;
const max_weight = std.math.maxInt(i16);

const Kind = enum(u8) { positive, negative, infinity, negative_infinity, nan };
/// Most digits come from stored rows, which are not aligned.
const Digits = []align(1) const u16;

/// The sum of `digits[i] * base^(weight - i)`. Without zeros at both ends, so equal numbers differ
/// only in `scale`.
pub const Numeric = struct {
    kind: Kind = .positive,
    weight: i32 = 0,
    /// How many decimals are written.
    scale: u16 = 0,
    digits: Digits = &.{},

    pub const zero: Numeric = .{};
    pub const nan: Numeric = .{ .kind = .nan };

    fn isFinite(n: Numeric) bool {
        return n.kind == .positive or n.kind == .negative;
    }

    fn isZero(n: Numeric) bool {
        return n.isFinite() and n.digits.len == 0;
    }

    fn isNegative(n: Numeric) bool {
        return n.kind == .negative or n.kind == .negative_infinity;
    }

    fn sign(n: Numeric) i32 {
        return if (n.isNegative()) -1 else if (n.isZero()) 0 else 1;
    }

    fn negate(n: Numeric) Numeric {
        var result = n;
        result.kind = switch (n.kind) {
            .positive => if (n.digits.len == 0) .positive else .negative,
            .negative => .positive,
            .infinity => .negative_infinity,
            .negative_infinity => .infinity,
            .nan => .nan,
        };
        return result;
    }

    fn absolute(n: Numeric) Numeric {
        return if (n.isNegative()) n.negate() else n;
    }

    /// The digit for `base^power`.
    fn at(n: Numeric, power: i32) u16 {
        const i = n.weight - power;
        return if (i < 0 or i >= n.digits.len) 0 else n.digits[@intCast(i)];
    }

    /// The power of the last digit.
    fn lowest(n: Numeric) i32 {
        return n.weight - @as(i32, @intCast(n.digits.len)) + 1;
    }
};

fn overflow(rt: *Runtime) SqlError {
    return rt.diag.fail(.numeric_value_out_of_range, "value overflows numeric format", .{});
}

/// Removes zeros at the ends.
fn make(rt: *Runtime, is_negative: bool, weight: i32, scale: usize, digits: []const u16) SqlError!Numeric {
    var first: usize = 0;
    while (first < digits.len and digits[first] == 0) first += 1;
    const kept = std.mem.trimEnd(u16, digits[first..], &.{0});
    if (scale > max_scale) return overflow(rt);
    if (kept.len == 0) return .{ .scale = @intCast(scale) };
    const new_weight = weight - @as(i32, @intCast(first));
    if (new_weight > max_weight) return overflow(rt);
    return .{
        .kind = if (is_negative) .negative else .positive,
        .weight = new_weight,
        .scale = @intCast(scale),
        .digits = kept,
    };
}

// Stored form: kind, and for finite numbers the weight, the scale and the digits.

comptime {
    // Digits are used where they are stored.
    assert(@import("builtin").cpu.arch.endian() == .little);
}

pub fn encode(rt: *Runtime, n: Numeric) SqlError![]const u8 {
    if (!n.isFinite()) return rt.dupe(&.{@intFromEnum(n.kind)});
    const result = try rt.alloc(u8, 5 + n.digits.len * 2);
    result[0] = @intFromEnum(n.kind);
    std.mem.writeInt(i16, result[1..3], @intCast(n.weight), .little);
    std.mem.writeInt(u16, result[3..5], n.scale, .little);
    @memcpy(result[5..], std.mem.sliceAsBytes(n.digits));
    return result;
}

pub fn decode(bytes: []const u8) Numeric {
    const kind: Kind = @enumFromInt(bytes[0]);
    if (bytes.len == 1) return .{ .kind = kind };
    return .{
        .kind = kind,
        .weight = std.mem.readInt(i16, bytes[1..3], .little),
        .scale = std.mem.readInt(u16, bytes[3..5], .little),
        .digits = std.mem.bytesAsSlice(u16, bytes[5..]),
    };
}

// Text

fn input(rt: *Runtime, text: []const u8) SqlError!Value {
    const number = parse(rt, text) catch |err| return switch (err) {
        error.SqlError => error.SqlError,
        error.InvalidCharacter => value.invalidText(rt, "numeric", text),
    };
    return .of(try encode(rt, number));
}

pub fn parse(rt: *Runtime, text: []const u8) (SqlError || error{InvalidCharacter})!Numeric {
    var rest = value.trim(text);
    if (std.ascii.eqlIgnoreCase(rest, "nan")) return .nan;
    const is_negative = std.mem.startsWith(u8, rest, "-");
    if (is_negative or std.mem.startsWith(u8, rest, "+")) rest = rest[1..];
    if (std.ascii.eqlIgnoreCase(rest, "inf") or std.ascii.eqlIgnoreCase(rest, "infinity"))
        return .{ .kind = if (is_negative) .negative_infinity else .infinity };
    if (rest.len > 2 and rest[0] == '0' and std.ascii.isAlphabetic(rest[1]) and std.ascii.toLower(rest[1]) != 'e')
        return parseRadix(rt, rest, is_negative);

    // Without the point, and how many digits come before it.
    const decimals = try rt.alloc(u8, rest.len);
    var count: usize = 0;
    var whole: ?usize = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) switch (rest[i]) {
        '0'...'9' => {
            decimals[count] = rest[i] - '0';
            count += 1;
        },
        '.' => {
            if (whole != null) return error.InvalidCharacter;
            whole = count;
        },
        '_' => if (!isBetweenDigits(rest, i)) return error.InvalidCharacter,
        'e', 'E' => break,
        else => return error.InvalidCharacter,
    };
    if (count == 0) return error.InvalidCharacter;
    var exponent: i64 = 0;
    if (i < rest.len) {
        const digits = rest[i + 1 ..];
        for (digits, 0..) |c, k| switch (c) {
            '0'...'9' => {},
            '+', '-' => if (k != 0) return error.InvalidCharacter,
            '_' => if (!isBetweenDigits(digits, k)) return error.InvalidCharacter,
            else => return error.InvalidCharacter,
        };
        exponent = std.fmt.parseInt(i32, digits, 10) catch |err| return switch (err) {
            error.InvalidCharacter => error.InvalidCharacter,
            error.Overflow => overflow(rt),
        };
    }
    const whole_digits = whole orelse count;
    const scale = @max(0, @as(i64, @intCast(count - whole_digits)) - exponent);
    const point = @as(i64, @intCast(whole_digits)) + exponent;
    // Checked here so that the numbers below stay small. Zero fits with any exponent.
    const is_zero = std.mem.allEqual(u8, decimals[0..count], 0);
    if (scale > max_scale) return overflow(rt);
    if (is_zero) return .{ .scale = @intCast(scale) };
    if (point > (max_weight + 2) * 4 + @as(i64, @intCast(count))) return overflow(rt);

    // Groups of four count from the point.
    const weight: i32 = @intCast(@divFloor(point - 1, 4));
    const lead: usize = @intCast((@as(i64, weight) + 1) * 4 - point);
    const digits = try rt.alloc(u16, (lead + count + 3) / 4);
    @memset(digits, 0);
    for (decimals[0..count], lead..) |d, position| {
        digits[position / 4] += @as(u16, d) * power10(3 - position % 4);
    }
    return make(rt, is_negative, weight, @intCast(scale), digits);
}

fn isBetweenDigits(text: []const u8, i: usize) bool {
    return i > 0 and i + 1 < text.len and std.ascii.isDigit(text[i - 1]) and std.ascii.isDigit(text[i + 1]);
}

fn parseRadix(rt: *Runtime, text: []const u8, is_negative: bool) (SqlError || error{InvalidCharacter})!Numeric {
    const radix: u8 = switch (text[1]) {
        'x', 'X' => 16,
        'o', 'O' => 8,
        'b', 'B' => 2,
        else => return error.InvalidCharacter,
    };
    // The last digit comes first here. One in this base has more than 13 bits.
    const digits = try rt.alloc(u16, text.len * 4 / 13 + 1);
    var len: usize = 0;
    for (text[2..], 2..) |c, i| {
        if (c == '_') {
            const has_digit_before = i == 2 or text[i - 1] != '_';
            if (!has_digit_before or i + 1 == text.len) return error.InvalidCharacter;
            continue;
        }
        var carry: u32 = try std.fmt.charToDigit(c, radix);
        for (digits[0..len]) |*d| {
            carry += @as(u32, d.*) * radix;
            d.* = @intCast(carry % base);
            carry /= base;
        }
        if (carry != 0) {
            digits[len] = @intCast(carry);
            len += 1;
        }
    }
    std.mem.reverse(u16, digits[0..len]);
    return make(rt, is_negative, @as(i32, @intCast(len)) - 1, 0, digits[0..len]);
}

fn power10(exponent: usize) u16 {
    return ([_]u16{ 1, 10, 100, 1000 })[exponent];
}

fn output(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    try write(w, decode(v.bytes));
}

pub fn write(w: *Writer, n: Numeric) Writer.Error!void {
    switch (n.kind) {
        .nan => return w.writeAll("NaN"),
        .infinity => return w.writeAll("Infinity"),
        .negative_infinity => return w.writeAll("-Infinity"),
        .negative => try w.writeByte('-'),
        .positive => {},
    }
    if (n.weight < 0 or n.digits.len == 0) {
        try w.writeByte('0');
    } else {
        try w.print("{d}", .{n.at(n.weight)});
        var power = n.weight - 1;
        while (power >= 0) : (power -= 1) try w.print("{d:0>4}", .{n.at(power)});
    }
    if (n.scale == 0) return;
    try w.writeByte('.');
    var left: usize = n.scale;
    var power: i32 = -1;
    while (left > 0) : (power -= 1) {
        var group: [4]u8 = undefined;
        _ = std.fmt.bufPrint(&group, "{d:0>4}", .{n.at(power)}) catch unreachable;
        const count = @min(left, 4);
        try w.writeAll(group[0..count]);
        left -= count;
    }
}

// Binary form

const wire_signs = [_]struct { Kind, u16 }{
    .{ .positive, 0 },               .{ .negative, 0x4000 }, .{ .nan, 0xC000 }, .{ .infinity, 0xD000 },
    .{ .negative_infinity, 0xF000 },
};

fn send(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    const n = decode(v.bytes);
    try w.writeInt(u16, @intCast(n.digits.len), .big);
    try w.writeInt(i16, @intCast(n.weight), .big);
    for (wire_signs) |s| if (s[0] == n.kind) try w.writeInt(u16, s[1], .big);
    try w.writeInt(u16, n.scale, .big);
    for (n.digits) |d| try w.writeInt(u16, d, .big);
}

fn receive(rt: *Runtime, bytes: []const u8) SqlError!Value {
    if (bytes.len < 8 or bytes.len != 8 + @as(usize, std.mem.readInt(u16, bytes[0..2], .big)) * 2) return value.invalidBinary(rt);
    const sign = std.mem.readInt(u16, bytes[4..6], .big);
    const scale = std.mem.readInt(u16, bytes[6..8], .big);
    const kind = for (wire_signs) |s| {
        if (s[1] == sign) break s[0];
    } else return rt.diag.fail(.invalid_binary_representation, "invalid sign in external \"numeric\" value", .{});
    if (kind != .positive and kind != .negative) return .of(try encode(rt, .{ .kind = kind }));
    if (scale > max_scale) return rt.diag.fail(.invalid_binary_representation, "invalid scale in external \"numeric\" value", .{});
    const digits = try rt.alloc(u16, (bytes.len - 8) / 2);
    for (digits, 0..) |*d, i| {
        d.* = std.mem.readInt(u16, bytes[8 + i * 2 ..][0..2], .big);
        if (d.* >= base) return rt.diag.fail(.invalid_binary_representation, "invalid digit in external \"numeric\" value", .{});
    }
    const n = try make(rt, kind == .negative, std.mem.readInt(i16, bytes[2..4], .big), scale, digits);
    // Digits after the scale would be invisible.
    return .of(try encode(rt, try rounded(rt, n, scale, .truncate)));
}

// Comparison

/// NaN is equal to itself and above everything else.
pub fn compare(a: Numeric, b: Numeric) Order {
    if (!a.isFinite() or !b.isFinite()) return std.math.order(rank(a), rank(b));
    if (a.sign() != b.sign()) return std.math.order(a.sign(), b.sign());
    return if (a.isNegative()) compareDigits(b, a) else compareDigits(a, b);
}

fn rank(n: Numeric) u8 {
    return switch (n.kind) {
        .negative_infinity => 0,
        .positive, .negative => 1,
        .infinity => 2,
        .nan => 3,
    };
}

fn compareDigits(a: Numeric, b: Numeric) Order {
    if (a.digits.len == 0 or b.digits.len == 0) return std.math.order(a.digits.len, b.digits.len);
    if (a.weight != b.weight) return std.math.order(a.weight, b.weight);
    for (0..@max(a.digits.len, b.digits.len)) |i| {
        const power = a.weight - @as(i32, @intCast(i));
        const order = std.math.order(a.at(power), b.at(power));
        if (order != .eq) return order;
    }
    return .eq;
}

fn compareValues(a: Value, b: Value) Order {
    return compare(decode(a.bytes), decode(b.bytes));
}

fn hash(v: Value) u64 {
    const n = decode(v.bytes);
    var hasher: std.hash.Wyhash = .init(@intFromEnum(n.kind));
    hasher.update(std.mem.asBytes(&n.weight));
    hasher.update(std.mem.sliceAsBytes(n.digits));
    return hasher.final();
}

// Arithmetic

pub fn add(rt: *Runtime, a: Numeric, b: Numeric) SqlError!Numeric {
    if (!a.isFinite() or !b.isFinite()) {
        if (a.kind == .nan or b.kind == .nan) return .nan;
        if (a.isFinite()) return b;
        return if (b.isFinite() or a.kind == b.kind) a else .nan;
    }
    const scale = @max(a.scale, b.scale);
    if (a.digits.len == 0 or b.digits.len == 0) {
        var result = if (a.digits.len == 0) b else a;
        result.scale = scale;
        return result;
    }
    const weight = @max(a.weight, b.weight) + 1;
    const low = @min(a.lowest(), b.lowest());
    const digits = try rt.alloc(u16, @intCast(weight - low + 1));
    const subtracts = a.isNegative() != b.isNegative();
    const a_is_larger = compareDigits(a, b) != .lt;
    const larger, const smaller = if (a_is_larger) .{ a, b } else .{ b, a };
    var carry: i32 = 0;
    var i = digits.len;
    while (i > 0) {
        i -= 1;
        const power = weight - @as(i32, @intCast(i));
        const second: i32 = smaller.at(power);
        var sum = larger.at(power) + carry + if (subtracts) -second else second;
        carry = 0;
        if (sum >= base) {
            sum -= base;
            carry = 1;
        } else if (sum < 0) {
            sum += base;
            carry = -1;
        }
        digits[i] = @intCast(sum);
    }
    return make(rt, larger.isNegative(), weight, scale, digits);
}

pub fn subtract(rt: *Runtime, a: Numeric, b: Numeric) SqlError!Numeric {
    return add(rt, a, b.negate());
}

pub fn multiply(rt: *Runtime, a: Numeric, b: Numeric) SqlError!Numeric {
    if (!a.isFinite() or !b.isFinite()) return infinite(a, b);
    const scale = @as(usize, a.scale) + b.scale;
    if (a.digits.len == 0 or b.digits.len == 0) return .{ .scale = @min(scale, max_scale) };
    const digits = try rt.alloc(u16, a.digits.len + b.digits.len);
    @memset(digits, 0);
    var i = a.digits.len;
    while (i > 0) {
        i -= 1;
        try checkInterrupt(rt, i);
        var carry: u32 = 0;
        var k = b.digits.len;
        while (k > 0) {
            k -= 1;
            carry += digits[i + k + 1] + @as(u32, a.digits[i]) * b.digits[k];
            digits[i + k + 1] = @intCast(carry % base);
            carry /= base;
        }
        digits[i] = @intCast(carry);
    }
    const is_negative = a.isNegative() != b.isNegative();
    const weight = a.weight + b.weight + 1;
    if (scale <= max_scale) return make(rt, is_negative, weight, scale, digits);
    return rounded(rt, try make(rt, is_negative, weight, max_scale, digits), max_scale, .half_away);
}

/// A product or quotient with an infinity in it.
fn infinite(a: Numeric, b: Numeric) Numeric {
    if (a.kind == .nan or b.kind == .nan or a.isZero() or b.isZero()) return .nan;
    return .{ .kind = if (a.isNegative() != b.isNegative()) .negative_infinity else .infinity };
}

/// Long work can be canceled.
fn checkInterrupt(rt: *Runtime, i: usize) SqlError!void {
    if (i % 1024 == 1023) try rt.interrupt.check(rt.diag);
}

pub fn divide(rt: *Runtime, a: Numeric, b: Numeric) SqlError!Numeric {
    if (try divideSpecial(rt, a, b)) |result| return result;
    // At least 16 significant digits, and the decimals of both numbers.
    const first_a: u16 = if (a.digits.len == 0) 0 else a.digits[0];
    const weight = a.weight - b.weight - @intFromBool(first_a <= b.digits[0]);
    const scale = @min(1000, @max(0, 16 - weight * 4, a.scale, b.scale));
    return rounded(rt, try quotient(rt, a, b, scale), scale, .half_away);
}

fn divideSpecial(rt: *Runtime, a: Numeric, b: Numeric) SqlError!?Numeric {
    if (a.kind == .nan or b.kind == .nan) return .nan;
    if (b.isZero()) return rt.diag.fail(.division_by_zero, "division by zero", .{});
    if (!a.isFinite()) return if (b.isFinite()) infinite(a, b) else .nan;
    return if (b.isFinite()) null else .zero;
}

/// With at least `scale` decimals and one more; the rest is cut off.
fn quotient(rt: *Runtime, a: Numeric, b: Numeric, scale: i32) SqlError!Numeric {
    const last = -(@divFloor(scale + 3, 4) + 1);
    // `a` gets so many digits that the last one of the quotient is for `base^last`.
    const len = @as(i64, a.lowest()) - b.lowest() - last + @as(i64, @intCast(a.digits.len));
    if (a.digits.len == 0 or len <= 0) return .{ .scale = @intCast(scale) };
    // Both are scaled so that the divisor's first digit is large, which makes guesses good.
    const factor: u32 = base / (@as(u32, b.digits[0]) + 1);
    const rest = try rt.alloc(u16, @as(usize, @intCast(len)) + 1);
    const divisor = try rt.alloc(u16, b.digits.len);
    scaleDigits(rest, 1, a.digits, factor);
    scaleDigits(divisor, 0, b.digits, factor);
    const digits = try rt.alloc(u16, @intCast(len));
    @memset(digits, 0);
    const n = divisor.len;
    // The quotient's digit i belongs to the digits of `rest` from i - n + 1 to i + 1.
    for (digits, 0..) |*digit, i| {
        try checkInterrupt(rt, i);
        if (i + 1 < n) continue;
        const part = rest[i + 1 - n ..][0 .. n + 1];
        var guess = @min(base - 1, (@as(u32, part[0]) * base + part[1]) / divisor[0]);
        if (n > 1) {
            while (@as(u64, guess) * divisor[1] > (@as(u64, part[0]) * base + part[1] - @as(u64, guess) * divisor[0]) * base + part[2]) guess -= 1;
        }
        if (guess == 0) continue;
        if (subtractProduct(part, divisor, guess)) {
            guess -= 1;
            addBack(part, divisor);
        }
        digit.* = @intCast(guess);
    }
    return make(rt, a.isNegative() != b.isNegative(), last + @as(i32, @intCast(len)) - 1, @intCast(scale), digits);
}

/// Leaves `lead` digits in front for the carry. Fills up with zeros, or cuts digits off.
fn scaleDigits(to: []u16, lead: u1, from: Digits, factor: u32) void {
    @memset(to, 0);
    var carry: u32 = 0;
    var i = @min(from.len, to.len - lead);
    // Digits that are cut off could still carry.
    if (i < from.len) {
        var k = from.len;
        while (k > i) {
            k -= 1;
            carry = (carry + from[k] * factor) / base;
        }
    }
    while (i > 0) {
        i -= 1;
        carry += from[i] * factor;
        to[i + lead] = @intCast(carry % base);
        carry /= base;
    }
    if (lead == 0) assert(carry == 0) else to[0] = @intCast(carry);
}

/// Whether the result became negative, and is now too large by `base^len`.
fn subtractProduct(part: []u16, divisor: []const u16, factor: u32) bool {
    var borrow: u32 = 0;
    var i = divisor.len;
    while (i > 0) {
        i -= 1;
        const product = divisor[i] * factor + borrow;
        borrow = product / base;
        const low = product % base;
        if (part[i + 1] >= low) {
            part[i + 1] -= @intCast(low);
        } else {
            part[i + 1] = @intCast(@as(u32, part[i + 1]) + base - low);
            borrow += 1;
        }
    }
    const is_negative = part[0] < borrow;
    part[0] = @intCast((@as(u32, part[0]) + base - borrow) % base);
    return is_negative;
}

fn addBack(part: []u16, divisor: []const u16) void {
    var carry: u32 = 0;
    var i = divisor.len;
    while (i > 0) {
        i -= 1;
        carry += @as(u32, part[i + 1]) + divisor[i];
        part[i + 1] = @intCast(carry % base);
        carry /= base;
    }
    part[0] = @intCast((part[0] + carry) % base);
}

pub fn remainder(rt: *Runtime, a: Numeric, b: Numeric) SqlError!Numeric {
    if (a.kind != .nan and !a.isFinite() and !b.isZero()) return .nan;
    if (b.kind == .infinity or b.kind == .negative_infinity) return a;
    if (try divideSpecial(rt, a, b)) |result| return result;
    const whole = try rounded(rt, try quotient(rt, a, b, 0), 0, .truncate);
    var result = try subtract(rt, a, try multiply(rt, whole, b));
    result.scale = @max(a.scale, b.scale);
    return result;
}

const Rounding = enum { half_away, truncate };

/// To `scale` decimals, which can be negative to round before the point.
pub fn rounded(rt: *Runtime, n: Numeric, scale: i32, rounding: Rounding) SqlError!Numeric {
    if (!n.isFinite()) return n;
    const new_scale: u16 = @intCast(@max(0, @min(scale, max_scale)));
    var result = n;
    result.scale = new_scale;
    // How many decimal digits stay, counted from the start of the first group.
    const kept = (@as(i64, n.weight) + 1) * 4 + scale;
    if (kept >= @as(i64, @intCast(n.digits.len)) * 4) return result;
    if (kept < 0 or n.digits.len == 0) return .{ .scale = new_scale };
    const full: usize = @intCast(@divFloor(kept, 4));
    const partial: usize = @intCast(@mod(kept, 4));
    // One more in front for a carry.
    const digits = try rt.alloc(u16, full + 2);
    digits[0] = 0;
    for (digits[1..], n.digits[0 .. full + 1]) |*to, from| to.* = from;
    const unit: u32 = if (partial == 0) base else power10(4 - partial);
    const last = &digits[full + 1];
    const cut = last.* % unit;
    last.* -= @intCast(cut);
    if (rounding == .half_away and cut >= unit / 2) {
        var carry: u32 = unit;
        var i = digits.len;
        while (carry > 0) {
            i -= 1;
            carry += digits[i];
            digits[i] = @intCast(carry % base);
            carry /= base;
        }
    }
    return make(rt, n.isNegative(), n.weight + 1, new_scale, digits);
}

// Conversions

pub fn fromInt(rt: *Runtime, number: i128) SqlError!Numeric {
    var digits: [10]u16 = undefined;
    var left = @abs(number);
    var i = digits.len;
    while (left > 0) : (left /= base) {
        i -= 1;
        digits[i] = @intCast(left % base);
    }
    const count: i32 = @intCast(digits.len - i);
    const kept = try rt.alloc(u16, digits.len - i);
    @memcpy(kept, digits[i..]);
    return make(rt, number < 0, count - 1, 0, kept);
}

fn toInt(rt: *Runtime, n: Numeric, comptime T: type) SqlError!T {
    const name = switch (T) {
        i16 => "smallint",
        i32 => "integer",
        else => "bigint",
    };
    if (n.kind == .nan) return rt.diag.fail(.feature_not_supported, "cannot convert NaN to {s}", .{name});
    if (!n.isFinite()) return rt.diag.fail(.feature_not_supported, "cannot convert infinity to {s}", .{name});
    const whole = try rounded(rt, n, 0, .half_away);
    if (whole.weight > 5) return value.outOfRange(rt.diag, T);
    var result: i128 = 0;
    var power = whole.weight;
    while (power >= 0) : (power -= 1) result = result * base + whole.at(power);
    if (whole.isNegative()) result = -result;
    return std.math.cast(T, result) orelse value.outOfRange(rt.diag, T);
}

fn fromFloat(comptime T: type) fn (*Runtime, T) SqlError!Numeric {
    return struct {
        fn f(rt: *Runtime, number: T) SqlError!Numeric {
            // Only digits that the type can surely hold.
            var buffer: [64]u8 = undefined;
            var w: Writer = .fixed(&buffer);
            float.write(T, &w, number, 0) catch unreachable;
            return parse(rt, w.buffered()) catch |err| switch (err) {
                error.SqlError => error.SqlError,
                error.InvalidCharacter => unreachable,
            };
        }
    }.f;
}

fn toFloat(comptime T: type) fn (*Runtime, Numeric) SqlError!T {
    return struct {
        fn f(rt: *Runtime, n: Numeric) SqlError!T {
            var out: Writer.Allocating = .init(rt.arena);
            write(&out.writer, n) catch return rt.diag.outOfMemory();
            return float.parse(T, out.written()) catch rt.diag.fail(
                .numeric_value_out_of_range,
                "\"{s}\" is out of range for type {s}",
                .{ out.written(), if (T == f32) "real" else "double precision" },
            );
        }
    }.f;
}

pub const Modifier = struct {
    precision: i32,
    scale: i32,

    /// Null for plain `numeric`.
    pub fn of(modifier: i32) ?Modifier {
        if (modifier < 4) return null;
        const bits: u32 = @intCast(modifier - 4);
        return .{ .precision = @intCast(bits >> 16), .scale = @as(i11, @bitCast(@as(u11, @truncate(bits)))) };
    }
};

fn limit(rt: *Runtime, n: Numeric, modifier: i32) SqlError!Numeric {
    const m = Modifier.of(modifier) orelse return n;
    if (n.kind == .nan) return n;
    const whole_digits = m.precision - m.scale;
    if (!n.isFinite()) {
        _ = rt.diag.fail(.numeric_value_out_of_range, "numeric field overflow", .{}) catch {};
        rt.diag.setDetail("A field with precision {d}, scale {d} cannot hold an infinite value.", .{ m.precision, m.scale });
        return error.SqlError;
    }
    const result = try rounded(rt, n, m.scale, .half_away);
    if (result.digits.len > 0) {
        const first = result.digits[0];
        const count = result.weight * 4 + @as(i32, if (first >= 1000) 4 else if (first >= 100) 3 else if (first >= 10) 2 else 1);
        if (count > whole_digits) {
            _ = rt.diag.fail(.numeric_value_out_of_range, "numeric field overflow", .{}) catch {};
            rt.diag.setDetail("A field with precision {d}, scale {d} must round to an absolute value less than {s}{d}.", .{
                m.precision, m.scale, if (whole_digits != 0) "10^" else "", if (whole_digits != 0) whole_digits else 1,
            });
            return error.SqlError;
        }
    }
    return result;
}

// Functions

const Bytes = []const u8;

/// Like `implement`, for functions with `Numeric` in their parameters or result.
fn wrap(comptime f: anytype) value.Call {
    const F = @TypeOf(f);
    const params = @typeInfo(F).@"fn".params;
    return struct {
        fn call(rt: *Runtime, arguments: []const Value) SqlError!Value {
            var converted: std.meta.ArgsTuple(F) = undefined;
            comptime var next: usize = 0;
            inline for (params, 0..) |param, i| {
                if (param.type.? == *Runtime) {
                    converted[i] = rt;
                    continue;
                }
                converted[i] = if (param.type.? == Numeric) decode(arguments[next].bytes) else @intCast(arguments[next].int);
                next += 1;
            }
            const called = @call(.auto, f, converted);
            const result = if (@typeInfo(@TypeOf(called)) == .error_union) try called else called;
            return if (@TypeOf(result) == Numeric) .of(try encode(rt, result)) else .of(result);
        }
    }.call;
}

fn comparison(comptime operator: std.math.CompareOperator) fn (Numeric, Numeric) bool {
    return struct {
        fn f(a: Numeric, b: Numeric) bool {
            return compare(a, b).compare(operator);
        }
    }.f;
}

const ops = struct {
    fn same(a: Numeric) Numeric {
        return a;
    }
    fn larger(a: Numeric, b: Numeric) Numeric {
        return if (compare(a, b) == .gt) a else b;
    }
    fn smaller(a: Numeric, b: Numeric) Numeric {
        return if (compare(a, b) == .lt) a else b;
    }
    fn cmp(a: Numeric, b: Numeric) i32 {
        return value.sign(compare(a, b));
    }
    fn sign(rt: *Runtime, a: Numeric) SqlError!Numeric {
        return if (a.kind == .nan) a else fromInt(rt, a.sign());
    }
    fn scale(a: Numeric) ?i32 {
        return if (a.isFinite()) a.scale else null;
    }
    fn round(rt: *Runtime, a: Numeric, decimals: i32) SqlError!Numeric {
        return rounded(rt, a, std.math.clamp(decimals, -200_000, max_scale), .half_away);
    }
    fn truncate(rt: *Runtime, a: Numeric, decimals: i32) SqlError!Numeric {
        return rounded(rt, a, std.math.clamp(decimals, -200_000, max_scale), .truncate);
    }
    fn towards(rt: *Runtime, a: Numeric, is_up: bool) SqlError!Numeric {
        const whole = try rounded(rt, a, 0, .truncate);
        if (compare(whole, a) == .eq or a.isNegative() == is_up) return whole;
        return add(rt, whole, try fromInt(rt, if (is_up) 1 else -1));
    }
    fn ceil(rt: *Runtime, a: Numeric) SqlError!Numeric {
        return towards(rt, a, true);
    }
    fn floor(rt: *Runtime, a: Numeric) SqlError!Numeric {
        return towards(rt, a, false);
    }
    fn divideWhole(rt: *Runtime, a: Numeric, b: Numeric) SqlError!Numeric {
        if (try divideSpecial(rt, a, b)) |result| return result;
        return rounded(rt, try quotient(rt, a, b, 0), 0, .truncate);
    }
    fn toInt2(rt: *Runtime, a: Numeric) SqlError!i16 {
        return toInt(rt, a, i16);
    }
    fn toInt4(rt: *Runtime, a: Numeric) SqlError!i32 {
        return toInt(rt, a, i32);
    }
    fn toInt8(rt: *Runtime, a: Numeric) SqlError!i64 {
        return toInt(rt, a, i64);
    }
    fn fromBigint(rt: *Runtime, a: i64) SqlError!Numeric {
        return fromInt(rt, a);
    }
    fn fromReal(rt: *Runtime, a: f32) SqlError![]const u8 {
        return encode(rt, try fromFloat(f32)(rt, a));
    }
    fn fromDouble(rt: *Runtime, a: f64) SqlError![]const u8 {
        return encode(rt, try fromFloat(f64)(rt, a));
    }
};

pub const functions = functions: {
    var all: []const value.Implementation = &.{
        .{ "numeric_add", wrap(add) },               .{ "numeric_sub", wrap(subtract) },
        .{ "numeric_mul", wrap(multiply) },          .{ "numeric_div", wrap(divide) },
        .{ "numeric_mod", wrap(remainder) },         .{ "numeric_div_trunc", wrap(ops.divideWhole) },
        .{ "numeric_uminus", wrap(Numeric.negate) }, .{ "numeric_uplus", wrap(ops.same) },
        .{ "numeric_abs", wrap(Numeric.absolute) },  .{ "numeric_sign", wrap(ops.sign) },
        .{ "numeric_scale", wrap(ops.scale) },       .{ "numeric_round", wrap(ops.round) },
        .{ "numeric_trunc", wrap(ops.truncate) },    .{ "numeric_ceil", wrap(ops.ceil) },
        .{ "numeric_floor", wrap(ops.floor) },       .{ "numeric_larger", wrap(ops.larger) },
        .{ "numeric_smaller", wrap(ops.smaller) },   .{ "numeric_cmp", wrap(ops.cmp) },
        .{ "numeric", wrap(limit) },                 .{ "int2_numeric", wrap(ops.fromBigint) },
        .{ "int4_numeric", wrap(ops.fromBigint) },   .{ "int8_numeric", wrap(ops.fromBigint) },
        .{ "numeric_int2", wrap(ops.toInt2) },       .{ "numeric_int4", wrap(ops.toInt4) },
        .{ "numeric_int8", wrap(ops.toInt8) },       .{ "numeric_float4", wrap(toFloat(f32)) },
        .{ "numeric_float8", wrap(toFloat(f64)) },   implement("float4_numeric", ops.fromReal),
        implement("float8_numeric", ops.fromDouble),
    };
    for (integer.comparisons) |c| all = all ++ .{.{ "numeric_" ++ c[0], wrap(comparison(c[1])) }};
    break :functions all[0..all.len].*;
};
