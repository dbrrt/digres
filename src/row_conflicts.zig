//! What a statement does about rows that other transactions change or lock.
//!
//! In read committed, it waits for them and goes on with the newest version of a row, if that
//! still fits the query. In repeatable read, it can't go on.

const std = @import("std");
const catalog = @import("catalog.zig");
const LockMode = @import("locks.zig").Mode;
const max_item_len = @import("page.zig").max_item_len;
const SqlError = @import("diag.zig").Error;
const TupleId = @import("tuple.zig").TupleId;
const value = @import("value.zig");
const WaitPolicy = @import("ast.zig").WaitPolicy;

/// Waits until this transaction can change a row, and returns the version to change. It is null
/// if there is none any more. Somebody else may still be faster, so the change has to check again.
pub fn settle(rt: *value.Runtime, relation: *const catalog.Relation, id: TupleId) SqlError!?TupleId {
    return follow(rt, relation, id, null, .block);
}

/// Locks a row until the end of the transaction, and returns the version that is locked. It is
/// null if there is none any more, or if the row is skipped.
pub fn lock(rt: *value.Runtime, relation: *const catalog.Relation, id: TupleId, mode: LockMode, wait: WaitPolicy) SqlError!?TupleId {
    return follow(rt, relation, id, mode, wait);
}

fn follow(rt: *value.Runtime, relation: *const catalog.Relation, first: TupleId, mode: ?LockMode, wait: WaitPolicy) SqlError!?TupleId {
    const tx = rt.catalog.tx;
    const diag = rt.diag;
    var id = first;
    var is_locked = mode == null;
    while (true) {
        try rt.interrupt.check(diag);
        const obstacle = (relation.heap.obstacle(tx, id) catch |err| return catalog.storageFailure(diag, err)) orelse {
            if (is_locked) return id;
            if (!try lockRow(rt, relation, id, mode.?, wait)) return null;
            is_locked = true;
            // Somebody may have changed the row just before.
            continue;
        };
        switch (obstacle) {
            .missing, .own => return null,
            .locked => unreachable,
            .active => |xid| switch (wait) {
                .block => try tx.locks.waitForTransaction(&tx.owner, diag, xid),
                .skip_locked => return null,
                .nowait => return notAvailable(rt, relation),
            },
            .deleted => {
                if (tx.keeps_snapshot) return diag.fail(.serialization_failure, "could not serialize access due to concurrent delete", .{});
                return null;
            },
            .updated => |next| {
                if (tx.keeps_snapshot) return diag.fail(.serialization_failure, "could not serialize access due to concurrent update", .{});
                id = next;
                is_locked = mode == null;
            },
        }
    }
}

/// Returns false if the row is to be skipped.
pub fn lockRow(rt: *value.Runtime, relation: *const catalog.Relation, id: TupleId, mode: LockMode, wait: WaitPolicy) SqlError!bool {
    const tx = rt.catalog.tx;
    const tag: @import("locks.zig").Tag = .{ .row = .{ .relation = relation.heap.relation.id, .id = id } };
    if (wait == .block) {
        try tx.locks.acquire(&tx.owner, rt.diag, tag, mode);
        return true;
    }
    if (try tx.locks.tryAcquire(&tx.owner, rt.diag, tag, mode)) return true;
    return if (wait == .skip_locked) false else notAvailable(rt, relation);
}

fn notAvailable(rt: *value.Runtime, relation: *const catalog.Relation) SqlError {
    return rt.diag.fail(.lock_not_available, "could not obtain lock on row in relation \"{s}\"", .{relation.class.relname});
}

/// Copies a version that `settle` or `lock` found.
pub fn fetch(rt: *value.Runtime, relation: *const catalog.Relation, id: TupleId, copy: *[max_item_len]u8) SqlError![]const u8 {
    const bytes = relation.heap.fetch(id, copy) catch |err| return catalog.storageFailure(rt.diag, err);
    return bytes orelse catalog.storageFailure(rt.diag, error.Corrupt);
}
