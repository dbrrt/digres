//! Binary encoding for persistent data: little-endian integers, varints, and CRC32C.

const std = @import("std");

/// CRC32C, the Castagnoli polynomial.
pub const Crc32c = std.hash.crc.Crc32Iscsi;

pub fn crc32c(bytes: []const u8) u32 {
    return Crc32c.hash(bytes);
}

pub const max_varint_len = 10;

/// Writes into a fixed buffer. The caller sizes the buffer, so running out is a bug.
pub const Encoder = struct {
    buffer: []u8,
    len: usize = 0,

    pub fn int(e: *Encoder, comptime T: type, value: T) void {
        std.mem.writeInt(T, e.buffer[e.len..][0..@sizeOf(T)], value, .little);
        e.len += @sizeOf(T);
    }

    /// Seven bits per byte, lowest first; the top bit marks that more follow.
    pub fn varint(e: *Encoder, value: u64) void {
        var rest = value;
        while (rest >= 0x80) : (rest >>= 7) e.int(u8, @as(u8, @truncate(rest)) | 0x80);
        e.int(u8, @truncate(rest));
    }

    pub fn raw(e: *Encoder, value: []const u8) void {
        @memcpy(e.buffer[e.len..][0..value.len], value);
        e.len += value.len;
    }

    /// Bytes with their length in front.
    pub fn bytes(e: *Encoder, value: []const u8) void {
        e.varint(value.len);
        e.raw(value);
    }

    pub fn written(e: *const Encoder) []u8 {
        return e.buffer[0..e.len];
    }
};

/// Reads what `Encoder` wrote. The input may be damaged, so every read is checked.
pub const Decoder = struct {
    buffer: []const u8,
    pos: usize = 0,

    pub const Error = error{Corrupt};

    pub fn int(d: *Decoder, comptime T: type) Error!T {
        return std.mem.readInt(T, (try d.raw(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    pub fn varint(d: *Decoder) Error!u64 {
        var value: u64 = 0;
        for (0..max_varint_len) |i| {
            const byte = try d.int(u8);
            // The tenth byte has room for one bit only.
            if (i == max_varint_len - 1 and byte > 1) return error.Corrupt;
            value |= @as(u64, byte & 0x7f) << @intCast(7 * i);
            if (byte & 0x80 == 0) return value;
        }
        return error.Corrupt;
    }

    pub fn raw(d: *Decoder, len: usize) Error![]const u8 {
        if (len > d.remaining()) return error.Corrupt;
        defer d.pos += len;
        return d.buffer[d.pos..][0..len];
    }

    pub fn bytes(d: *Decoder) Error![]const u8 {
        const len = std.math.cast(usize, try d.varint()) orelse return error.Corrupt;
        return d.raw(len);
    }

    pub fn remaining(d: *const Decoder) usize {
        return d.buffer.len - d.pos;
    }
};

const testing = std.testing;

test "known values" {
    try testing.expectEqual(0xe3069283, crc32c("123456789"));
    try testing.expectEqual(0x8a9136aa, crc32c(&@as([32]u8, @splat(0))));

    var buffer: [32]u8 = undefined;
    var e: Encoder = .{ .buffer = &buffer };
    e.varint(300);
    e.int(u32, 0x01020304);
    e.bytes("hi");
    try testing.expectEqualSlices(u8, "\xac\x02\x04\x03\x02\x01\x02hi", e.written());
}

test "round trip" {
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    for (0..2000) |_| {
        const number = random.int(u64) >> random.int(u6);
        const signed = random.int(i64);
        var data: [40]u8 = undefined;
        random.bytes(&data);
        const text = data[0..random.uintAtMost(usize, data.len)];

        var buffer: [80]u8 = undefined;
        var e: Encoder = .{ .buffer = &buffer };
        e.varint(number);
        e.int(i64, signed);
        e.bytes(text);

        var d: Decoder = .{ .buffer = e.written() };
        try testing.expectEqual(number, try d.varint());
        try testing.expectEqual(signed, try d.int(i64));
        try testing.expectEqualSlices(u8, text, try d.bytes());
        try testing.expectEqual(0, d.remaining());

        // Cut short anywhere, some read must fail.
        var cut: Decoder = .{ .buffer = buffer[0..random.uintLessThan(usize, e.len)] };
        const failed = failed: {
            _ = cut.varint() catch break :failed true;
            _ = cut.int(i64) catch break :failed true;
            _ = cut.bytes() catch break :failed true;
            break :failed false;
        };
        try testing.expect(failed);
    }
}

test "damaged input is refused" {
    var endless: Decoder = .{ .buffer = &@as([20]u8, @splat(0xff)) };
    try testing.expectError(error.Corrupt, endless.varint());
    var too_long: Decoder = .{ .buffer = "\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01abc" };
    try testing.expectError(error.Corrupt, too_long.bytes());
}
