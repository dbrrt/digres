//! The shared page cache.
//!
//! A page in use is pinned, so it stays in its frame, and latched, so readers and writers do not
//! meet. Frames without pins are reused by clock sweep; changed pages are written back first.
//!
//! A thread that holds one page may ask for another, but all threads must take them in the same
//! order. The pool itself never waits for a latch in order to free a frame.
//!
//! With a log, no page is written before the log is durable up to the LSN of the page.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Page = @import("page.zig").Page;
const page_store = @import("page_store.zig");
const PageId = page_store.PageId;
const PageStore = page_store.PageStore;
const Relation = page_store.Relation;
const wal_mod = @import("wal.zig");
const Wal = wal_mod.Wal;

pub const Error = page_store.Error || error{
    /// Every frame is pinned.
    NoFreeBuffers,
};

pub const Mode = enum { shared, exclusive };

const max_usage = 5;

const Frame = struct {
    // Guarded by the pool's mutex.
    id: ?PageId = null,
    pins: u32 = 0,
    usage: u8 = 0,

    latch: Io.RwLock = .init,
    /// Guarded by the latch. False if reading the page failed.
    loaded: bool = false,
    /// Set with an exclusive latch, cleared with a shared latch and `write_lock`.
    dirty: std.atomic.Value(bool) = .init(false),
    write_lock: Io.Mutex = .init,
};

pub const BufferPool = struct {
    gpa: Allocator,
    io: Io,
    store: PageStore,
    wal: ?*Wal = null,
    frames: []Frame,
    pages: []Page,
    /// Guards the map and parts of the frames. Never held during I/O or while waiting for a latch.
    mutex: Io.Mutex = .init,
    map: std.AutoHashMapUnmanaged(PageId, u32) = .empty,
    hand: u32 = 0,
    extend_mutex: Io.Mutex = .init,
    /// Held from logging that files come or go until it is done.
    files_mutex: Io.Mutex = .init,

    /// Frames that got another page since the last `writeAhead`.
    reused: std.atomic.Value(u32) = .init(0),
    /// Frames expected to be reused until the next `writeAhead`.
    demand: u32 = 0,
    /// Pages that had to be written by someone who needed the frame.
    evict_write_count: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: Allocator, io: Io, store: PageStore, frame_count: u32) Allocator.Error!BufferPool {
        const frames = try gpa.alloc(Frame, frame_count);
        errdefer gpa.free(frames);
        @memset(frames, .{});
        const pages = try gpa.alloc(Page, frame_count);
        errdefer gpa.free(pages);
        var pool: BufferPool = .{ .gpa = gpa, .io = io, .store = store, .frames = frames, .pages = pages };
        try pool.map.ensureTotalCapacity(gpa, frame_count);
        return pool;
    }

    /// Does not write changed pages; call `flush` before if they matter.
    pub fn deinit(pool: *BufferPool) void {
        for (pool.frames) |frame| std.debug.assert(frame.pins == 0);
        pool.map.deinit(pool.gpa);
        pool.gpa.free(pool.pages);
        pool.gpa.free(pool.frames);
        pool.* = undefined;
    }

    pub fn get(pool: *BufferPool, id: PageId, mode: Mode) Error!Buffer {
        return pool.fetch(id, mode, .store);
    }

    /// Like `get`, but a damaged page comes back zeroed. For data that can be built again.
    pub fn getOrBlank(pool: *BufferPool, id: PageId, mode: Mode) Error!Buffer {
        return pool.fetch(id, mode, .store_or_blank);
    }

    /// Like `get`, but does not read the page, since the caller replaces all of it.
    pub fn getToReplace(pool: *BufferPool, id: PageId) Error!Buffer {
        return pool.fetch(id, .exclusive, .blank);
    }

    /// Adds a zeroed block to a relation. The caller must initialize it.
    pub fn extend(pool: *BufferPool, relation: Relation) Error!Buffer {
        const block = block: {
            pool.extend_mutex.lockUncancelable(pool.io);
            defer pool.extend_mutex.unlock(pool.io);
            const block = try pool.store.blockCount(relation);
            if (block == std.math.maxInt(u32)) return error.NoSpaceLeft;
            try pool.store.resize(relation, block + 1);
            break :block block;
        };
        return pool.fetch(.{ .relation = relation, .block = block }, .exclusive, .blank);
    }

    /// Makes a relation at least this long.
    pub fn ensureBlocks(pool: *BufferPool, relation: Relation, blocks: u32) Error!void {
        pool.extend_mutex.lockUncancelable(pool.io);
        defer pool.extend_mutex.unlock(pool.io);
        if (try pool.store.blockCount(relation) < blocks) try pool.store.resize(relation, blocks);
    }

    /// Forgets the blocks from `first_block` on, before they are removed from the store. Nobody
    /// else may be using them.
    pub fn discard(pool: *BufferPool, relation: Relation, first_block: u32) void {
        for (0..pool.frames.len) |i| {
            const index: u32 = @intCast(i);
            const frame = &pool.frames[index];
            {
                pool.mutex.lockUncancelable(pool.io);
                defer pool.mutex.unlock(pool.io);
                const id = frame.id orelse continue;
                if (!std.meta.eql(id.relation, relation) or id.block < first_block) continue;
                frame.pins += 1;
            }
            // A flush may still hold the page. After it, the page is blank and never written.
            const buffer: Buffer = .{ .pool = pool, .index = index, .mode = .exclusive };
            buffer.lockLatch();
            frame.dirty.store(false, .release);
            @memset(&pool.pages[index].bytes, 0);
            buffer.release();
        }
    }

    /// Begins a checkpoint in the log. It is complete once all pages are durable that are changed
    /// now, and the control file names the start of the record.
    pub fn beginCheckpoint(pool: *BufferPool) Error!wal_mod.Range {
        // Files have no LSN, so recovery could not tell that a change before the checkpoint is
        // still missing.
        pool.files_mutex.lockUncancelable(pool.io);
        defer pool.files_mutex.unlock(pool.io);
        return pool.wal.?.beginCheckpoint();
    }

    /// Writes all changed pages and makes them durable. The caller must not hold any page.
    pub fn flush(pool: *BufferPool) Error!void {
        try pool.writeAll();
        try pool.store.sync();
    }

    /// Writes all pages that are changed now. The caller must not hold any page.
    pub fn writeAll(pool: *BufferPool) Error!void {
        for (pool.frames, 0..) |*frame, index| {
            if (!frame.dirty.load(.acquire)) continue;
            pool.mutex.lockUncancelable(pool.io);
            frame.pins += 1;
            pool.mutex.unlock(pool.io);

            const buffer: Buffer = .{ .pool = pool, .index = @intCast(index), .mode = .shared };
            buffer.lockLatch();
            defer buffer.release();
            try pool.writeBack(buffer.index);
        }
    }

    /// Writes changed pages that will soon have to make room, so that whoever needs the room does
    /// not have to. Called regularly, from one thread. Returns the number of written pages.
    pub fn writeAhead(pool: *BufferPool, max_writes: u32) Error!u32 {
        const reused = pool.reused.swap(0, .monotonic);
        pool.demand = @max(reused, pool.demand - pool.demand / 8);
        var wanted = @as(u64, pool.demand) * 2;
        var written: u32 = 0;

        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        const start = pool.hand;
        for (0..pool.frames.len) |i| {
            if (wanted == 0 or written == max_writes) break;
            const index: u32 = @intCast((start + i) % pool.frames.len);
            const frame = &pool.frames[index];
            if (frame.pins > 0 or frame.usage > 1) continue;
            wanted -= 1;
            if (!frame.dirty.load(.acquire)) continue;
            frame.pins += 1;
            pool.mutex.unlock(pool.io);
            defer {
                pool.mutex.lockUncancelable(pool.io);
                frame.pins -= 1;
            }
            if (!frame.latch.tryLockShared(pool.io)) continue;
            defer frame.latch.unlockShared(pool.io);
            try pool.writeBack(index);
            written += 1;
        }
        return written;
    }

    const Source = enum { store, store_or_blank, blank };

    fn fetch(pool: *BufferPool, id: PageId, mode: Mode, source: Source) Error!Buffer {
        while (true) {
            pool.mutex.lockUncancelable(pool.io);
            if (pool.map.get(id)) |index| {
                const frame = &pool.frames[index];
                frame.pins += 1;
                frame.usage = @min(frame.usage + 1, max_usage);
                pool.mutex.unlock(pool.io);

                const buffer: Buffer = .{ .pool = pool, .index = index, .mode = mode };
                buffer.lockLatch();
                if (frame.loaded) return buffer;
                // Another thread failed to read it. Try again, to find out why.
                buffer.release();
                continue;
            }

            const index = pool.sweep() orelse {
                pool.mutex.unlock(pool.io);
                return error.NoFreeBuffers;
            };
            const frame = &pool.frames[index];
            if (frame.dirty.load(.acquire)) {
                frame.pins += 1;
                pool.mutex.unlock(pool.io);
                defer pool.unpin(index);
                // Waiting here could deadlock with a thread that waits for a page of the caller.
                if (!frame.latch.tryLockShared(pool.io)) continue;
                defer frame.latch.unlockShared(pool.io);
                try pool.writeBack(index);
                _ = pool.evict_write_count.fetchAdd(1, .monotonic);
                continue;
            }

            if (frame.id) |old| _ = pool.map.remove(old);
            _ = pool.reused.fetchAdd(1, .monotonic);
            pool.map.putAssumeCapacity(id, index);
            frame.id = id;
            frame.pins = 1;
            frame.usage = 1;
            // Without pins, nobody holds the latch.
            frame.latch.lockUncancelable(pool.io);
            pool.mutex.unlock(pool.io);

            const page = &pool.pages[index];
            const buffer: Buffer = .{ .pool = pool, .index = index, .mode = .exclusive };
            frame.loaded = false;
            pool.load(id, page, source) catch |err| {
                pool.mutex.lockUncancelable(pool.io);
                _ = pool.map.remove(id);
                frame.id = null;
                pool.mutex.unlock(pool.io);
                buffer.release();
                return err;
            };
            frame.loaded = true;
            if (mode == .exclusive) return buffer;
            frame.latch.unlock(pool.io);
            frame.latch.lockSharedUncancelable(pool.io);
            return .{ .pool = pool, .index = index, .mode = .shared };
        }
    }

    fn load(pool: *BufferPool, id: PageId, page: *Page, source: Source) Error!void {
        if (source == .blank) {
            @memset(&page.bytes, 0);
            return;
        }
        pool.store.read(id, page) catch |err| {
            if (err != error.Corrupt or source != .store_or_blank) return err;
            @memset(&page.bytes, 0);
        };
    }

    /// Picks a frame without pins that was not used lately. The mutex is held.
    fn sweep(pool: *BufferPool) ?u32 {
        for (0..pool.frames.len * (max_usage + 1)) |_| {
            const index = pool.hand;
            pool.hand = (pool.hand + 1) % @as(u32, @intCast(pool.frames.len));
            const frame = &pool.frames[index];
            if (frame.pins > 0) continue;
            if (frame.usage == 0) return index;
            frame.usage -= 1;
        }
        return null;
    }

    /// The caller holds the latch in shared mode, so the page cannot change.
    fn writeBack(pool: *BufferPool, index: u32) Error!void {
        const frame = &pool.frames[index];
        frame.write_lock.lockUncancelable(pool.io);
        defer frame.write_lock.unlock(pool.io);
        if (!frame.dirty.load(.acquire)) return;
        // Sealing changes the page, and there may be readers.
        var page = pool.pages[index];
        const id = frame.id.?;
        if (pool.wal) |wal| try wal.flush(page.lsn());
        page.seal(id.block);
        try pool.store.write(id, &page);
        frame.dirty.store(false, .release);
    }

    fn unpin(pool: *BufferPool, index: u32) void {
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        pool.frames[index].pins -= 1;
    }
};

/// A pinned and latched page. Every buffer must be released once.
pub const Buffer = struct {
    pool: *BufferPool,
    index: u32,
    mode: Mode,

    pub fn page(buffer: Buffer) *const Page {
        return &buffer.pool.pages[buffer.index];
    }

    /// The page, which counts as changed from now on.
    pub fn pageMut(buffer: Buffer) *Page {
        std.debug.assert(buffer.mode == .exclusive);
        buffer.pool.frames[buffer.index].dirty.store(true, .release);
        return &buffer.pool.pages[buffer.index];
    }

    pub fn id(buffer: Buffer) PageId {
        // The pin keeps it from changing.
        return buffer.pool.frames[buffer.index].id.?;
    }

    pub fn block(buffer: Buffer) u32 {
        return buffer.id().block;
    }

    pub fn release(buffer: Buffer) void {
        const latch = &buffer.pool.frames[buffer.index].latch;
        switch (buffer.mode) {
            .shared => latch.unlockShared(buffer.pool.io),
            .exclusive => latch.unlock(buffer.pool.io),
        }
        buffer.pool.unpin(buffer.index);
    }

    fn lockLatch(buffer: Buffer) void {
        const latch = &buffer.pool.frames[buffer.index].latch;
        switch (buffer.mode) {
            .shared => latch.lockSharedUncancelable(buffer.pool.io),
            .exclusive => latch.lockUncancelable(buffer.pool.io),
        }
    }
};

const testing = std.testing;

const Stress = struct {
    pool: *BufferPool,
    relation: Relation,
    blocks: u32,
    rounds: u32,

    fn counters(page: *const Page) [2]u64 {
        const bytes = page.bytes;
        return .{
            std.mem.readInt(u64, bytes[100..108], .little),
            std.mem.readInt(u64, bytes[8000..8008], .little),
        };
    }

    fn work(s: Stress, seed: u64, failures: *std.atomic.Value(u32)) void {
        s.tryWork(seed) catch {
            _ = failures.fetchAdd(1, .monotonic);
        };
    }

    fn tryWork(s: Stress, seed: u64) !void {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        for (0..s.rounds) |round| {
            const id: PageId = .{ .relation = s.relation, .block = random.uintLessThan(u32, s.blocks) };
            if (round % 2 == 0) {
                const buffer = try s.pool.get(id, .exclusive);
                defer buffer.release();
                const page = buffer.pageMut();
                const value = counters(page);
                try testing.expectEqual(value[0], value[1]);
                std.mem.writeInt(u64, page.bytes[100..108], value[0] + 1, .little);
                std.mem.writeInt(u64, page.bytes[8000..8008], value[0] + 1, .little);
            } else {
                const buffer = try s.pool.get(id, .shared);
                defer buffer.release();
                const value = counters(buffer.page());
                try testing.expectEqual(value[0], value[1]);
            }
            if (round % 200 == 0) try s.pool.flush();
        }
    }
};

test "threads share a dataset ten times the pool" {
    const io = testing.io;
    var memory: page_store.MemoryPageStore = .init(testing.allocator, io);
    defer memory.deinit();
    var pool: BufferPool = try .init(testing.allocator, io, memory.store(), 24);
    defer pool.deinit();

    const stress: Stress = .{ .pool = &pool, .relation = .{ .id = 1 }, .blocks = 240, .rounds = 2000 };
    try memory.store().create(stress.relation);
    for (0..stress.blocks) |i| {
        const buffer = try pool.extend(stress.relation);
        defer buffer.release();
        try testing.expectEqual(i, buffer.block());
        buffer.pageMut().init(1);
    }

    const threads = 8;
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    for (0..threads) |seed| try group.concurrent(io, Stress.work, .{ stress, seed, &failures });
    try group.await(io);
    try testing.expectEqual(0, failures.load(.monotonic));

    try pool.flush();
    var total: u64 = 0;
    for (0..stress.blocks) |block| {
        var page: Page = undefined;
        try memory.store().read(.{ .relation = stress.relation, .block = @intCast(block) }, &page);
        total += Stress.counters(&page)[0];
    }
    try testing.expectEqual(threads * stress.rounds / 2, total);
}

test "pages written ahead spare those who need a frame" {
    var memory: page_store.MemoryPageStore = .init(testing.allocator, testing.io);
    defer memory.deinit();
    var pool: BufferPool = try .init(testing.allocator, testing.io, memory.store(), 200);
    defer pool.deinit();
    const relation: Relation = .{ .id = 1 };
    try memory.store().create(relation);
    try memory.store().resize(relation, 2000);

    var prng: std.Random.DefaultPrng = .init(1);
    var written: u32 = 0;
    for (0..1000) |_| {
        for (0..20) |_| {
            const buffer = try pool.get(.{ .relation = relation, .block = prng.random().uintLessThan(u32, 2000) }, .exclusive);
            defer buffer.release();
            buffer.pageMut().init(1);
        }
        written += try pool.writeAhead(1000);
    }
    // Nine in ten of the 20,000 accesses need a frame.
    try testing.expect(written > 10_000);
    try testing.expect(pool.evict_write_count.load(.monotonic) < 1000);

    // Without demand, there is nothing to do.
    for (0..50) |_| _ = try pool.writeAhead(1000);
    try testing.expectEqual(0, try pool.writeAhead(1000));
}

test "failures leave the pool usable" {
    const io = testing.io;
    var memory: page_store.MemoryPageStore = .init(testing.allocator, io);
    defer memory.deinit();
    const store = memory.store();
    var pool: BufferPool = try .init(testing.allocator, io, store, 2);
    defer pool.deinit();

    const relation: Relation = .{ .id = 1 };
    try store.create(relation);
    const a = try pool.extend(relation);
    const b = try pool.extend(relation);
    try testing.expectError(error.NoFreeBuffers, pool.extend(relation));
    a.release();
    b.release();
    try testing.expectError(error.NotFound, pool.get(.{ .relation = relation, .block = 9 }, .shared));

    var damaged: Page = undefined;
    damaged.init(1);
    const id: PageId = .{ .relation = relation, .block = 2 };
    try store.write(id, &damaged);
    try testing.expectError(error.Corrupt, pool.get(id, .shared));
    const blank = try pool.getOrBlank(id, .shared);
    defer blank.release();
    try testing.expect(blank.page().isNew());
}

test "discarded pages are not written" {
    const io = testing.io;
    var memory: page_store.MemoryPageStore = .init(testing.allocator, io);
    defer memory.deinit();
    const store = memory.store();
    var pool: BufferPool = try .init(testing.allocator, io, store, 4);
    defer pool.deinit();

    const relation: Relation = .{ .id = 1 };
    try store.create(relation);
    for (0..2) |_| {
        const buffer = try pool.extend(relation);
        defer buffer.release();
        buffer.pageMut().init(7);
    }
    pool.discard(relation, 1);
    try store.resize(relation, 1);
    try pool.flush();

    const again = try pool.extend(relation);
    defer again.release();
    try testing.expectEqual(1, again.block());
    try testing.expect(again.page().isNew());
}
