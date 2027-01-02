//! Copy-on-write database branches: O(1) manifest forks sharing immutable layers, WAL, and xact
//! objects across isolated timelines (wave 097).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const format = @import("format.zig");
const Lsn = @import("../page.zig").Lsn;
const manifest_mod = @import("manifest.zig");
const ManifestStore = manifest_mod.ManifestStore;
const pitr = @import("pitr.zig");
const Xid = @import("../transactions.zig").Xid;

pub const Error = pitr.Error || error{
    BranchNotFound,
};

pub const BranchInfo = struct {
    name: []u8,
    epoch: u64,
    generation: u64,
    checkpoint_lsn: Lsn,
    wal_end_lsn: Lsn,
    next_xid: Xid,
    layer_count: usize,
    wal_object_count: usize,

    pub fn deinit(info: *BranchInfo, gpa: Allocator) void {
        gpa.free(info.name);
        info.* = undefined;
    }
};

pub fn freeBranchList(gpa: Allocator, list: []BranchInfo) void {
    for (list) |*item| item.deinit(gpa);
    gpa.free(list);
}

pub const CreateOptions = struct {
    /// Source branch to fork from (`null` = `main`).
    from_branch: ?[]const u8 = null,
    /// Optional historical timestamp or LSN to fork at (`null` = live head).
    at: ?pitr.Target = null,
    /// Record an initial PITR history snapshot on the new branch.
    record_history: bool = false,
};

fn infoFromManifest(gpa: Allocator, display_name: []const u8, m: format.Manifest) Allocator.Error!BranchInfo {
    return .{
        .name = try gpa.dupe(u8, display_name),
        .epoch = m.epoch,
        .generation = m.generation,
        .checkpoint_lsn = m.checkpoint_lsn,
        .wal_end_lsn = m.wal_end_lsn,
        .next_xid = m.next_xid,
        .layer_count = m.layers.len,
        .wal_object_count = m.wal_objects.len,
    };
}

/// Forks a new copy-on-write branch `branches/<name>/manifest` in O(1) without copying layers or
/// fencing the active writer on the source branch.
pub fn createBranch(
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    name: []const u8,
    options: CreateOptions,
) Error!BranchInfo {
    if (!format.isValidBranchName(name)) return error.InvalidBranchName;
    if (options.from_branch) |src| if (!format.isValidBranchName(src)) return error.InvalidBranchName;

    if (options.at) |target| {
        _ = try pitr.restore(gpa, io, blob_store, target, .{
            .source_branch = options.from_branch,
            .destination = .{ .branch = name },
            .record_history = options.record_history,
        });
        return getBranchInfo(gpa, blob_store, name);
    }

    var dst_key_buf: [128]u8 = undefined;
    const dst_key = format.branchManifestKey(&dst_key_buf, name);
    if (blob_store.head(dst_key)) |_| {
        return error.BranchAlreadyExists;
    } else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }

    var forked = try ManifestStore.readOnlyBranch(gpa, blob_store, options.from_branch);
    defer forked.deinit(gpa);

    forked.epoch = try ManifestStore.reserveBucketEpoch(
        gpa,
        blob_store,
        forked.system_id,
        forked.epoch + 1,
        true,
    );
    forked.generation = 1;

    const encoded = try forked.encode(gpa);
    defer gpa.free(encoded);

    _ = blob_store.put(dst_key, encoded, .absent) catch |err| switch (err) {
        error.PreconditionFailed => return error.BranchAlreadyExists,
        else => return err,
    };

    if (options.record_history) {
        try ManifestStore.writeHistorySnapshot(gpa, io, blob_store, name, forked);
    }

    return try infoFromManifest(gpa, name, forked);
}

/// Reads metadata for `branch` (`null` = `main`).
pub fn getBranchInfo(
    gpa: Allocator,
    blob_store: BlobStore,
    branch: ?[]const u8,
) Error!BranchInfo {
    if (branch) |b| if (!format.isValidBranchName(b)) return error.InvalidBranchName;
    var m = ManifestStore.readOnlyBranch(gpa, blob_store, branch) catch |err| switch (err) {
        error.NotInitialized => return if (branch != null) error.BranchNotFound else error.NotInitialized,
        else => return err,
    };
    defer m.deinit(gpa);
    return try infoFromManifest(gpa, branch orelse "main", m);
}

/// Lists all named branches (`branches/<name>/manifest`), sorted alphabetically.
pub fn listBranches(gpa: Allocator, blob_store: BlobStore) Error![]BranchInfo {
    const listed = try blob_store.list(gpa, "branches/");
    defer BlobStore.freeList(gpa, listed);

    var out: std.ArrayList(BranchInfo) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(gpa);
        out.deinit(gpa);
    }

    for (listed) |item| {
        const bname = format.parseBranchManifestKey(item.key) orelse continue;
        var m = ManifestStore.readOnlyBranch(gpa, blob_store, bname) catch |err| switch (err) {
            error.NotInitialized => continue,
            else => return err,
        };
        defer m.deinit(gpa);
        try out.append(gpa, try infoFromManifest(gpa, bname, m));
    }

    std.mem.sort(BranchInfo, out.items, {}, struct {
        fn lessThan(_: void, a: BranchInfo, b: BranchInfo) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return out.toOwnedSlice(gpa);
}

/// Deletes a named branch manifest and its branch-local PITR history so subsequent garbage
/// collection can reclaim objects no longer referenced by `main` or any remaining branch.
pub fn deleteBranch(gpa: Allocator, blob_store: BlobStore, name: []const u8) Error!void {
    if (!format.isValidBranchName(name)) return error.InvalidBranchName;

    var key_buf: [128]u8 = undefined;
    const key = format.branchManifestKey(&key_buf, name);
    _ = blob_store.head(key) catch |err| switch (err) {
        error.NotFound => return error.BranchNotFound,
        else => return err,
    };

    var hist_prefix_buf: [128]u8 = undefined;
    const hist_prefix = format.historyPrefix(&hist_prefix_buf, name);
    const hist_items = try blob_store.list(gpa, hist_prefix);
    defer BlobStore.freeList(gpa, hist_items);
    for (hist_items) |item| {
        try blob_store.delete(item.key);
    }

    try blob_store.delete(key);
}

const testing = std.testing;
const Column = @import("../protocol.zig").Column;
const compact = @import("compact.zig");
const Database = @import("../database.zig").Database;
const database_mod = @import("../database.zig");
const Diagnostics = @import("../diag.zig").Diagnostics;
const Interrupt = @import("../interrupt.zig").Interrupt;
const LayerReader = @import("layer.zig").LayerReader;
const MemoryBlobStore = blob_store_mod.MemoryBlobStore;
const page_size = @import("../page.zig").size;
const parser = @import("../parser.zig");
const Report = @import("../diag.zig").Report;
const Sim = @import("../sim.zig").Sim;
const statement = @import("../statement.zig");
const Transaction = @import("../transaction.zig").Transaction;
const wal_mod = @import("../wal.zig");

const RowCollector = struct {
    arena: Allocator,
    rows: *std.ArrayList([]const u8),

    pub fn rowDescription(_: RowCollector, _: []const Column) !void {}
    pub fn dataRow(c: RowCollector, values: []const ?[]const u8) !void {
        var line: std.ArrayList(u8) = .empty;
        for (values, 0..) |v, i| {
            if (i > 0) line.append(c.arena, '|') catch return error.WriteFailed;
            line.appendSlice(c.arena, v orelse "NULL") catch return error.WriteFailed;
        }
        c.rows.append(c.arena, line.toOwnedSlice(c.arena) catch return error.WriteFailed) catch return error.WriteFailed;
    }
    pub fn report(_: RowCollector, _: Report) !void {}
};

fn execSql(io: Io, db: *Database, diag: *Diagnostics, arena: Allocator, sql: []const u8) ![]const []const u8 {
    var interrupt: Interrupt = .{ .io = io };
    var tx: Transaction = undefined;
    tx.init(testing.allocator, &db.catalog, &db.transactions, &db.locks, &interrupt, 1);
    defer tx.deinit();
    errdefer tx.rollback();

    var rows: std.ArrayList([]const u8) = .empty;
    const statements = try parser.parse(diag, arena, sql);
    for (statements) |stmt| {
        var ctx: statement.Context = .{
            .gpa = testing.allocator,
            .rt = .{
                .diag = diag,
                .arena = arena,
                .interrupt = &interrupt,
                .catalog = &tx.catalog,
                .user = "postgres",
                .database = "postgres",
            },
            .tx = &tx,
            .search_path = "public",
        };
        _ = try statement.run(&ctx, RowCollector{ .arena = arena, .rows = &rows }, stmt.kind, sql);
    }
    try tx.commit(diag);
    return rows.items;
}

fn branchDbOptions(bs: BlobStore, branch: ?[]const u8) database_mod.Options {
    return .{
        .cache_size = 16 * page_size,
        .segment_blocks = 4,
        .wal = .{ .segment_size = 32_768, .buffer_size = 2 * wal_mod.max_record_len },
        .s3 = .{
            .blob_store = bs,
            .commit_durability = .remote,
            .disk_cache_size = 0,
            .branch = branch,
            .compaction_threshold = 2,
        },
    };
}

test "wave 097: copy-on-write branches diverge independently while compaction and GC respect all branches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var sim_main: Sim = .init(testing.allocator, 970);
    defer sim_main.deinit();
    var sim_feat: Sim = .init(testing.allocator, 971);
    defer sim_feat.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, sim_main.io());
    defer blobs.deinit();
    const bs = blobs.store();

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    try Database.create(sim_main.io(), testing.allocator, &diag, sim_main.files(), branchDbOptions(bs, null));

    var db_main: Database = undefined;
    try db_main.open(sim_main.io(), testing.allocator, &diag, sim_main.files(), branchDbOptions(bs, null));
    defer db_main.close();

    // Seed shared base rows on `main` and checkpoint into shared immutable base layer(s).
    _ = try execSql(sim_main.io(), &db_main, &diag, arena.allocator(), "create table items (id int, tag text)");
    _ = try execSql(sim_main.io(), &db_main, &diag, arena.allocator(), "insert into items values (1, 'shared-base')");
    try db_main.checkpoint(&diag);

    const layers_before_fork = try bs.list(testing.allocator, "layers/");
    defer BlobStore.freeList(testing.allocator, layers_before_fork);
    try testing.expect(layers_before_fork.len >= 1);

    // Fork branch `feature` LIVE while `db_main` is open and active (O(1): zero new layer uploads, no fencing of `db_main`)!
    var feat_info = try createBranch(testing.allocator, sim_main.io(), bs, "feature", .{});
    defer feat_info.deinit(testing.allocator);

    const layers_right_after_fork = try bs.list(testing.allocator, "layers/");
    defer BlobStore.freeList(testing.allocator, layers_right_after_fork);
    try testing.expectEqual(layers_before_fork.len, layers_right_after_fork.len);
    try testing.expect(!db_main.hasFailed());

    // Open `feature` concurrently on a second machine and diverge BOTH `main` and `feature`!
    var db_feat: Database = undefined;
    try db_feat.open(sim_feat.io(), testing.allocator, &diag, sim_feat.files(), branchDbOptions(bs, "feature"));
    var feat_open = true;
    defer if (feat_open) db_feat.close();

    // `main` mutates row 1 -> 'main-updated' and inserts row 2 -> 'main-only', checkpoints twice + compacts & GCs!
    _ = try execSql(sim_main.io(), &db_main, &diag, arena.allocator(), "update items set tag = 'main-updated' where id = 1");
    try db_main.checkpoint(&diag);
    _ = try execSql(sim_main.io(), &db_main, &diag, arena.allocator(), "insert into items values (2, 'main-only')");
    try db_main.checkpoint(&diag);

    // Force full compaction + GC on `main`: `main` no longer needs the pre-fork base layer,
    // BUT `feature` still references it, so GC MUST NOT delete `feature`'s shared layer!
    {
        const l = &db_main.store.layered;
        const comp_res = try compact.compact(testing.allocator, bs, &l.manifest, &l.reader, &l.page_store);
        try testing.expect(comp_res.compacted);
    }

    // `feature` adds its own diverged writes + checkpoints!
    _ = try execSql(sim_feat.io(), &db_feat, &diag, arena.allocator(), "insert into items values (10, 'feature-only')");
    try db_feat.checkpoint(&diag);
    _ = try execSql(sim_feat.io(), &db_feat, &diag, arena.allocator(), "insert into items values (11, 'feature-v2')");
    try db_feat.checkpoint(&diag);
    {
        const lf = &db_feat.store.layered;
        const comp_feat = try compact.compact(testing.allocator, bs, &lf.manifest, &lf.reader, &lf.page_store);
        try testing.expect(comp_feat.compacted);
    }

    // Verify `listBranches` shows `feature`.
    const branches = try listBranches(testing.allocator, bs);
    defer freeBranchList(testing.allocator, branches);
    try testing.expectEqual(@as(usize, 1), branches.len);
    try testing.expectEqualStrings("feature", branches[0].name);

    // Verify `main` sees ONLY `main`'s timeline and `feature` sees ONLY `feature`'s timeline!
    const main_rows = try execSql(sim_main.io(), &db_main, &diag, arena.allocator(), "select id, tag from items order by id");
    try testing.expectEqual(@as(usize, 2), main_rows.len);
    try testing.expectEqualStrings("1|main-updated", main_rows[0]);
    try testing.expectEqualStrings("2|main-only", main_rows[1]);

    const feat_rows = try execSql(sim_feat.io(), &db_feat, &diag, arena.allocator(), "select id, tag from items order by id");
    try testing.expectEqual(@as(usize, 3), feat_rows.len);
    try testing.expectEqualStrings("1|shared-base", feat_rows[0]);
    try testing.expectEqualStrings("10|feature-only", feat_rows[1]);
    try testing.expectEqualStrings("11|feature-v2", feat_rows[2]);

    // Also cold-open `feature` into a third empty directory to prove S3 durability of `feature` after `main`'s GC!
    db_feat.close();
    feat_open = false;
    {
        var sim_feat_cold: Sim = .init(testing.allocator, 972);
        defer sim_feat_cold.deinit();
        var db_feat_cold: Database = undefined;
        try db_feat_cold.open(sim_feat_cold.io(), testing.allocator, &diag, sim_feat_cold.files(), branchDbOptions(bs, "feature"));
        defer db_feat_cold.close();

        const cold_rows = try execSql(sim_feat_cold.io(), &db_feat_cold, &diag, arena.allocator(), "select id, tag from items order by id");
        try testing.expectEqual(@as(usize, 3), cold_rows.len);
        try testing.expectEqualStrings("1|shared-base", cold_rows[0]);
        try testing.expectEqualStrings("10|feature-only", cold_rows[1]);
        try testing.expectEqualStrings("11|feature-v2", cold_rows[2]);
    }

    // Delete `feature` branch and run GC on `main`: `feature`-exclusive layers/WAL/xact objects are now reclaimed!
    try deleteBranch(testing.allocator, bs, "feature");
    const deleted = try compact.collectGarbage(testing.allocator, bs, &db_main.store.layered.manifest, std.math.maxInt(u64));
    try testing.expect(deleted > 0);
}
