//! `text`, `varchar`, `character`, `name`, `"char"` and `bytea`.
//!
//! Text is compared byte by byte and only ASCII letters have a case, like in the C collation.

const std = @import("std");
const Order = std.math.Order;
const Writer = std.Io.Writer;
const value = @import("../value.zig");
const Runtime = value.Runtime;
const Value = value.Value;
const SqlError = @import("../diag.zig").Error;
const integer = @import("integer.zig");
const implement = value.implement;

pub const types = [_]value.Type{
    textType(25, input, compare, hash),
    textType(1043, input, compare, hash),
    textType(1042, input, comparePadded, hashPadded),
    textType(19, nameInput, compare, hash),
    // Literals without a type.
    textType(705, input, null, null),
    .{
        .oid = 18,
        .storage = .{ .int = .{ .len = 1, .is_signed = false } },
        .input = charInput,
        .output = charOutput,
        .receive = charReceive,
        .send = charSend,
        .compare = integer.compare,
        .hash = integer.hash,
    },
    .{
        .oid = 17,
        .storage = .bytes,
        .input = byteaInput,
        .output = byteaOutput,
        .receive = byteaReceive,
        .send = send,
        .compare = compare,
        .hash = hash,
    },
};

fn textType(
    oid: u32,
    inputFunction: *const fn (*Runtime, []const u8) SqlError!Value,
    compareFunction: ?*const fn (Value, Value) Order,
    hashFunction: ?*const fn (Value) u64,
) value.Type {
    return .{
        .oid = oid,
        .storage = .bytes,
        .input = inputFunction,
        .output = send,
        .receive = receive,
        .send = send,
        .compare = compareFunction,
        .hash = hashFunction,
    };
}

fn input(rt: *Runtime, text: []const u8) SqlError!Value {
    return .of(try rt.dupe(text));
}

fn receive(rt: *Runtime, bytes: []const u8) SqlError!Value {
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null)
        return rt.diag.fail(.character_not_in_repertoire, "invalid byte sequence for encoding \"UTF8\"", .{});
    return input(rt, bytes);
}

fn send(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    try w.writeAll(v.bytes);
}

pub fn compare(a: Value, b: Value) Order {
    return std.mem.order(u8, a.bytes, b.bytes);
}

pub fn hash(v: Value) u64 {
    return std.hash.Wyhash.hash(0, v.bytes);
}

/// Spaces at the end of a `character` mean nothing.
fn unpadded(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, " ");
}

fn comparePadded(a: Value, b: Value) Order {
    return std.mem.order(u8, unpadded(a.bytes), unpadded(b.bytes));
}

fn hashPadded(v: Value) u64 {
    return std.hash.Wyhash.hash(0, unpadded(v.bytes));
}

// Characters. All text is valid UTF-8.

fn isStart(byte: u8) bool {
    return byte & 0xC0 != 0x80;
}

pub fn characterCount(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| count += @intFromBool(isStart(byte));
    return count;
}

/// Where the character with this number starts, or the end of the text.
pub fn characterOffset(text: []const u8, number: usize) usize {
    var left = number;
    for (text, 0..) |byte, i| if (isStart(byte)) {
        if (left == 0) return i;
        left -= 1;
    };
    return text.len;
}

/// At most `limit` bytes, without cutting a character.
fn clip(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and !isStart(text[end])) end -= 1;
    return text[0..end];
}

const max_name = 63;

fn nameInput(rt: *Runtime, text: []const u8) SqlError!Value {
    return .of(try rt.dupe(clip(text, max_name)));
}

// `"char"`: one byte. Those that are not ASCII are written in octal.

fn charInput(_: *Runtime, text: []const u8) SqlError!Value {
    return .of(toByte(text));
}

fn toByte(text: []const u8) u8 {
    if (text.len == 4 and text[0] == '\\') {
        if (std.fmt.parseInt(u9, text[1..], 8) catch null) |byte| return @truncate(byte);
    }
    return if (text.len == 0) 0 else text[0];
}

fn charOutput(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    const byte: u8 = @intCast(v.int);
    if (byte >= 0x80) try w.print("\\{o:0>3}", .{byte}) else if (byte != 0) try w.writeByte(byte);
}

fn charReceive(rt: *Runtime, bytes: []const u8) SqlError!Value {
    if (bytes.len != 1) return value.invalidBinary(rt);
    return .of(bytes[0]);
}

fn charSend(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    try w.writeByte(@intCast(v.int));
}

// `bytea`: hexadecimal after `\x`, or text with `\\` and `\ooo`.

fn byteaInput(rt: *Runtime, text: []const u8) SqlError!Value {
    var result: std.ArrayList(u8) = .initBuffer(try rt.alloc(u8, text.len));
    if (std.mem.startsWith(u8, text, "\\x")) {
        var i: usize = 2;
        while (i < text.len) {
            if (std.mem.indexOfScalar(u8, " \n\t\r", text[i]) != null) {
                i += 1;
                continue;
            }
            const high = try hexDigit(rt, text[i..]);
            if (i + 1 == text.len) return rt.diag.fail(.invalid_parameter_value, "invalid hexadecimal data: odd number of digits", .{});
            const low = try hexDigit(rt, text[i + 1 ..]);
            result.appendAssumeCapacity(high << 4 | low);
            i += 2;
        }
        return .of(result.items);
    }
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '\\') {
            result.appendAssumeCapacity(text[i]);
            i += 1;
        } else if (std.mem.startsWith(u8, text[i + 1 ..], "\\")) {
            result.appendAssumeCapacity('\\');
            i += 2;
        } else {
            const byte = if (text.len - i < 4) null else octal(text[i + 1 ..][0..3]);
            result.appendAssumeCapacity(byte orelse return rt.diag.fail(.invalid_text_representation, "invalid input syntax for type bytea", .{}));
            i += 4;
        }
    }
    return .of(result.items);
}

fn octal(digits: *const [3]u8) ?u8 {
    if (digits[0] > '3') return null;
    var byte: u8 = 0;
    for (digits) |d| {
        if (d < '0' or d > '7') return null;
        byte = byte << 3 | (d - '0');
    }
    return byte;
}

fn hexDigit(rt: *Runtime, text: []const u8) SqlError!u8 {
    return std.fmt.charToDigit(text[0], 16) catch
        rt.diag.fail(.invalid_parameter_value, "invalid hexadecimal digit: \"{s}\"", .{text[0..characterOffset(text, 1)]});
}

fn byteaOutput(rt: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    if (!rt.escapes_bytea) return w.print("\\x{x}", .{v.bytes});
    for (v.bytes) |byte| switch (byte) {
        '\\' => try w.writeAll("\\\\"),
        ' '...'[', ']'...'~' => try w.writeByte(byte),
        else => try w.print("\\{o:0>3}", .{byte}),
    };
}

fn byteaReceive(rt: *Runtime, bytes: []const u8) SqlError!Value {
    return .of(try rt.dupe(bytes));
}

// Functions

const Bytes = []const u8;

fn comparison(comptime is_padded: bool, comptime operator: std.math.CompareOperator) fn (Bytes, Bytes) bool {
    return struct {
        fn f(a: Bytes, b: Bytes) bool {
            return (if (is_padded) comparePadded else compare)(.of(a), .of(b)).compare(operator);
        }
    }.f;
}

fn comparisonCall(comptime is_padded: bool) fn (Bytes, Bytes) i32 {
    return struct {
        fn f(a: Bytes, b: Bytes) i32 {
            return value.sign((if (is_padded) comparePadded else compare)(.of(a), .of(b)));
        }
    }.f;
}

/// Whether the first or the second argument is chosen by `larger` and `smaller`.
fn choice(comptime is_padded: bool, comptime operator: std.math.CompareOperator) fn (Bytes, Bytes) Bytes {
    return struct {
        fn f(a: Bytes, b: Bytes) Bytes {
            return if (comparison(is_padded, operator)(a, b)) a else b;
        }
    }.f;
}

fn charComparison(comptime operator: std.math.CompareOperator) fn (i64, i64) bool {
    return struct {
        fn f(a: i64, b: i64) bool {
            return std.math.compare(a, operator, b);
        }
    }.f;
}

fn mapped(comptime f: fn (u8) u8) fn (*Runtime, Bytes) SqlError!Bytes {
    return struct {
        fn call(rt: *Runtime, text: Bytes) SqlError!Bytes {
            const result = try rt.dupe(text);
            for (result) |*c| c.* = f(c.*);
            return result;
        }
    }.call;
}

const ops = struct {
    fn same(a: Bytes) Bytes {
        return a;
    }
    fn toName(a: Bytes) Bytes {
        return clip(a, max_name);
    }
    fn paddedToName(a: Bytes) Bytes {
        return unpadded(clip(a, max_name));
    }
    fn concatenate(rt: *Runtime, a: Bytes, b: Bytes) SqlError!Bytes {
        return std.mem.concat(rt.arena, u8, &.{ a, b }) catch rt.diag.outOfMemory();
    }
    fn length(a: Bytes) i32 {
        return @intCast(characterCount(a));
    }
    fn paddedLength(a: Bytes) i32 {
        return length(unpadded(a));
    }
    fn byteLength(a: Bytes) i32 {
        return @intCast(a.len);
    }
    fn substringFrom(a: Bytes, start: i32) Bytes {
        return a[characterOffset(a, @intCast(@max(0, @as(i64, start) - 1)))..];
    }
    fn substring(rt: *Runtime, a: Bytes, start: i32, count: i32) SqlError!Bytes {
        if (count < 0) return rt.diag.fail(.substring_error, "negative substring length not allowed", .{});
        const end: usize = @intCast(@max(0, @as(i64, start) - 1 + count));
        const rest = a[0..characterOffset(a, end)];
        return substringFrom(rest, start);
    }

    /// Casts to `varchar(n)`. An explicit cast cuts anything, others only spaces.
    fn limitVarchar(rt: *Runtime, a: Bytes, modifier: i32, is_explicit: bool) SqlError!Bytes {
        const limit = characterLimit(modifier) orelse return a;
        return limited(rt, a, limit, is_explicit, "character varying");
    }
    fn limitPadded(rt: *Runtime, a: Bytes, modifier: i32, is_explicit: bool) SqlError!Bytes {
        const limit = characterLimit(modifier) orelse return a;
        const count = characterCount(a);
        if (count >= limit) return limited(rt, a, limit, is_explicit, "character");
        const result = try rt.alloc(u8, a.len + limit - count);
        @memcpy(result[0..a.len], a);
        @memset(result[a.len..], ' ');
        return result;
    }
    fn limited(rt: *Runtime, a: Bytes, limit: usize, is_explicit: bool, type_name: []const u8) SqlError!Bytes {
        const end = characterOffset(a, limit);
        if (!is_explicit and unpadded(a[end..]).len != 0)
            return rt.diag.fail(.string_data_right_truncation, "value too long for type {s}({d})", .{ type_name, limit });
        return a[0..end];
    }

    fn charToText(rt: *Runtime, a: i64) SqlError!Bytes {
        var buffer: [4]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        charOutput(rt, &w, .of(a)) catch unreachable;
        return rt.dupe(w.buffered());
    }
    fn textToChar(a: Bytes) i64 {
        return toByte(a);
    }
    fn charToInteger(a: i64) i32 {
        return @as(i8, @bitCast(@as(u8, @intCast(a))));
    }
    fn integerToChar(rt: *Runtime, a: i32) SqlError!i64 {
        const byte = std.math.cast(i8, a) orelse return rt.diag.fail(.numeric_value_out_of_range, "\"char\" out of range", .{});
        return @as(u8, @bitCast(byte));
    }
};

/// The number in `varchar(n)` and `character(n)`.
pub fn characterLimit(modifier: i32) ?usize {
    return if (modifier < 4) null else @intCast(modifier - 4);
}

pub const functions = functions: {
    @setEvalBranchQuota(20_000);
    var all: []const value.Implementation = &.{
        implement("textcat", ops.concatenate),
        implement("byteacat", ops.concatenate),
        implement("textlen", ops.length),
        implement("bpcharlen", ops.paddedLength),
        implement("textoctetlen", ops.byteLength),
        implement("bpcharoctetlen", ops.byteLength),
        implement("byteaoctetlen", ops.byteLength),
        implement("lower", mapped(std.ascii.toLower)),
        implement("upper", mapped(std.ascii.toUpper)),
        implement("text_substr", ops.substring),
        implement("text_substr_no_len", ops.substringFrom),
        implement("rtrim1", unpadded),
        implement("name_text", ops.same),
        implement("name_bpchar", ops.same),
        implement("text_name", ops.toName),
        implement("bpchar_name", ops.paddedToName),
        implement("varchar", ops.limitVarchar),
        implement("bpchar", ops.limitPadded),
        implement("char_text", ops.charToText),
        implement("char_bpchar", ops.charToText),
        implement("text_char", ops.textToChar),
        implement("chartoi4", ops.charToInteger),
        implement("i4tochar", ops.integerToChar),
        implement("btcharcmp", struct {
            fn f(a: i64, b: i64) i32 {
                return @intCast(a - b);
            }
        }.f),
        implement("bttextcmp", comparisonCall(false)),
        implement("btnamecmp", comparisonCall(false)),
        implement("btnametextcmp", comparisonCall(false)),
        implement("bttextnamecmp", comparisonCall(false)),
        implement("byteacmp", comparisonCall(false)),
        implement("bpcharcmp", comparisonCall(true)),
        implement("text_larger", choice(false, .gt)),
        implement("text_smaller", choice(false, .lt)),
        implement("bpchar_larger", choice(true, .gte)),
        implement("bpchar_smaller", choice(true, .lte)),
    };
    for (integer.comparisons) |c| {
        const is_equality = c[1] == .eq or c[1] == .neq;
        for (.{ "bytea", "name", if (is_equality) "text" else "text_" }) |name|
            all = all ++ .{implement(name ++ c[0], comparison(false, c[1]))};
        all = all ++ .{
            implement("name" ++ c[0] ++ "text", comparison(false, c[1])),
            implement("text" ++ c[0] ++ "name", comparison(false, c[1])),
            implement("bpchar" ++ c[0], comparison(true, c[1])),
            implement("char" ++ c[0], charComparison(c[1])),
        };
    }
    break :functions all[0..all.len].*;
};
