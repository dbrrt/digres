//! The stored form of a row: a header, a bitmap of nulls, and the values that are not null.
//!
//! Values are not aligned, which keeps rows small; the processors we support read unaligned
//! integers at full speed.

const std = @import("std");
const encoding = @import("encoding.zig");

pub const Error = error{Corrupt};

pub const max_attributes = 1600;

/// How a column is stored. The type decides what the bytes mean.
pub const Attribute = struct {
    /// Null for values of varying length.
    len: ?u16,
};

/// Where a row is: the slot of an item on a heap page.
pub const TupleId = struct {
    block: u32,
    slot: u16,

    /// As a number that queries can carry along.
    pub fn toInt(id: TupleId) i64 {
        return @as(i64, id.block) << 16 | id.slot;
    }

    pub fn fromInt(number: i64) TupleId {
        return .{ .block = @intCast(number >> 16), .slot = @truncate(@as(u64, @bitCast(number))) };
    }
};

pub const Header = struct {
    /// Transaction that inserted the row, and the one that deleted it or 0.
    xmin: u64,
    xmax: u64 = 0,
    /// Commands within those transactions.
    cmin: u32 = 0,
    cmax: u32 = 0,
    /// The next version of an updated row, or the row itself.
    next: TupleId = .{ .block = 0, .slot = 0 },
    flags: Flags = .{},
    attribute_count: u16,

    pub const Flags = packed struct(u16) {
        has_nulls: bool = false,
        reserved: u15 = 0,
    };

    pub const len = 36;

    pub fn encode(header: Header, buffer: *[len]u8) void {
        var e: encoding.Encoder = .{ .buffer = buffer };
        e.int(u64, header.xmin);
        e.int(u64, header.xmax);
        e.int(u32, header.cmin);
        e.int(u32, header.cmax);
        e.int(u32, header.next.block);
        e.int(u16, header.next.slot);
        e.int(u16, @bitCast(header.flags));
        e.int(u16, header.attribute_count);
        e.int(u16, 0);
    }

    pub fn decode(bytes: []const u8) Error!Header {
        var d: encoding.Decoder = .{ .buffer = bytes };
        return .{
            .xmin = try d.int(u64),
            .xmax = try d.int(u64),
            .cmin = try d.int(u32),
            .cmax = try d.int(u32),
            .next = .{ .block = try d.int(u32), .slot = try d.int(u16) },
            .flags = @bitCast(try d.int(u16)),
            .attribute_count = attribute_count: {
                const count = try d.int(u16);
                if (count > max_attributes or try d.int(u16) != 0) return error.Corrupt;
                break :attribute_count count;
            },
        };
    }
};

fn bitmapLen(attribute_count: usize) usize {
    return (attribute_count + 7) / 8;
}

fn varintLen(value: usize) usize {
    var len: usize = 1;
    var rest = value >> 7;
    while (rest != 0) : (rest >>= 7) len += 1;
    return len;
}

/// Size of the row that `encode` makes from these values.
pub fn encodedLen(attributes: []const Attribute, values: []const ?[]const u8) usize {
    var len: usize = Header.len;
    var has_nulls = false;
    for (attributes, values) |attribute, value| {
        const bytes = value orelse {
            has_nulls = true;
            continue;
        };
        len += bytes.len;
        if (attribute.len == null) len += varintLen(bytes.len);
    }
    if (has_nulls) len += bitmapLen(values.len);
    return len;
}

/// Writes a row. `buffer` has at least the size from `encodedLen`. The header's count and null
/// flag are filled in here.
pub fn encode(buffer: []u8, header: Header, attributes: []const Attribute, values: []const ?[]const u8) []u8 {
    std.debug.assert(values.len <= max_attributes);
    var full = header;
    full.attribute_count = @intCast(values.len);
    full.flags.has_nulls = for (values) |value| {
        if (value == null) break true;
    } else false;
    full.encode(buffer[0..Header.len]);

    var e: encoding.Encoder = .{ .buffer = buffer, .len = Header.len };
    if (full.flags.has_nulls) {
        const bitmap = buffer[Header.len..][0..bitmapLen(values.len)];
        @memset(bitmap, 0);
        for (values, 0..) |value, i| {
            if (value == null) bitmap[i / 8] |= @as(u8, 1) << @intCast(i % 8);
        }
        e.len += bitmap.len;
    }
    for (attributes, values) |attribute, value| {
        const bytes = value orelse continue;
        if (attribute.len) |len| {
            std.debug.assert(bytes.len == len);
            e.raw(bytes);
        } else e.bytes(bytes);
    }
    return e.written();
}

/// Reads the values of a row, in order. They point into the row.
pub const Reader = struct {
    decoder: encoding.Decoder,
    bitmap: []const u8,
    count: usize,
    index: usize = 0,

    pub fn init(bytes: []const u8) Error!Reader {
        const header: Header = try .decode(bytes);
        var decoder: encoding.Decoder = .{ .buffer = bytes, .pos = Header.len };
        const bitmap = if (header.flags.has_nulls) try decoder.raw(bitmapLen(header.attribute_count)) else "";
        return .{ .decoder = decoder, .bitmap = bitmap, .count = header.attribute_count };
    }

    /// Columns that were added to the table after the row was written read as null.
    pub fn next(r: *Reader, attribute: Attribute) Error!?[]const u8 {
        const i = r.index;
        r.index += 1;
        if (i >= r.count) return null;
        if (r.bitmap.len != 0 and r.bitmap[i / 8] >> @intCast(i % 8) & 1 != 0) return null;
        return if (attribute.len) |len| try r.decoder.raw(len) else try r.decoder.bytes();
    }
};

/// Reads all values of a row into `values`.
pub fn decode(bytes: []const u8, attributes: []const Attribute, values: []?[]const u8) Error!void {
    var reader: Reader = try .init(bytes);
    for (attributes, values) |attribute, *value| value.* = try reader.next(attribute);
}

const testing = std.testing;

test "random rows round trip" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var data: [4096]u8 = undefined;
    random.bytes(&data);

    for (0..2000) |_| {
        var attributes: [40]Attribute = undefined;
        var values: [40]?[]const u8 = undefined;
        const count = random.uintAtMost(usize, 40);
        for (attributes[0..count], values[0..count]) |*attribute, *value| {
            const len = random.uintLessThan(u16, 200);
            attribute.len = if (random.boolean()) len else null;
            value.* = if (random.uintLessThan(u8, 4) == 0) null else data[random.uintLessThan(u16, 3000)..][0..len];
        }

        var buffer: [16 * 1024]u8 = undefined;
        const header: Header = .{
            .xmin = random.int(u64),
            .xmax = random.int(u64),
            .cmin = random.int(u32),
            .cmax = random.int(u32),
            .next = .{ .block = random.int(u32), .slot = random.int(u16) },
            .attribute_count = 0,
        };
        const row = encode(&buffer, header, attributes[0..count], values[0..count]);
        try testing.expectEqual(encodedLen(attributes[0..count], values[0..count]), row.len);

        const read_header: Header = try .decode(row);
        try testing.expectEqual(header.xmax, read_header.xmax);
        try testing.expectEqual(header.next, read_header.next);
        try testing.expectEqual(count, read_header.attribute_count);

        var read: [40]?[]const u8 = undefined;
        try decode(row, attributes[0..count], read[0..count]);
        for (values[0..count], read[0..count]) |expected, actual| {
            try testing.expectEqual(expected == null, actual == null);
            if (expected) |bytes| try testing.expectEqualSlices(u8, bytes, actual.?);
        }
        // Damage must not lead outside the row.
        buffer[random.uintLessThan(usize, row.len)] = random.int(u8);
        decode(row, attributes[0..count], read[0..count]) catch {};
    }
}

test "columns added later are null" {
    var buffer: [100]u8 = undefined;
    const row = encode(&buffer, .{ .xmin = 1, .attribute_count = 0 }, &.{.{ .len = 2 }}, &.{"ab"});
    var values: [2]?[]const u8 = undefined;
    try decode(row, &.{ .{ .len = 2 }, .{ .len = null } }, &values);
    try testing.expectEqualStrings("ab", values[0].?);
    try testing.expectEqual(null, values[1]);
}
