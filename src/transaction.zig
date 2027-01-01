//! The transaction of a session. Between transactions, everything here is empty.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Catalog = @import("catalog.zig").Catalog;
const Diagnostics = @import("diag.zig").Diagnostics;
const Interrupt = @import("interrupt.zig").Interrupt;
const Locks = @import("locks.zig").Locks;
const LockMode = @import("locks.zig").Mode;
const LockTag = @import("locks.zig").Tag;
const Owner = @import("locks.zig").Owner;
const Relation = @import("catalog.zig").Relation;
const SharedCatalog = @import("catalog.zig").Shared;
const Snapshot = @import("transactions.zig").Snapshot;
const SqlError = @import("diag.zig").Error;
const storageFailure = @import("catalog.zig").storageFailure;
const Transactions = @import("transactions.zig").Transactions;
const Xid = @import("transactions.zig").Xid;

/// Must not move.
pub const Transaction = struct {
    gpa: Allocator,
    transactions: *Transactions,
    locks: *Locks,
    owner: Owner,
    /// The tables as this transaction has them.
    catalog: Catalog,
    /// Repeatable read: all statements see what the first one saw.
    keeps_snapshot: bool = false,
    snapshot: Snapshot,
    has_kept_snapshot: bool = false,
    /// Counts statements.
    command: u32 = 0,
    /// Ids that were not rolled back, in order. A savepoint gets its own for its first change.
    own: std.ArrayList(Xid) = .empty,
    /// For each savepoint, how many ids there were before it.
    savepoints: std.ArrayList(usize) = .empty,

    pub fn init(
        t: *Transaction,
        gpa: Allocator,
        catalog: *SharedCatalog,
        transactions: *Transactions,
        locks: *Locks,
        interrupt: *Interrupt,
        session_id: i32,
    ) void {
        t.* = .{
            .gpa = gpa,
            .transactions = transactions,
            .locks = locks,
            .owner = .{ .id = session_id, .interrupt = interrupt },
            .catalog = .{ .shared = catalog, .tx = t },
            .snapshot = transactions.emptySnapshot(&t.own),
        };
    }

    /// Rolls back what is left.
    pub fn deinit(t: *Transaction) void {
        t.rollback();
        t.catalog.deinit();
        t.snapshot.active.deinit(t.gpa);
        t.own.deinit(t.gpa);
        t.savepoints.deinit(t.gpa);
        t.* = undefined;
    }

    // Statements

    /// Until the statement ends, relations and types that it finds stay in memory.
    pub fn startStatement(t: *Transaction, diag: *Diagnostics) SqlError!void {
        if (!t.has_kept_snapshot) t.transactions.take(&t.snapshot) catch return diag.outOfMemory();
        t.snapshot.command = t.command;
    }

    /// Called once the statement has its tables. What was committed while it waited for them is
    /// visible.
    pub fn refreshSnapshot(t: *Transaction, diag: *Diagnostics) SqlError!void {
        if (t.has_kept_snapshot) return;
        t.transactions.take(&t.snapshot) catch return diag.outOfMemory();
        t.has_kept_snapshot = t.keeps_snapshot;
    }

    /// Called after a statement that did not fail.
    pub fn endStatement(t: *Transaction) void {
        t.command += 1;
        if (!t.has_kept_snapshot) t.transactions.release(&t.snapshot);
    }

    /// The id for changes.
    pub fn xid(t: *Transaction, diag: *Diagnostics) SqlError!Xid {
        const count_before = t.savepoints.getLastOrNull() orelse 0;
        if (t.own.items.len > count_before) return t.own.items[t.own.items.len - 1];
        t.own.ensureUnusedCapacity(t.gpa, 1) catch return diag.outOfMemory();
        const new = t.transactions.start() catch |err| return storageFailure(diag, err);
        t.own.appendAssumeCapacity(new);
        // Others wait for this lock. They can't know the id yet.
        try t.locks.acquire(&t.owner, diag, .{ .transaction = new }, .exclusive);
        return new;
    }

    /// Finds a table and locks it until the end of the transaction. Fails if it would have to wait
    /// but must not.
    pub fn openRelation(t: *Transaction, diag: *Diagnostics, namespace: u32, name: []const u8, mode: LockMode, waits: bool) SqlError!?*Relation {
        while (true) {
            const relation = t.catalog.findRelation(namespace, name) orelse return null;
            const tag: LockTag = .{ .relation = relation.class.oid };
            if (waits) {
                try t.locks.acquire(&t.owner, diag, tag, mode);
            } else if (!try t.locks.tryAcquire(&t.owner, diag, tag, mode)) {
                return diag.fail(.lock_not_available, "could not obtain lock on relation \"{s}\"", .{name});
            }
            // It may have been dropped meanwhile.
            if (t.catalog.findRelation(namespace, name) == relation) return relation;
        }
    }

    /// Keeps others from creating something with this name until the end of the transaction.
    pub fn lockName(t: *Transaction, diag: *Diagnostics, namespace: u32, name: []const u8) SqlError!void {
        const hash = std.hash.Wyhash.hash(0, name);
        try t.locks.acquire(&t.owner, diag, .{ .name = .{ .namespace = namespace, .hash = hash } }, .exclusive);
    }

    // Savepoints

    pub fn level(t: *const Transaction) u32 {
        return @intCast(t.savepoints.items.len);
    }

    pub fn savepoint(t: *Transaction, diag: *Diagnostics) SqlError!void {
        t.savepoints.append(t.gpa, t.own.items.len) catch return diag.outOfMemory();
        t.owner.level = t.level();
    }

    /// What happened since this many savepoints becomes part of what was before the next one.
    pub fn releaseTo(t: *Transaction, count: u32) void {
        t.savepoints.shrinkRetainingCapacity(count);
        t.owner.level = count;
        t.locks.lowerLevel(&t.owner, count);
        t.catalog.lowerLevel(count);
    }

    /// Takes back what happened at this level and above. The savepoint stays.
    pub fn rollbackLevel(t: *Transaction, from: u32) void {
        const count = t.savepoints.items[from - 1];
        t.transactions.abort(t.own.items[count..]);
        t.own.shrinkRetainingCapacity(count);
        t.savepoints.shrinkRetainingCapacity(from);
        t.owner.level = from;
        t.catalog.rollback(from);
        t.locks.releaseFrom(&t.owner, from);
        if (!t.has_kept_snapshot) t.transactions.release(&t.snapshot);
    }

    // The end

    /// Everything is durable and visible on return. After an error, it was rolled back.
    pub fn commit(t: *Transaction, diag: *Diagnostics) SqlError!void {
        if (t.own.items.len > 0) t.transactions.commit(t.own.items) catch |err| {
            t.rollback();
            return storageFailure(diag, err);
        };
        t.catalog.commit();
        t.end();
    }

    pub fn rollback(t: *Transaction) void {
        if (t.own.items.len > 0) t.transactions.abort(t.own.items);
        t.catalog.rollback(0);
        t.end();
    }

    fn end(t: *Transaction) void {
        t.transactions.release(&t.snapshot);
        t.own.clearRetainingCapacity();
        t.savepoints.clearRetainingCapacity();
        t.has_kept_snapshot = false;
        t.keeps_snapshot = false;
        t.command = 0;
        t.owner.level = 0;
        // This is last: those who wait find everything done.
        t.locks.releaseAll(&t.owner);
    }
};
