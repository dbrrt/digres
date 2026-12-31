//! Remembers how much room each heap page has.
//!
//! One byte per heap page, in units of 32 bytes. The values are hints: they are not logged, and
//! a caller that finds less room than promised corrects them. A lost map only wastes space until
//! the next vacuum.

const std = @import("std");
const page_mod = @import("page.zig");
const Page = page_mod.Page;
const buffer_pool = @import("buffer_pool.zig");
const BufferPool = buffer_pool.BufferPool;
const Error = buffer_pool.Error;
const Relation = @import("page_store.zig").Relation;
const PageKind = @import("heap.zig").PageKind;

const unit = 32;
const entries_per_page = page_mod.size - page_mod.header_size;

pub const FreeSpaceMap = struct {
    pool: *BufferPool,
    relation: Relation,

    pub fn init(pool: *BufferPool, relation_id: u32) FreeSpaceMap {
        return .{ .pool = pool, .relation = .{ .id = relation_id, .fork = .free_space } };
    }

    /// Records the largest item that fits on a heap page.
    pub fn set(map: FreeSpaceMap, heap_block: u32, free: u16) Error!void {
        const block = heap_block / entries_per_page;
        const value: u8 = @intCast(@min(free / unit, 255));
        try map.pool.ensureBlocks(map.relation, block + 1);
        const buffer = try map.pool.getOrBlank(.{ .relation = map.relation, .block = block }, .exclusive);
        defer buffer.release();
        const at = page_mod.header_size + heap_block % entries_per_page;
        if (buffer.page().bytes[at] == value) return;
        const page = buffer.pageMut();
        if (page.isNew()) page.init(@intFromEnum(PageKind.free_space));
        page.bytes[at] = value;
    }

    /// A heap page that probably has room for an item, or null.
    pub fn find(map: FreeSpaceMap, len: usize) Error!?u32 {
        const units = std.math.divCeil(usize, len, unit) catch unreachable;
        const needed = std.math.cast(u8, units) orelse return null;
        const blocks = try map.pool.store.blockCount(map.relation);
        for (0..blocks) |i| {
            const block: u32 = @intCast(i);
            const buffer = try map.pool.getOrBlank(.{ .relation = map.relation, .block = block }, .shared);
            defer buffer.release();
            const index = firstAtLeast(buffer.page().bytes[page_mod.header_size..], needed) orelse continue;
            return block * entries_per_page + index;
        }
        return null;
    }

    /// Forgets heap pages from `heap_blocks` on, after the heap was cut.
    pub fn truncate(map: FreeSpaceMap, heap_blocks: u32) Error!void {
        const blocks = try map.pool.store.blockCount(map.relation);
        const kept = std.math.divCeil(u32, heap_blocks, entries_per_page) catch unreachable;
        if (kept < blocks) {
            map.pool.discard(map.relation, kept);
            try map.pool.store.resize(map.relation, kept);
        }
        const used = heap_blocks % entries_per_page;
        if (used == 0 or kept > blocks) return;
        const buffer = try map.pool.getOrBlank(.{ .relation = map.relation, .block = kept - 1 }, .exclusive);
        defer buffer.release();
        if (!buffer.page().isNew()) @memset(buffer.pageMut().body()[used..], 0);
    }
};

fn firstAtLeast(bytes: []const u8, needed: u8) ?u32 {
    const width = 32;
    var i: usize = 0;
    while (i + width <= bytes.len) : (i += width) {
        const chunk: @Vector(width, u8) = bytes[i..][0..width].*;
        const mask: u32 = @bitCast(chunk >= @as(@Vector(width, u8), @splat(needed)));
        if (mask != 0) return @intCast(i + @ctz(mask));
    }
    while (i < bytes.len) : (i += 1) if (bytes[i] >= needed) return @intCast(i);
    return null;
}

test "find pages with room" {
    const testing = std.testing;
    var memory: @import("page_store.zig").MemoryPageStore = .init(testing.allocator, testing.io);
    defer memory.deinit();
    var pool: BufferPool = try .init(testing.allocator, testing.io, memory.store(), 4);
    defer pool.deinit();
    const map: FreeSpaceMap = .init(&pool, 1);
    try memory.store().create(map.relation);

    try testing.expectEqual(null, try map.find(1));
    try map.set(3, 100);
    try map.set(40, 5000);
    try map.set(20_000, 8000);
    try testing.expectEqual(3, try map.find(96));
    try testing.expectEqual(40, try map.find(97));
    try testing.expectEqual(20_000, try map.find(5001));
    try testing.expectEqual(null, try map.find(page_mod.max_item_len));
    try map.truncate(41);
    try testing.expectEqual(40, try map.find(97));
    try testing.expectEqual(null, try map.find(5001));
    try map.truncate(40);
    try testing.expectEqual(null, try map.find(97));
    try map.set(3, 0);
    try testing.expectEqual(null, try map.find(1));
}
