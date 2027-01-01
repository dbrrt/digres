//! Brings the pages in storage up to the end of the log after a crash.
//!
//! Transactions that were running during the crash never committed, so nobody sees their rows.
//! Files of tables that they created are left to `removeLeftovers` of the catalog.

const std = @import("std");
const Allocator = std.mem.Allocator;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const heap_mod = @import("heap.zig");
const Heap = heap_mod.Heap;
const page_log = @import("page_log.zig");
const transactions_mod = @import("transactions.zig");
const Transactions = transactions_mod.Transactions;
const wal_mod = @import("wal.zig");

/// Replays the log of the pool from the last checkpoint. Returns the number of changes. It can
/// stop anywhere and start again.
pub fn replay(gpa: Allocator, pool: *BufferPool, transactions: *Transactions) (heap_mod.Error || transactions_mod.Error)!u64 {
    const wal = pool.wal.?;
    var reader: wal_mod.Reader = try .init(gpa, wal.files, wal.system_id, wal.segment_size, wal.redo.load(.acquire));
    defer reader.deinit();

    // A table that is dropped later in the log may have lost its files already.
    var missing: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer missing.deinit(gpa);

    var count: u64 = 0;
    while (try reader.next()) |record| {
        switch (record.resource) {
            .wal => continue,
            .relation => {
                const change = std.enums.fromInt(heap_mod.FileChange, record.kind) orelse return error.Corrupt;
                const payload = record.payload;
                if (payload.len != @as(usize, if (change == .truncate) 8 else 4)) return error.Corrupt;
                const id = std.mem.readInt(u32, payload[0..4], .little);
                const heap: Heap = .init(pool, id);
                if (change == .truncate) {
                    heap.redoTruncate(std.mem.readInt(u32, payload[4..8], .little)) catch |err| {
                        if (err != error.NotFound) return err;
                        try missing.put(gpa, id, {});
                    };
                } else {
                    try heap.redoFiles(change);
                    _ = missing.remove(id);
                }
            },
            .transaction => try transactions.redo(record.kind, record.payload),
            .heap => {
                const change = try page_log.Change.decode(record.payload);
                Heap.redo(pool, change, record.kind, record.end) catch |err| {
                    if (err != error.NotFound) return err;
                    try missing.put(gpa, change.id.relation.id, {});
                };
            },
            _ => return error.Corrupt,
        }
        count += 1;
    }
    if (missing.count() > 0) return error.NotFound;
    transactions.endRecovery();
    return count;
}

const testing = std.testing;
const bootstrap_xid = transactions_mod.bootstrap_xid;
const Catalog = @import("catalog.zig").Shared;
const Header = @import("tuple.zig").Header;
const Interrupt = @import("interrupt.zig").Interrupt;
const LocalPageStore = @import("page_store.zig").LocalPageStore;
const Locks = @import("locks.zig").Locks;
const Page = @import("page.zig").Page;
const page_mod = @import("page.zig");
const PageStore = @import("page_store.zig").PageStore;
const Sim = @import("sim.zig").Sim;
const Transaction = @import("transaction.zig").Transaction;
const TupleId = @import("tuple.zig").TupleId;
const Wal = wal_mod.Wal;

const test_options: wal_mod.Options = .{ .segment_size = 50_000, .buffer_size = 2 * wal_mod.max_record_len };

/// Changes rows of a few tables until the machine stops. Returns the redo position.
fn work(sim: *Sim, pool: *BufferPool) page_mod.Lsn {
    const random = sim.random();
    var ids: [3]std.ArrayList(TupleId) = @splat(.empty);
    defer for (&ids) |*list| list.deinit(testing.allocator);
    // Only marks need these. Their log is not what is tested here.
    var transactions: Transactions = .init(testing.io, testing.allocator, null);
    defer transactions.deinit();
    var locks: Locks = .init(testing.io, testing.allocator);
    defer locks.deinit();
    var catalog: Catalog = .init(testing.allocator, pool);
    defer catalog.deinit();
    var interrupt: Interrupt = .{ .io = testing.io };
    var tx: Transaction = undefined;
    tx.init(testing.allocator, &catalog, &transactions, &locks, &interrupt, 1);
    defer tx.deinit();
    var redo: page_mod.Lsn = 0;
    while (true) step(random, pool, &tx, &ids, &redo) catch return redo;
}

fn step(random: std.Random, pool: *BufferPool, tx: *Transaction, ids: *[3]std.ArrayList(TupleId), redo: *page_mod.Lsn) !void {
    const table = random.uintLessThan(u32, ids.len);
    const heap: Heap = .init(pool, table + 1);
    const list = &ids[table];
    var bytes: [3000]u8 = undefined;
    const tuple = bytes[0..random.intRangeAtMost(usize, Header.len, if (random.uintLessThan(u8, 10) == 0) bytes.len else 200)];
    random.bytes(tuple);
    (Header{ .xmin = bootstrap_xid, .attribute_count = 0 }).encode(tuple[0..Header.len]);
    switch (random.uintLessThan(u8, 100)) {
        0...59 => try list.append(testing.allocator, try heap.insert(tuple)),
        60...74 => if (list.items.len > 0) {
            const old = list.swapRemove(random.uintLessThan(usize, list.items.len));
            const xid = try tx.transactions.start();
            try testing.expectEqual(null, try heap.mark(tx, xid, old, null, .for_update));
            try tx.transactions.commit(&.{xid});
        },
        75...77 => {
            _ = try heap.vacuum(tx.transactions);
            _ = try heap.truncate();
        },
        78...92 => if (list.items.len > 0) {
            _ = try heap.delete(list.swapRemove(random.uintLessThan(usize, list.items.len)));
        },
        93 => {
            try heap.drop();
            try heap.create();
            list.clearRetainingCapacity();
        },
        94 => {
            const start = (try pool.beginCheckpoint()).start;
            try pool.flush();
            try pool.wal.?.flush(pool.wal.?.end());
            redo.* = start;
        },
        else => try pool.wal.?.flush(pool.wal.?.end()),
    }
}

/// All pages of the test tables, without the bytes that mean nothing.
fn snapshot(arena: Allocator, store: PageStore) ![]const Page {
    var pages: std.ArrayList(Page) = .empty;
    for (1..4) |id| {
        const blocks = store.blockCount(.{ .id = @intCast(id) }) catch |err| {
            // The crash came between `drop` and `create`.
            if (err == error.NotFound) continue;
            return err;
        };
        for (0..blocks) |block| {
            const page = try pages.addOne(arena);
            try store.read(.{ .relation = .{ .id = @intCast(id) }, .block = @intCast(block) }, page);
            const hole = page.hole();
            @memset(page.bytes[hole.start..hole.end], 0);
            page.seal(0);
        }
    }
    return pages.items;
}

test "no page is stored before its log, and replaying twice gives the same pages" {
    for (0..150) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var sim: Sim = .init(testing.allocator, seed);
        defer sim.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const files = sim.files();

        var redo: page_mod.Lsn = 0;
        {
            var wal: Wal = try .create(testing.allocator, testing.io, files, 7, test_options);
            defer wal.deinit();
            var store: LocalPageStore = try .initWithSegments(testing.allocator, testing.io, files, 5);
            defer store.deinit();
            var pool: BufferPool = try .init(testing.allocator, testing.io, store.store(), 6);
            defer pool.deinit();
            pool.wal = &wal;
            for (1..4) |id| try Heap.init(&pool, @intCast(id)).create();
            try pool.flush();
            try wal.flush(wal.end());
            sim.crash_after = sim.random().uintLessThan(u64, 400);
            redo = work(&sim, &pool);
        }
        try sim.crash();

        var results: [2][]const Page = undefined;
        for (&results, 0..) |*result, round| {
            var wal = (try Wal.open(testing.allocator, testing.io, files, 7, redo, test_options)).?;
            defer wal.deinit();
            var store: LocalPageStore = try .initWithSegments(testing.allocator, testing.io, files, 5);
            defer store.deinit();
            if (round == 0) try expectLogged(store.store(), wal.end());
            var pool: BufferPool = try .init(testing.allocator, testing.io, store.store(), 6);
            defer pool.deinit();
            pool.wal = &wal;
            var transactions: Transactions = .init(sim.io(), testing.allocator, null);
            defer transactions.deinit();
            _ = try replay(testing.allocator, &pool, &transactions);
            try pool.flush();
            result.* = try snapshot(arena.allocator(), store.store());
        }
        try testing.expectEqual(results[0].len, results[1].len);
        for (results[0], results[1]) |*a, *b| try testing.expectEqualSlices(u8, &a.bytes, &b.bytes);
    }
}

/// Checks that the log covers every whole page in storage.
fn expectLogged(store: PageStore, end: page_mod.Lsn) !void {
    for (1..4) |id| {
        const blocks = store.blockCount(.{ .id = @intCast(id) }) catch |err| {
            if (err == error.NotFound) continue;
            return err;
        };
        for (0..blocks) |block| {
            var page: Page = undefined;
            store.read(.{ .relation = .{ .id = @intCast(id) }, .block = @intCast(block) }, &page) catch |err| {
                // Torn, or behind a segment whose name was lost.
                if (err == error.Corrupt or err == error.NotFound) continue;
                return err;
            };
            try testing.expect(page.lsn() <= end);
        }
    }
}
