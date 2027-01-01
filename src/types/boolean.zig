//! `boolean`

const std = @import("std");
const Order = std.math.Order;
const Writer = std.Io.Writer;
const value = @import("../value.zig");
const Runtime = value.Runtime;
const Value = value.Value;
const SqlError = @import("../diag.zig").Error;
const implement = value.implement;

pub const types = [_]value.Type{.{
    .oid = 16,
    .storage = .boolean,
    .input = input,
    .output = output,
    .receive = receive,
    .send = send,
    .compare = compare,
    .hash = hash,
}};

/// Accepts unique beginnings of these words, in any case.
pub fn parse(text: []const u8) ?bool {
    const word = value.trim(text);
    if (word.len == 0) return null;
    const words = [_]struct { []const u8, bool, usize }{
        .{ "true", true, 1 }, .{ "false", false, 1 }, .{ "yes", true, 1 }, .{ "no", false, 1 },
        .{ "on", true, 2 },   .{ "off", false, 2 },   .{ "1", true, 1 },   .{ "0", false, 1 },
    };
    for (words) |w| {
        if (word.len >= w[2] and std.ascii.startsWithIgnoreCase(w[0], word)) return w[1];
    }
    return null;
}

fn input(rt: *Runtime, text: []const u8) SqlError!Value {
    return .of(parse(text) orelse return value.invalidText(rt, "boolean", text));
}

fn output(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    try w.writeByte(if (v.boolean) 't' else 'f');
}

fn receive(rt: *Runtime, bytes: []const u8) SqlError!Value {
    if (bytes.len != 1) return value.invalidBinary(rt);
    return .of(bytes[0] != 0);
}

fn send(_: *Runtime, w: *Writer, v: Value) Writer.Error!void {
    try w.writeByte(@intFromBool(v.boolean));
}

fn compare(a: Value, b: Value) Order {
    return std.math.order(@intFromBool(a.boolean), @intFromBool(b.boolean));
}

fn hash(v: Value) u64 {
    return @intFromBool(v.boolean);
}

fn comparison(comptime operator: std.math.CompareOperator) fn (bool, bool) bool {
    return struct {
        fn f(a: bool, b: bool) bool {
            return std.math.compare(@intFromBool(a), operator, @intFromBool(b));
        }
    }.f;
}

pub const functions = [_]value.Implementation{
    implement("booleq", comparison(.eq)),
    implement("boolne", comparison(.neq)),
    implement("boollt", comparison(.lt)),
    implement("boolle", comparison(.lte)),
    implement("boolgt", comparison(.gt)),
    implement("boolge", comparison(.gte)),
    implement("bool_int4", struct {
        fn f(b: bool) i32 {
            return @intFromBool(b);
        }
    }.f),
    implement("int4_bool", struct {
        fn f(i: i32) bool {
            return i != 0;
        }
    }.f),
    implement("booltext", struct {
        fn f(b: bool) []const u8 {
            return if (b) "true" else "false";
        }
    }.f),
};
