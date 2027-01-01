//! The 8 KiB slotted page.
//!
//!     header | slots -> ... free space ... <- items
//!
//! An item is found through its slot, so items can move within the page while their slot numbers
//! stay the same. Items are never empty.

const std = @import("std");
const encoding = @import("encoding.zig");

pub const size = 8192;
pub const header_size = 24;
const slot_size = 4;
const format_version = 1;

/// The largest item that fits on an otherwise empty page.
pub const max_item_len = size - header_size - slot_size;

pub const Lsn = u64;
pub const Slot = u16;

pub const Error = error{Corrupt};

pub const Page = struct {
    bytes: [size]u8 align(8),

    const lsn_at = 0;
    const checksum_at = 8;
    const version_at = 12;
    const kind_at = 13;
    const lower_at = 14;
    const upper_at = 16;
    // Bytes 18 to 23 are reserved and zero.

    /// `page_kind` belongs to the user of the page, such as heap or index.
    pub fn init(page: *Page, page_kind: u8) void {
        @memset(&page.bytes, 0);
        page.bytes[version_at] = format_version;
        page.bytes[kind_at] = page_kind;
        page.set16(lower_at, header_size);
        page.set16(upper_at, size);
    }

    /// A page that was added to a file but never written.
    pub fn isNew(page: *const Page) bool {
        return page.get16(upper_at) == 0;
    }

    pub fn kind(page: *const Page) u8 {
        return page.bytes[kind_at];
    }

    pub fn lsn(page: *const Page) Lsn {
        return std.mem.readInt(u64, page.bytes[lsn_at..][0..8], .little);
    }

    pub fn setLsn(page: *Page, value: Lsn) void {
        std.mem.writeInt(u64, page.bytes[lsn_at..][0..8], value, .little);
    }

    /// Call just before the page goes to storage. The block number is part of the checksum, so
    /// that a page written to the wrong place is found. A new page stays all zero.
    pub fn seal(page: *Page, block: u32) void {
        if (page.isNew()) return;
        std.mem.writeInt(u32, page.bytes[checksum_at..][0..4], page.checksum(block), .little);
    }

    /// Checks a page from storage. After this, every offset in the page is safe to use.
    pub fn verify(page: *const Page, block: u32) Error!void {
        if (page.isNew()) {
            if (!std.mem.allEqual(u8, &page.bytes, 0)) return error.Corrupt;
            return;
        }
        const stored = std.mem.readInt(u32, page.bytes[checksum_at..][0..4], .little);
        if (stored != page.checksum(block)) return error.Corrupt;
        if (page.bytes[version_at] != format_version) return error.Corrupt;
        if (!page.isConsistent()) return error.Corrupt;
    }

    fn checksum(page: *const Page, block: u32) u32 {
        var crc: encoding.Crc32c = .init();
        crc.update(page.bytes[0..checksum_at]);
        crc.update(page.bytes[checksum_at + 4 ..]);
        crc.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, block)));
        return crc.final();
    }

    fn isConsistent(page: *const Page) bool {
        const lower = page.get16(lower_at);
        const upper = page.get16(upper_at);
        if (lower < header_size or lower > upper or upper > size) return false;
        if ((lower - header_size) % slot_size != 0) return false;
        for (0..page.slotCount()) |i| {
            const slot: Slot = @intCast(i);
            const start = page.itemStart(slot);
            if (start == 0) continue;
            if (page.itemLen(slot) == 0 or start < upper) return false;
            if (@as(usize, start) + page.itemLen(slot) > size) return false;
        }
        return true;
    }

    /// Everything after the header, for pages that hold no items.
    pub fn body(page: *Page) *[size - header_size]u8 {
        return page.bytes[header_size..];
    }

    /// The bytes between slots and items. They mean nothing.
    pub fn hole(page: *const Page) struct { start: u16, end: u16 } {
        return .{ .start = page.get16(lower_at), .end = page.get16(upper_at) };
    }

    /// Number of slots, including unused ones. A new page has none.
    pub fn slotCount(page: *const Page) u16 {
        return (page.get16(lower_at) -| header_size) / slot_size;
    }

    /// The item in a slot, or null if the slot is unused or does not exist.
    pub fn item(page: *const Page, slot: Slot) ?[]const u8 {
        if (slot >= page.slotCount()) return null;
        const start = page.itemStart(slot);
        if (start == 0) return null;
        return page.bytes[start..][0..page.itemLen(slot)];
    }

    pub fn itemMut(page: *Page, slot: Slot) ?[]u8 {
        return @constCast(page.item(slot) orelse return null);
    }

    /// The largest item that an insert can take now, counting space that compaction frees.
    pub fn freeSpace(page: *const Page) u16 {
        var used: usize = page.get16(lower_at);
        var has_unused_slot = false;
        for (0..page.slotCount()) |i| {
            const slot: Slot = @intCast(i);
            if (page.itemStart(slot) == 0) has_unused_slot = true else used += page.itemLen(slot);
        }
        if (!has_unused_slot) used += slot_size;
        return @intCast(size -| used);
    }

    /// Adds an item in the lowest unused slot, or returns null if it does not fit.
    pub fn insert(page: *Page, bytes: []const u8) ?Slot {
        std.debug.assert(bytes.len > 0);
        if (bytes.len > page.freeSpace()) return null;
        const slot = page.unusedSlot();
        page.place(slot, bytes);
        return slot;
    }

    /// The slot that `insert` takes.
    pub fn unusedSlot(page: *const Page) Slot {
        for (0..page.slotCount()) |i| if (page.itemStart(@intCast(i)) == 0) return @intCast(i);
        return page.slotCount();
    }

    /// Adds an item in a chosen unused slot, as recovery needs. Returns false if it does not fit.
    pub fn insertAt(page: *Page, slot: Slot, bytes: []const u8) bool {
        std.debug.assert(bytes.len > 0);
        if (page.item(slot) != null) return false;
        const new_slots = (@as(usize, slot) + 1) -| page.slotCount();
        var used: usize = page.get16(lower_at) + new_slots * slot_size;
        for (0..page.slotCount()) |i| {
            if (page.itemStart(@intCast(i)) != 0) used += page.itemLen(@intCast(i));
        }
        if (used + bytes.len > size) return false;
        page.place(slot, bytes);
        return true;
    }

    /// The caller has checked that the item fits after compaction.
    fn place(page: *Page, slot: Slot, bytes: []const u8) void {
        const old_lower = page.get16(lower_at);
        const lower = @max(old_lower, header_size + (slot + 1) * slot_size);
        if (lower + bytes.len > page.get16(upper_at)) page.compact();
        @memset(page.bytes[old_lower..lower], 0);
        page.set16(lower_at, lower);

        const start: u16 = @intCast(page.get16(upper_at) - bytes.len);
        @memcpy(page.bytes[start..][0..bytes.len], bytes);
        page.set16(upper_at, start);
        page.setSlot(slot, start, @intCast(bytes.len));
    }

    /// Makes a slot unused. Unused slots at the end are removed.
    pub fn delete(page: *Page, slot: Slot) void {
        std.debug.assert(page.item(slot) != null);
        page.setSlot(slot, 0, 0);
        var count = page.slotCount();
        while (count > 0 and page.itemStart(count - 1) == 0) count -= 1;
        page.set16(lower_at, header_size + count * slot_size);
    }

    /// Moves all items to the end of the page, leaving the free space in one piece.
    pub fn compact(page: *Page) void {
        var old: [size]u8 = undefined;
        const old_upper = page.get16(upper_at);
        @memcpy(old[old_upper..], page.bytes[old_upper..]);

        var upper: u16 = size;
        for (0..page.slotCount()) |i| {
            const slot: Slot = @intCast(i);
            const start = page.itemStart(slot);
            if (start == 0) continue;
            const len = page.itemLen(slot);
            upper -= len;
            @memcpy(page.bytes[upper..][0..len], old[start..][0..len]);
            page.setSlot(slot, upper, len);
        }
        page.set16(upper_at, upper);
    }

    fn itemStart(page: *const Page, slot: Slot) u16 {
        return page.get16(header_size + @as(usize, slot) * slot_size);
    }

    fn itemLen(page: *const Page, slot: Slot) u16 {
        return page.get16(header_size + @as(usize, slot) * slot_size + 2);
    }

    fn setSlot(page: *Page, slot: Slot, start: u16, len: u16) void {
        page.set16(header_size + @as(usize, slot) * slot_size, start);
        page.set16(header_size + @as(usize, slot) * slot_size + 2, len);
    }

    fn get16(page: *const Page, at: usize) u16 {
        return std.mem.readInt(u16, page.bytes[at..][0..2], .little);
    }

    fn set16(page: *Page, at: usize, value: u16) void {
        std.mem.writeInt(u16, page.bytes[at..][0..2], value, .little);
    }
};

const testing = std.testing;

test "random operations match a model" {
    const Item = struct { bytes: [300]u8, len: usize };
    for (0..50) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var page: Page = undefined;
        page.init(1);
        var model: [2048]?Item = @splat(null);

        for (0..1000) |_| {
            if (random.uintLessThan(u8, 10) < 6) {
                var new: Item = .{ .bytes = undefined, .len = random.intRangeAtMost(usize, 1, 300) };
                random.bytes(&new.bytes);
                const fits = new.len <= page.freeSpace();
                const slot = page.insert(new.bytes[0..new.len]);
                try testing.expectEqual(fits, slot != null);
                if (slot) |s| {
                    try testing.expect(model[s] == null);
                    model[s] = new;
                }
            } else if (page.slotCount() > 0) {
                const slot = random.uintLessThan(u16, page.slotCount());
                if (model[slot] != null) {
                    page.delete(slot);
                    model[slot] = null;
                }
            }
            try testing.expect(page.isConsistent());
        }
        for (model, 0..) |expected, slot| {
            const actual = page.item(@intCast(slot));
            if (expected) |e| {
                try testing.expectEqualSlices(u8, e.bytes[0..e.len], actual.?);
            } else try testing.expect(actual == null);
        }
    }
}

test "the largest item fits and nothing larger does" {
    var page: Page = undefined;
    page.init(1);
    const bytes: [max_item_len + 1]u8 = @splat('x');
    try testing.expectEqual(null, page.insert(&bytes));
    try testing.expectEqual(0, page.insert(bytes[1..]));
    try testing.expectEqual(0, page.freeSpace());
    try testing.expectEqual(null, page.insert("x"));
}

test "insert at a chosen slot" {
    var page: Page = undefined;
    page.init(1);
    try testing.expect(page.insertAt(3, "three"));
    try testing.expect(!page.insertAt(3, "again"));
    try testing.expectEqual(4, page.slotCount());
    try testing.expectEqual(null, page.item(0));
    try testing.expectEqual(0, page.insert("zero"));
    try testing.expectEqualStrings("three", page.item(3).?);
    try testing.expect(!page.insertAt(2100, "x"));

    // The slots before the chosen one take space too.
    page.init(1);
    const bytes: [max_item_len]u8 = @splat('x');
    try testing.expect(!page.insertAt(3, bytes[0 .. max_item_len - 3 * slot_size + 1]));
    try testing.expect(page.insertAt(3, bytes[0 .. max_item_len - 3 * slot_size]));
}

test "damage and misplaced pages are found" {
    var page: Page = undefined;
    page.init(1);
    _ = page.insert("data");
    page.setLsn(77);
    page.seal(5);
    try page.verify(5);
    try testing.expectError(error.Corrupt, page.verify(6));
    for ([_]usize{ 0, 9, 14, 24, 4000, size - 1 }) |at| {
        page.bytes[at] ^= 1;
        try testing.expectError(error.Corrupt, page.verify(5));
        page.bytes[at] ^= 1;
    }

    @memset(&page.bytes, 0);
    try page.verify(5);
    page.bytes[100] = 1;
    try testing.expectError(error.Corrupt, page.verify(5));
}
