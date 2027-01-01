//! Rows of a table, in no order, on slotted pages.
//!
//! Every change goes through `apply`, now and in recovery. Free space maps are not logged.

const std = @import("std");
const page_mod = @import("page.zig");
const Page = page_mod.Page;
const buffer_pool = @import("buffer_pool.zig");
const BufferPool = buffer_pool.BufferPool;
const FreeSpaceMap = @import("free_space.zig").FreeSpaceMap;
const page_log = @import("page_log.zig");
const Relation = @import("page_store.zig").Relation;
const wal_mod = @import("wal.zig");
const TupleId = @import("tuple.zig").TupleId;

/// Stored in the page header.
pub const PageKind = enum(u8) {
    heap = 1,
    free_space = 2,
};

pub const Error = buffer_pool.Error || error{TupleTooLong};

/// Kinds of log records of `Resource.heap`. The data is the slot and the new row.
const Change = enum(u8) {
    insert = 1,
    delete = 2,
    /// By one of the same length.
    replace = 3,
};

/// Kinds of log records of `Resource.relation`. The payload is the relation.
pub const FileChange = enum(u8) {
    create = 1,
    drop = 2,
};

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

    /// The id must not belong to another table, but there may be files that a crash left.
    pub fn create(heap: Heap) Error!void {
        heap.pool.files_mutex.lockUncancelable(heap.pool.io);
        defer heap.pool.files_mutex.unlock(heap.pool.io);
        _ = try heap.logFiles(.create);
        try heap.redoFiles(.create);
    }

    pub fn drop(heap: Heap) Error!void {
        heap.pool.files_mutex.lockUncancelable(heap.pool.io);
        defer heap.pool.files_mutex.unlock(heap.pool.io);
        // Files do not wait for the log, as pages do.
        if (try heap.logFiles(.drop)) |range| try heap.pool.wal.?.flush(range.end);
        try heap.redoFiles(.drop);
    }

    fn logFiles(heap: Heap, kind: FileChange) Error!?wal_mod.Range {
        const wal = heap.pool.wal orelse return null;
        var payload: [4]u8 = undefined;
        std.mem.writeInt(u32, &payload, heap.relation.id, .little);
        return try wal.append(.relation, @intFromEnum(kind), &payload);
    }

    pub fn redoFiles(heap: Heap, kind: FileChange) Error!void {
        for ([_]Relation{ heap.relation, heap.free_space.relation }) |relation| {
            heap.pool.discard(relation, 0);
            heap.pool.store.drop(relation) catch |err| if (err != error.NotFound) return err;
            if (kind == .create) try heap.pool.store.create(relation);
        }
    }

    /// Logs and makes a change.
    fn change(buffer: buffer_pool.Buffer, kind: Change, slot: page_mod.Slot, tuple: []const u8) Error!void {
        var slot_bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &slot_bytes, slot, .little);
        const page = try page_log.begin(buffer, @intFromEnum(PageKind.heap), .heap, @intFromEnum(kind), .{ &slot_bytes, tuple });
        apply(page, kind, slot, tuple) catch unreachable;
    }

    fn apply(page: *Page, kind: Change, slot: page_mod.Slot, tuple: []const u8) error{Corrupt}!void {
        switch (kind) {
            .insert => if (tuple.len == 0 or !page.insertAt(slot, tuple)) return error.Corrupt,
            .delete => {
                if (page.item(slot) == null) return error.Corrupt;
                page.delete(slot);
            },
            .replace => {
                const old = page.itemMut(slot) orelse return error.Corrupt;
                if (old.len != tuple.len) return error.Corrupt;
                @memcpy(old, tuple);
            },
        }
    }

    /// Makes a change from the log, unless the page has it.
    pub fn redo(pool: *BufferPool, logged: page_log.Change, kind_byte: u8, end: page_mod.Lsn) Error!void {
        const kind = std.enums.fromInt(Change, kind_byte) orelse return error.Corrupt;
        if (logged.data.len < 2) return error.Corrupt;
        const free = free: {
            const buffer = try logged.open(pool, end) orelse return;
            defer buffer.release();
            const page = buffer.pageMut();
            try apply(page, kind, std.mem.readInt(u16, logged.data[0..2], .little), logged.data[2..]);
            break :free page.freeSpace();
        };
        Heap.init(pool, logged.id.relation.id).noteFreeSpace(logged.id.block, free);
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
                if (tuple.len <= buffer.page().freeSpace()) {
                    const slot = buffer.page().unusedSlot();
                    try change(buffer, .insert, slot, tuple);
                    return .{ .block = block, .slot = slot };
                }
                break :free buffer.page().freeSpace();
            };
            // Now the map no longer offers this page for this size.
            try heap.free_space.set(block, free);
        }

        const block, const free = added: {
            const buffer = try heap.pool.extend(heap.relation);
            defer buffer.release();
            try change(buffer, .insert, 0, tuple);
            break :added .{ buffer.block(), buffer.page().freeSpace() };
        };
        heap.noteFreeSpace(block, free);
        return .{ .block = block, .slot = 0 };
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
            try change(buffer, .delete, id.slot, "");
            break :free buffer.page().freeSpace();
        };
        heap.noteFreeSpace(id.block, free);
        return true;
    }

    /// A change that was made must not look like a failure because of a hint.
    fn noteFreeSpace(heap: Heap, block: u32, free: u16) void {
        heap.free_space.set(block, free) catch {};
    }

    /// Replaces a row, which may move. Returns null if there is none.
    pub fn update(heap: Heap, id: TupleId, tuple: []const u8) Error!?TupleId {
        if (tuple.len > page_mod.max_item_len) return error.TupleTooLong;
        {
            const buffer = try heap.pool.get(.{ .relation = heap.relation, .block = id.block }, .exclusive);
            defer buffer.release();
            const old = buffer.page().item(id.slot) orelse return null;
            if (old.len == tuple.len) {
                try change(buffer, .replace, id.slot, tuple);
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
