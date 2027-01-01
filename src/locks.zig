//! Locks that transactions hold until they end: on tables, rows, names, and on each other.
//!
//! A transaction holds an exclusive lock on each of its own ids, so others wait for its end by
//! asking for a shared one. Who waits too long looks for a cycle, and fails if it is part of one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Diagnostics = @import("diag.zig").Diagnostics;
const Interrupt = @import("interrupt.zig").Interrupt;
const SqlError = @import("diag.zig").Error;
const TupleId = @import("tuple.zig").TupleId;
const Xid = @import("transactions.zig").Xid;

pub const Tag = union(enum) {
    relation: u32,
    row: struct { relation: u32, id: TupleId },
    transaction: Xid,
    /// Of something that may not exist yet. A hash of the name will do.
    name: struct { namespace: u32, hash: u64 },

    /// As PostgreSQL has it in messages. There is one database, with the number 5.
    pub fn format(tag: Tag, w: *Io.Writer) Io.Writer.Error!void {
        switch (tag) {
            .relation => |id| try w.print("relation {d} of database 5", .{id}),
            .row => |row| try w.print("tuple ({d},{d}) of relation {d} of database 5", .{ row.id.block, row.id.slot + 1, row.relation }),
            .transaction => |xid| try w.print("transaction {d}", .{xid}),
            .name => |name| try w.print("object name {x} of schema {d}", .{ name.hash, name.namespace }),
        }
    }
};

pub const Mode = enum(u4) {
    // Of tables and everything else but rows
    access_share,
    row_share,
    row_exclusive,
    share_update_exclusive,
    share,
    share_row_exclusive,
    exclusive,
    access_exclusive,
    // Of rows
    for_key_share,
    for_share,
    for_no_key_update,
    for_update,

    const Mask = u16;

    fn bit(mode: Mode) Mask {
        return @as(Mask, 1) << @intFromEnum(mode);
    }

    fn mask(modes: []const Mode) Mask {
        var result: Mask = 0;
        for (modes) |mode| result |= mode.bit();
        return result;
    }

    /// The modes that another transaction can't hold at the same time.
    fn conflicts(mode: Mode) Mask {
        return switch (mode) {
            .access_share => mask(&.{.access_exclusive}),
            .row_share => mask(&.{ .exclusive, .access_exclusive }),
            .row_exclusive => mask(&.{ .share, .share_row_exclusive, .exclusive, .access_exclusive }),
            .share_update_exclusive => mask(&.{ .share_update_exclusive, .share, .share_row_exclusive, .exclusive, .access_exclusive }),
            .share => mask(&.{ .row_exclusive, .share_update_exclusive, .share_row_exclusive, .exclusive, .access_exclusive }),
            .share_row_exclusive => mask(&.{ .row_exclusive, .share_update_exclusive, .share, .share_row_exclusive, .exclusive, .access_exclusive }),
            .exclusive => mask(&.{ .row_share, .row_exclusive, .share_update_exclusive, .share, .share_row_exclusive, .exclusive, .access_exclusive }),
            .access_exclusive => mask(&.{ .access_share, .row_share, .row_exclusive, .share_update_exclusive, .share, .share_row_exclusive, .exclusive, .access_exclusive }),
            .for_key_share => mask(&.{.for_update}),
            .for_share => mask(&.{ .for_no_key_update, .for_update }),
            .for_no_key_update => mask(&.{ .for_share, .for_no_key_update, .for_update }),
            .for_update => mask(&.{ .for_key_share, .for_share, .for_no_key_update, .for_update }),
        };
    }

    pub fn conflictsWith(a: Mode, b: Mode) bool {
        return a.conflicts() & b.bit() != 0;
    }

    fn lockName(mode: Mode) []const u8 {
        return switch (mode) {
            .access_share => "AccessShareLock",
            .row_share, .for_key_share => "RowShareLock",
            .row_exclusive => "RowExclusiveLock",
            .share_update_exclusive => "ShareUpdateExclusiveLock",
            .share, .for_share => "ShareLock",
            .share_row_exclusive => "ShareRowExclusiveLock",
            .exclusive, .for_no_key_update => "ExclusiveLock",
            .access_exclusive, .for_update => "AccessExclusiveLock",
        };
    }
};

/// Who holds locks: a session with its running transaction.
pub const Owner = struct {
    /// For messages.
    id: i32,
    interrupt: *Interrupt,
    /// 0 stands for no limit.
    lock_timeout_ms: i64 = 0,
    deadlock_timeout_ms: i64 = 1000,
    /// The number of savepoints around what is locked now.
    level: u32 = 0,
    // The rest belongs to the manager.
    held: std.ArrayList(Held) = .empty,
    waiter: ?*Waiter = null,

    const Held = struct { tag: Tag, mode: Mode, level: u32 };
};

const Waiter = struct {
    owner: *Owner,
    tag: Tag,
    mode: Mode,
    is_granted: std.atomic.Value(bool) = .init(false),
};

const Lock = struct {
    holders: std.ArrayList(Holder) = .empty,
    /// In the order in which they get the lock, unless a later one is in nobody's way.
    queue: std.ArrayList(*Waiter) = .empty,

    const Holder = struct { owner: *Owner, modes: Mode.Mask };

    fn heldBy(lock: *const Lock, owner: *const Owner) Mode.Mask {
        for (lock.holders.items) |holder| if (holder.owner == owner) return holder.modes;
        return 0;
    }

    fn isHeldAgainst(lock: *const Lock, owner: *const Owner, mode: Mode) bool {
        for (lock.holders.items) |holder| {
            if (holder.owner != owner and holder.modes & mode.conflicts() != 0) return true;
        }
        return false;
    }

    fn isAwaitedAgainst(queue: []const *Waiter, mode: Mode) bool {
        for (queue) |waiter| if (waiter.mode.conflictsWith(mode)) return true;
        return false;
    }

    /// There is room for it.
    fn hold(lock: *Lock, owner: *Owner, tag: Tag, mode: Mode, level: u32) void {
        owner.held.appendAssumeCapacity(.{ .tag = tag, .mode = mode, .level = level });
        for (lock.holders.items) |*holder| if (holder.owner == owner) {
            holder.modes |= mode.bit();
            return;
        };
        lock.holders.appendAssumeCapacity(.{ .owner = owner, .modes = mode.bit() });
    }
};

pub const Locks = struct {
    io: Io,
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    all: std.AutoHashMapUnmanaged(Tag, Lock) = .empty,
    /// How many of them are for rows.
    row_count: std.atomic.Value(usize) = .init(0),

    pub fn init(io: Io, gpa: Allocator) Locks {
        return .{ .io = io, .gpa = gpa };
    }

    /// Nobody may hold anything.
    pub fn deinit(m: *Locks) void {
        std.debug.assert(m.all.count() == 0);
        m.all.deinit(m.gpa);
        m.* = undefined;
    }

    /// Returns false if others are in the way.
    pub fn tryAcquire(m: *Locks, owner: *Owner, diag: *Diagnostics, tag: Tag, mode: Mode) SqlError!bool {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.acquireNow(owner, tag, mode) catch return diag.outOfMemory();
    }

    /// Waits until the lock is free.
    pub fn acquire(m: *Locks, owner: *Owner, diag: *Diagnostics, tag: Tag, mode: Mode) SqlError!void {
        var waiter: Waiter = .{ .owner = owner, .tag = tag, .mode = mode };
        {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            if (m.acquireNow(owner, tag, mode) catch return diag.outOfMemory()) return;
            m.enqueue(&waiter) catch return diag.outOfMemory();
        }
        errdefer m.giveUp(&waiter);

        const deadlock_ms = owner.deadlock_timeout_ms;
        const limit_ms = owner.lock_timeout_ms;
        const checks_deadlock = limit_ms == 0 or deadlock_ms < limit_ms;
        const start: Io.Clock.Timestamp = .now(m.io, .awake);
        if (checks_deadlock) {
            if (try owner.interrupt.waitFor(diag, &waiter.is_granted, after(start, deadlock_ms))) return;
            try m.checkDeadlock(&waiter, diag);
        }
        const end = if (limit_ms == 0) null else after(start, limit_ms);
        if (!try owner.interrupt.waitFor(diag, &waiter.is_granted, end)) {
            return diag.fail(.lock_not_available, "canceling statement due to lock timeout", .{});
        }
    }

    fn after(start: Io.Clock.Timestamp, ms: i64) Io.Clock.Timestamp {
        return start.addDuration(.{ .raw = .fromMilliseconds(ms), .clock = .awake });
    }

    /// Waits for the end of a transaction, or of one of its savepoints.
    pub fn waitForTransaction(m: *Locks, owner: *Owner, diag: *Diagnostics, xid: Xid) SqlError!void {
        try m.acquire(owner, diag, .{ .transaction = xid }, .share);
        m.releaseOne(owner, .{ .transaction = xid }, .share);
    }

    /// Whether a change of this row has to wait. The caller keeps the page, so that nobody can
    /// look at the row between this and the change.
    pub fn isRowLocked(m: *Locks, owner: *const Owner, relation: u32, id: TupleId, mode: Mode) bool {
        if (m.row_count.load(.seq_cst) == 0) return false;
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        const lock = m.all.getPtr(.{ .row = .{ .relation = relation, .id = id } }) orelse return false;
        return lock.isHeldAgainst(owner, mode);
    }

    /// Locks of others that a change did not have to wait for also cover the new version.
    pub fn copyRowLocks(m: *Locks, relation: u32, old: TupleId, new: TupleId) Allocator.Error!void {
        if (m.row_count.load(.seq_cst) == 0) return;
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        const old_tag: Tag = .{ .row = .{ .relation = relation, .id = old } };
        const new_tag: Tag = .{ .row = .{ .relation = relation, .id = new } };
        const count = if (m.all.getPtr(old_tag)) |lock| lock.holders.items.len else return;
        for (0..count) |i| {
            const owner = m.all.getPtr(old_tag).?.holders.items[i].owner;
            // The list grows meanwhile.
            for (0..owner.held.items.len) |k| {
                const held = owner.held.items[k];
                if (!std.meta.eql(held.tag, old_tag)) continue;
                const lock = try m.prepare(owner, new_tag);
                if (lock.heldBy(owner) & held.mode.bit() == 0) lock.hold(owner, new_tag, held.mode, held.level);
            }
        }
    }

    pub fn releaseAll(m: *Locks, owner: *Owner) void {
        m.releaseFrom(owner, 0);
        owner.held.clearAndFree(m.gpa);
    }

    /// Releases what was locked at this level or a higher one.
    pub fn releaseFrom(m: *Locks, owner: *Owner, level: u32) void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        var kept: usize = 0;
        for (owner.held.items) |held| {
            if (held.level < level) {
                owner.held.items[kept] = held;
                kept += 1;
            } else m.drop(owner, held.tag, held.mode);
        }
        owner.held.shrinkRetainingCapacity(kept);
    }

    /// What was locked at a higher level now belongs to this one.
    pub fn lowerLevel(m: *Locks, owner: *Owner, level: u32) void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        for (owner.held.items) |*held| held.level = @min(held.level, level);
    }

    fn releaseOne(m: *Locks, owner: *Owner, tag: Tag, mode: Mode) void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        var i = owner.held.items.len;
        while (i > 0) {
            i -= 1;
            const held = owner.held.items[i];
            if (held.mode != mode or !std.meta.eql(held.tag, tag)) continue;
            _ = owner.held.orderedRemove(i);
            m.drop(owner, tag, mode);
            return;
        }
    }

    // The rest is called with the mutex.

    /// Finds or adds a lock with room for another holder.
    fn prepare(m: *Locks, owner: *Owner, tag: Tag) Allocator.Error!*Lock {
        try owner.held.ensureUnusedCapacity(m.gpa, 1);
        const entry = try m.all.getOrPut(m.gpa, tag);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{};
            if (tag == .row) _ = m.row_count.fetchAdd(1, .seq_cst);
        }
        errdefer m.removeIfUnused(tag);
        const lock = entry.value_ptr;
        // Those who wait can't be refused later.
        try lock.holders.ensureUnusedCapacity(m.gpa, lock.queue.items.len + 1);
        return lock;
    }

    fn acquireNow(m: *Locks, owner: *Owner, tag: Tag, mode: Mode) Allocator.Error!bool {
        const lock = try m.prepare(owner, tag);
        const held = lock.heldBy(owner);
        if (held & mode.bit() != 0) return true;
        if (lock.isHeldAgainst(owner, mode)) return false;
        // Who has the lock already goes first: others may be waiting for it to end.
        if (held == 0 and Lock.isAwaitedAgainst(lock.queue.items, mode)) return false;
        lock.hold(owner, tag, mode, owner.level);
        return true;
    }

    fn enqueue(m: *Locks, waiter: *Waiter) Allocator.Error!void {
        // `acquireNow` has just prepared it.
        const lock = m.all.getPtr(waiter.tag).?;
        const held = lock.heldBy(waiter.owner);
        const place = for (lock.queue.items, 0..) |other, i| {
            if (other.mode.conflicts() & held != 0) break i;
        } else lock.queue.items.len;
        try lock.holders.ensureUnusedCapacity(m.gpa, lock.queue.items.len + 1);
        try lock.queue.insert(m.gpa, place, waiter);
        waiter.owner.waiter = waiter;
    }

    /// After a failed wait. The lock may have come just now; then it is released with the others.
    fn giveUp(m: *Locks, waiter: *Waiter) void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        if (waiter.is_granted.load(.acquire)) return;
        const lock = m.all.getPtr(waiter.tag).?;
        _ = lock.queue.orderedRemove(std.mem.indexOfScalar(*Waiter, lock.queue.items, waiter).?);
        waiter.owner.waiter = null;
        m.grantNext(waiter.tag);
    }

    fn drop(m: *Locks, owner: *Owner, tag: Tag, mode: Mode) void {
        const lock = m.all.getPtr(tag).?;
        for (lock.holders.items, 0..) |*holder, i| if (holder.owner == owner) {
            holder.modes &= ~mode.bit();
            if (holder.modes == 0) _ = lock.holders.swapRemove(i);
            break;
        };
        m.grantNext(tag);
    }

    /// Wakes those whose turn it is.
    fn grantNext(m: *Locks, tag: Tag) void {
        const lock = m.all.getPtr(tag).?;
        var i: usize = 0;
        while (i < lock.queue.items.len) {
            const waiter = lock.queue.items[i];
            if (lock.isHeldAgainst(waiter.owner, waiter.mode) or Lock.isAwaitedAgainst(lock.queue.items[0..i], waiter.mode)) {
                i += 1;
                continue;
            }
            _ = lock.queue.orderedRemove(i);
            const owner = waiter.owner;
            lock.hold(owner, tag, waiter.mode, owner.level);
            owner.waiter = null;
            const interrupt = owner.interrupt;
            // From here on, the waiter may be gone.
            waiter.is_granted.store(true, .release);
            interrupt.notify();
        }
        m.removeIfUnused(tag);
    }

    fn removeIfUnused(m: *Locks, tag: Tag) void {
        const lock = m.all.getPtr(tag).?;
        if (lock.holders.items.len > 0 or lock.queue.items.len > 0) return;
        lock.holders.deinit(m.gpa);
        lock.queue.deinit(m.gpa);
        _ = m.all.remove(tag);
        if (tag == .row) _ = m.row_count.fetchSub(1, .seq_cst);
    }

    // Deadlocks

    const Path = std.ArrayList(*Waiter);

    fn checkDeadlock(m: *Locks, waiter: *Waiter, diag: *Diagnostics) SqlError!void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        if (waiter.is_granted.load(.acquire)) return;
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seen: std.AutoHashMapUnmanaged(*const Owner, void) = .empty;
        var path: Path = .empty;
        if (!(m.leadsTo(a, waiter, waiter.owner, &seen, &path) catch return diag.outOfMemory())) return;

        const err = diag.fail(.deadlock_detected, "deadlock detected", .{});
        var detail: Io.Writer.Allocating = .init(a);
        for (path.items, 0..) |w, i| {
            const blocker = path.items[(i + 1) % path.items.len].owner;
            detail.writer.print("{s}Process {d} waits for {s} on {f}; blocked by process {d}.", .{
                if (i > 0) "\n" else "", w.owner.id, w.mode.lockName(), w.tag, blocker.id,
            }) catch return diag.outOfMemory();
        }
        diag.setDetail("{s}", .{detail.written()});
        diag.setHint("See server log for query details.", .{});
        return err;
    }

    /// Whether `waiter` waits for `target`, directly or not. Then `path` has all who wait.
    fn leadsTo(m: *Locks, a: Allocator, waiter: *Waiter, target: *const Owner, seen: *std.AutoHashMapUnmanaged(*const Owner, void), path: *Path) Allocator.Error!bool {
        try path.append(a, waiter);
        const lock = m.all.getPtr(waiter.tag).?;
        for (lock.holders.items) |holder| {
            if (holder.owner == waiter.owner or holder.modes & waiter.mode.conflicts() == 0) continue;
            if (try m.ownerLeadsTo(a, holder.owner, target, seen, path)) return true;
        }
        for (lock.queue.items) |other| {
            if (other == waiter) break;
            if (!other.mode.conflictsWith(waiter.mode)) continue;
            if (try m.ownerLeadsTo(a, other.owner, target, seen, path)) return true;
        }
        _ = path.pop();
        return false;
    }

    fn ownerLeadsTo(m: *Locks, a: Allocator, owner: *Owner, target: *const Owner, seen: *std.AutoHashMapUnmanaged(*const Owner, void), path: *Path) Allocator.Error!bool {
        if (owner == target) return true;
        if ((try seen.getOrPut(a, owner)).found_existing) return false;
        return m.leadsTo(a, owner.waiter orelse return false, target, seen, path);
    }
};

const testing = std.testing;

const TestOwner = struct {
    diag: Diagnostics,
    interrupt: Interrupt,
    owner: Owner,

    fn init(t: *TestOwner, id: i32) void {
        t.diag = .init(testing.allocator);
        t.interrupt = .{ .io = testing.io };
        t.owner = .{ .id = id, .interrupt = &t.interrupt, .deadlock_timeout_ms = 20 };
    }
};

test "modes conflict as in PostgreSQL" {
    // A row for each mode, a column for each held mode.
    const table = [_][]const u8{
        ".......X", "......XX", "....XXXX", "...XXXXX", "..XX.XXX", "..XXXXXX", ".XXXXXXX", "XXXXXXXX",
    };
    const rows = [_][]const u8{ "...X", "..XX", ".XXX", "XXXX" };
    for (std.enums.values(Mode), 0..) |a, i| for (std.enums.values(Mode), 0..) |b, k| {
        if ((i < 8) != (k < 8)) continue;
        const expected = if (i < 8) table[i][k] else rows[i - 8][k - 8];
        try testing.expectEqual(expected == 'X', a.conflictsWith(b));
    };
}

test "locks are shared, refused, queued and released" {
    var m: Locks = .init(testing.io, testing.allocator);
    defer m.deinit();
    var all: [3]TestOwner = undefined;
    for (&all, 1..) |*t, id| t.init(@intCast(id));
    defer for (&all) |*t| t.diag.deinit();
    const a, const b, const c = .{ &all[0], &all[1], &all[2] };
    const tag: Tag = .{ .relation = 1 };

    try testing.expect(try m.tryAcquire(&a.owner, &a.diag, tag, .share));
    try testing.expect(try m.tryAcquire(&a.owner, &a.diag, tag, .share));
    try testing.expect(try m.tryAcquire(&b.owner, &b.diag, tag, .share));
    try testing.expect(!try m.tryAcquire(&b.owner, &b.diag, tag, .row_exclusive));

    b.owner.lock_timeout_ms = 5;
    try testing.expectError(error.SqlError, m.acquire(&b.owner, &b.diag, tag, .row_exclusive));
    try testing.expectEqualStrings("55P03", b.diag.report.?.state.code());

    // `c` waits for both, and keeps new ones out, but not those who have a lock.
    var future = try testing.io.concurrent(Locks.acquire, .{ &m, &c.owner, &c.diag, tag, .access_exclusive });
    while (true) {
        m.mutex.lockUncancelable(testing.io);
        defer m.mutex.unlock(testing.io);
        if (c.owner.waiter != null) break;
    }
    try testing.expect(try m.tryAcquire(&a.owner, &a.diag, tag, .access_share));
    a.owner.level = 1;
    try testing.expect(try m.tryAcquire(&a.owner, &a.diag, tag, .row_share));
    m.releaseAll(&b.owner);
    try testing.expect(!try m.tryAcquire(&b.owner, &b.diag, tag, .access_share));
    m.releaseFrom(&a.owner, 1);
    try testing.expectEqual(2, a.owner.held.items.len);
    m.releaseAll(&a.owner);
    try future.await(testing.io);
    try testing.expect(!try m.tryAcquire(&b.owner, &b.diag, tag, .access_share));
    m.releaseAll(&c.owner);
    try testing.expect(try m.tryAcquire(&b.owner, &b.diag, tag, .access_share));
    m.releaseAll(&b.owner);

    // Locks of rows move along.
    const old: TupleId = .{ .block = 1, .slot = 2 };
    const new: TupleId = .{ .block = 3, .slot = 4 };
    try testing.expect(!m.isRowLocked(&b.owner, 1, old, .for_update));
    try testing.expect(try m.tryAcquire(&a.owner, &a.diag, .{ .row = .{ .relation = 1, .id = old } }, .for_key_share));
    try testing.expect(!m.isRowLocked(&a.owner, 1, old, .for_update));
    try testing.expect(!m.isRowLocked(&b.owner, 1, old, .for_no_key_update));
    try testing.expect(m.isRowLocked(&b.owner, 1, old, .for_update));
    try m.copyRowLocks(1, old, new);
    try testing.expect(m.isRowLocked(&b.owner, 1, new, .for_update));
    m.releaseAll(&a.owner);
    try testing.expectEqual(0, m.row_count.load(.seq_cst));
}

test "one of those in a deadlock fails" {
    var m: Locks = .init(testing.io, testing.allocator);
    defer m.deinit();
    var all: [3]TestOwner = undefined;
    for (&all, 1..) |*t, id| t.init(@intCast(id));
    defer for (&all) |*t| t.diag.deinit();
    for (&all, 1..) |*t, xid| try testing.expect(try m.tryAcquire(&t.owner, &t.diag, .{ .transaction = xid }, .exclusive));

    const Run = struct {
        fn run(locks: *Locks, t: *TestOwner, xid: Xid) SqlError!void {
            defer locks.releaseAll(&t.owner);
            try locks.waitForTransaction(&t.owner, &t.diag, xid);
        }
    };
    var futures: [3]Io.Future(SqlError!void) = undefined;
    for (&all, &futures, 1..) |*t, *future, xid| future.* = try testing.io.concurrent(Run.run, .{ &m, t, xid % 3 + 1 });
    var failed: usize = 0;
    for (&all, &futures) |*t, *future| future.await(testing.io) catch {
        failed += 1;
        try testing.expectEqualStrings("40P01", t.diag.report.?.state.code());
        try testing.expectEqual(3, std.mem.count(u8, t.diag.report.?.detail.?, "waits for ShareLock on transaction"));
    };
    try testing.expectEqual(1, failed);
}
