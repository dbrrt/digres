//! Rows of a table, in no order, on slotted pages.

const std = @import("std");
const page_mod = @import("page.zig");
const Page = page_mod.Page;
const buffer_pool = @import("buffer_pool.zig");
const BufferPool = buffer_pool.BufferPool;
const FreeSpaceMap = @import("free_space.zig").FreeSpaceMap;
const Relation = @import("page_store.zig").Relation;
const TupleId = @import("tuple.zig").TupleId;

/// Stored in the page header.
pub const PageKind = enum(u8) {
    heap = 1,
    free_space = 2,
};

pub const Error = buffer_pool.Error || error{TupleTooLong};

pub const Heap = struct {
    pool: *BufferPool,
    relation: Relation,
    free_space: FreeSpaceMap,

    pub fn init(pool: *BufferPool, relation_id: u32) Heap {
        return .{
            .pool = pool,
            .relation = .{ .id = relation_id },
            .free_space = .init(pool, relation_id),
        };
    }

    pub fn create(heap: Heap) Error!void {
        try heap.pool.store.create(heap.free_space.relation);
        try heap.pool.store.create(heap.relation);
    }

    pub fn drop(heap: Heap) Error!void {
        for ([_]Relation{ heap.relation, heap.free_space.relation }) |relation| {
            heap.pool.discard(relation, 0);
            try heap.pool.store.drop(relation);
        }
    }

    pub fn insert(heap: Heap, tuple: []const u8) Error!TupleId {
        if (tuple.len > page_mod.max_item_len) return error.TupleTooLong;
        while (try heap.free_space.find(tuple.len)) |block| {
            const free = free: {
                const buffer = heap.pool.get(.{ .relation = heap.relation, .block = block }, .exclusive) catch |err| {
                    // The map may outlive the end of the heap after a crash.
                    if (err == error.NotFound) break :free 0;
                    return err;
                };
                defer buffer.release();
                if (buffer.page().isNew()) buffer.pageMut().init(@intFromEnum(PageKind.heap));
                if (tuple.len <= buffer.page().freeSpace()) {
                    return .{ .block = block, .slot = buffer.pageMut().insert(tuple).? };
                }
                break :free buffer.page().freeSpace();
            };
            // Now the map no longer offers this page for this size.
            try heap.free_space.set(block, free);
        }

        const buffer = try heap.pool.extend(heap.relation);
        const page = buffer.pageMut();
        page.init(@intFromEnum(PageKind.heap));
        const id: TupleId = .{ .block = buffer.block(), .slot = page.insert(tuple).? };
        const free = page.freeSpace();
        buffer.release();
        try heap.free_space.set(id.block, free);
        return id;
    }

    /// Copies a row into `buffer`, or returns null if there is none.
    pub fn fetch(heap: Heap, id: TupleId, copy: *[page_mod.max_item_len]u8) Error!?[]u8 {
        const buffer = try heap.pool.get(.{ .relation = heap.relation, .block = id.block }, .shared);
        defer buffer.release();
        const item = buffer.page().item(id.slot) orelse return null;
        @memcpy(copy[0..item.len], item);
        return copy[0..item.len];
    }

    /// Removes a row and its space. Returns false if there is none.
    pub fn delete(heap: Heap, id: TupleId) Error!bool {
        const free = free: {
            const buffer = try heap.pool.get(.{ .relation = heap.relation, .block = id.block }, .exclusive);
            defer buffer.release();
            if (buffer.page().item(id.slot) == null) return false;
            const page = buffer.pageMut();
            page.delete(id.slot);
            break :free page.freeSpace();
        };
        try heap.free_space.set(id.block, free);
        return true;
    }

    /// Replaces a row, which may move. Returns null if there is none.
    pub fn update(heap: Heap, id: TupleId, tuple: []const u8) Error!?TupleId {
        if (tuple.len > page_mod.max_item_len) return error.TupleTooLong;
        {
            const buffer = try heap.pool.get(.{ .relation = heap.relation, .block = id.block }, .exclusive);
            defer buffer.release();
            const old = buffer.page().item(id.slot) orelse return null;
            if (old.len == tuple.len) {
                @memcpy(buffer.pageMut().itemMut(id.slot).?, tuple);
                return id;
            }
        }
        const new = try heap.insert(tuple);
        _ = try heap.delete(id);
        return new;
    }

    pub fn scan(heap: Heap) Error!Scan {
        return .{ .heap = heap, .blocks = try heap.pool.store.blockCount(heap.relation) };
    }
};

/// Reads all rows, a page at a time. It holds no page between calls. Rows that are added or
/// changed during the scan may or may not be seen.
pub const Scan = struct {
    heap: Heap,
    blocks: u32,
    next_block: u32 = 0,
    slot: u16 = 0,
    slot_count: u16 = 0,
    page: Page = undefined,

    pub const Row = struct { id: TupleId, bytes: []const u8 };

    /// The row is valid until the next call.
    pub fn next(s: *Scan) Error!?Row {
        while (true) {
            while (s.slot < s.slot_count) {
                const slot = s.slot;
                s.slot += 1;
                const bytes = s.page.item(slot) orelse continue;
                return .{ .id = .{ .block = s.next_block - 1, .slot = slot }, .bytes = bytes };
            }
            if (s.next_block == s.blocks) return null;
            const buffer = try s.heap.pool.get(.{ .relation = s.heap.relation, .block = s.next_block }, .shared);
            s.page = buffer.page().*;
            buffer.release();
            s.next_block += 1;
            s.slot = 0;
            s.slot_count = s.page.slotCount();
        }
    }
};

const testing = std.testing;
const MemoryPageStore = @import("page_store.zig").MemoryPageStore;

test "random operations match a model" {
    var memory: MemoryPageStore = .init(testing.allocator, testing.io);
    defer memory.deinit();
    var pool: BufferPool = try .init(testing.allocator, testing.io, memory.store(), 8);
    defer pool.deinit();
    const heap: Heap = .init(&pool, 1);
    try heap.create();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var model: std.AutoArrayHashMapUnmanaged(TupleId, []const u8) = .empty;
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var copy: [page_mod.max_item_len]u8 = undefined;

    for (0..10_000) |_| {
        const len = random.intRangeAtMost(usize, 1, if (random.uintLessThan(u8, 20) == 0) 4000 else 100);
        const new = try arena.allocator().alloc(u8, len);
        random.bytes(new);
        const choice = random.uintLessThan(u8, 10);
        if (choice < 5 or model.count() == 0) {
            const entry = try model.getOrPut(arena.allocator(), try heap.insert(new));
            try testing.expect(!entry.found_existing);
            entry.value_ptr.* = new;
            continue;
        }
        const id = model.keys()[random.uintLessThan(usize, model.count())];
        if (choice < 7) {
            try testing.expectEqualSlices(u8, model.get(id).?, (try heap.fetch(id, &copy)).?);
        } else if (choice < 8) {
            const moved = (try heap.update(id, new)).?;
            _ = model.swapRemove(id);
            try model.put(arena.allocator(), moved, new);
        } else {
            try testing.expect(try heap.delete(id));
            try testing.expect(!try heap.delete(id));
            _ = model.swapRemove(id);
        }
    }

    var scan = try heap.scan();
    var seen: usize = 0;
    while (try scan.next()) |row| : (seen += 1) {
        try testing.expectEqualSlices(u8, model.get(row.id).?, row.bytes);
    }
    try testing.expectEqual(model.count(), seen);
    try heap.drop();
}

test "deleted space is used again" {
    var memory: MemoryPageStore = .init(testing.allocator, testing.io);
    defer memory.deinit();
    var pool: BufferPool = try .init(testing.allocator, testing.io, memory.store(), 8);
    defer pool.deinit();
    const heap: Heap = .init(&pool, 1);
    try heap.create();
    try testing.expectError(error.TupleTooLong, heap.insert(&@as([page_mod.size]u8, @splat(1))));

    var ids: [1000]TupleId = undefined;
    var blocks: u32 = 0;
    for (0..5) |round| {
        for (&ids) |*id| id.* = try heap.insert(&@as([200]u8, @splat(1)));
        if (round == 0) blocks = try memory.store().blockCount(heap.relation);
        for (ids) |id| try testing.expect(try heap.delete(id));
    }
    try testing.expectEqual(blocks, try memory.store().blockCount(heap.relation));
}
