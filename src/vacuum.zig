//! VACUUM: gives the space of rows that nobody can see any more to new ones.

const TableName = @import("catalog.zig").TableName;
const SqlError = @import("diag.zig").Error;
const storageFailure = @import("catalog.zig").storageFailure;
const value = @import("value.zig");

/// Ends the transaction before each table, so that no table stays locked while others are worked on.
pub fn run(rt: *value.Runtime, tables: []const TableName) SqlError!void {
    const tx = rt.catalog.tx;
    for (tables) |name| {
        try tx.commit(rt.diag);
        try tx.startStatement(rt.diag);
        // Others read and write the table meanwhile, but don't vacuum it.
        const relation = try tx.openRelation(rt.diag, name.namespace, name.name, .share_update_exclusive, true) orelse continue;
        const heap = relation.heap;
        const horizon = tx.transactions.horizon();
        const blocks = heap.pool.store.blockCount(heap.relation) catch |err| return storageFailure(rt.diag, err);
        for (0..blocks) |block| {
            try rt.interrupt.check(rt.diag);
            _ = heap.vacuumPage(tx.transactions, horizon, @intCast(block)) catch |err| return storageFailure(rt.diag, err);
        }
        // Catalogs get rows from sessions that have not locked them.
        if (relation.isCatalog()) continue;
        if (try tx.locks.tryAcquire(&tx.owner, rt.diag, .{ .relation = relation.class.oid }, .access_exclusive)) {
            _ = heap.truncate() catch |err| return storageFailure(rt.diag, err);
        }
    }
}
