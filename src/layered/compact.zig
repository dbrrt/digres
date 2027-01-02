//! Background tiered layer compaction (wave 091) and retention/branch-aware object garbage
//! collection (wave 092).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const format = @import("format.zig");
const layer_mod = @import("layer.zig");
const BuiltLayer = layer_mod.BuiltLayer;
const LayerBuilder = layer_mod.LayerBuilder;
const LayerReader = layer_mod.LayerReader;
const manifest_mod = @import("manifest.zig");
const ManifestStore = manifest_mod.ManifestStore;
const page_mod = @import("../page.zig");
const Lsn = page_mod.Lsn;
const Page = page_mod.Page;
const page_store = @import("../page_store.zig");
const PageId = page_store.PageId;
const Relation = page_store.Relation;
const LayeredPageStore = @import("store.zig").LayeredPageStore;

pub const Error = manifest_mod.Error || blob_store_mod.Error || format.Error;

pub const CompactionPolicy = struct {
    /// Upper bound on committed layer count (bounds read amplification).
    max_layers: u32 = 8,
    /// Size-tiered promotion ratio: include an older layer in a suffix merge when
    /// `older.page_count < size_ratio * suffix_pages`.
    size_ratio: u32 = 4,
    /// Retention window in nanoseconds for PITR history and unreferenced objects (`0` = immediate).
    retention_ns: i64 = 0,
};

pub const GcOptions = struct {
    /// Retention window in nanoseconds (`0` = no history retention window; only live roots are kept).
    retention_ns: i64 = 0,
    /// Optional explicit wall-clock timestamp in nanoseconds (defaults to `Io.Clock.real.now`).
    now_ns: ?i64 = null,
    /// When `retention_ns > 0`, delete history snapshots strictly older than the retention window's
    /// anchor snapshot.
    prune_expired_history: bool = true,
};

pub const CompactionResult = struct {
    compacted: bool,
    start_layer_index: usize = 0,
    layers_removed: usize = 0,
    pages_kept: usize = 0,
    objects_deleted: usize = 0,
};

/// Selects the starting index `start` of a suffix `layers[start..]` to merge so that:
/// 1. Total resulting layers (`start + 1`) is strictly `< policy.max_layers` (or `1` when `max_layers <= 1`),
///    bounding read amplification.
/// 2. Adjacent older layers that are smaller than `policy.size_ratio * suffix_pages` are coalesced
///    into the merge (size-tiered compaction), avoiding repeated rewrites of much larger base layers.
pub fn selectTieredSuffix(layers: []const format.LayerEntry, policy: CompactionPolicy) usize {
    if (layers.len <= 1) return 0;
    if (policy.max_layers <= 2) return 0;

    // Merging `layers[start..]` produces 1 layer, leaving `start + 1` layers total.
    // To end up with at most `policy.max_layers - 1` layers (so the next flush stays <= max_layers),
    // `start` must be at most `policy.max_layers - 2`, and we always merge at least 2 layers.
    var start: usize = @min(layers.len - 2, @as(usize, policy.max_layers - 2));

    var suffix_pages: u64 = 0;
    for (layers[start..]) |l| suffix_pages += l.page_count;

    const ratio: u64 = @max(1, @as(u64, policy.size_ratio));
    while (start > 0) {
        const older_pages: u64 = layers[start - 1].page_count;
        if (older_pages < ratio * @max(1, suffix_pages)) {
            start -= 1;
            suffix_pages += older_pages;
        } else {
            break;
        }
    }
    return start;
}

pub fn compactIfNeeded(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    reader: *LayerReader,
    store: ?*LayeredPageStore,
    min_layers: u32,
) Error!CompactionResult {
    if (manifest.isFenced()) return error.Fenced;
    if (manifest.layerCount() < min_layers) return .{ .compacted = false };
    return try compact(gpa, blob_store, manifest, reader, store);
}

/// Runs tiered background compaction when layer count exceeds `policy.max_layers`, keeping read
/// amplification strictly bounded under `policy.max_layers`.
pub fn compactTieredIfNeeded(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    reader: *LayerReader,
    store: ?*LayeredPageStore,
    policy: CompactionPolicy,
) Error!CompactionResult {
    if (manifest.isFenced()) return error.Fenced;
    const trigger: usize = @max(2, @as(usize, policy.max_layers));
    if (manifest.layerCount() < trigger) return .{ .compacted = false };
    return try compactWithPolicy(gpa, blob_store, manifest, reader, store, policy, false);
}

/// Merges all committed layers in `manifest` into at most one compacted layer containing only
/// surviving live pages, commits via manifest CAS, and deletes unreferenced objects afterwards.
pub fn compact(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    reader: *LayerReader,
    store: ?*LayeredPageStore,
) Error!CompactionResult {
    return compactWithPolicy(gpa, blob_store, manifest, reader, store, .{}, true);
}

pub fn compactWithPolicy(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    reader: *LayerReader,
    store: ?*LayeredPageStore,
    policy: CompactionPolicy,
    force_full: bool,
) Error!CompactionResult {
    if (manifest.isFenced()) return error.Fenced;

    // Ensure any in-memory relation drops/truncations whose sequence numbers were already allocated
    // are published before allocating `compacted_seq`.
    if (store) |s| {
        if (s.hasUnflushedMeta()) {
            s.syncToBucket() catch |err| switch (err) {
                error.Fenced => return error.Fenced,
                error.OutOfMemory => return error.OutOfMemory,
                error.Corrupt, error.UnsupportedVersion => return error.Corrupt,
                else => return error.Unavailable,
            };
        }
    }

    var snap = try manifest.snapshot(gpa);
    defer snap.deinit(gpa);

    if (snap.layers.len == 0) return .{ .compacted = false };

    const start_idx: usize = if (force_full) 0 else selectTieredSuffix(snap.layers, policy);
    const target_layers = snap.layers[start_idx..];
    if (target_layers.len == 0) return .{ .compacted = false };

    var rel_map: std.AutoHashMapUnmanaged(Relation, format.RelationEntry) = .empty;
    defer rel_map.deinit(gpa);
    for (snap.relations) |rel| {
        try rel_map.put(gpa, rel.relation, rel);
    }

    var seen: std.AutoHashMapUnmanaged(PageId, void) = .empty;
    defer seen.deinit(gpa);

    var builder: LayerBuilder = .init(gpa);
    defer builder.deinit();

    var min_lsn: Lsn = std.math.maxInt(Lsn);
    var max_lsn: Lsn = 0;

    var idx = target_layers.len;
    while (idx > 0) {
        idx -= 1;
        const layer = target_layers[idx];
        const entries = try reader.getIndex(layer);
        for (entries) |entry| {
            const rel = rel_map.get(entry.id.relation) orelse continue;
            if (entry.id.block >= rel.blocks) continue;
            if (!LayeredPageStore.layerVisibleForBlock(layer.seq, rel.created_seq, rel.truncations, entry.id.block)) continue;
            if (seen.contains(entry.id)) continue;

            var page: Page = undefined;
            const found = try reader.readPage(layer, entry.id, &page);
            if (!found) return error.Corrupt;

            try builder.put(entry.id, &page);
            try seen.put(gpa, entry.id, {});

            const page_lsn = page.lsn();
            min_lsn = @min(min_lsn, page_lsn);
            max_lsn = @max(max_lsn, page_lsn);
        }
    }
    if (min_lsn == std.math.maxInt(Lsn)) min_lsn = 0;

    const compacted_seq = manifest.allocSeq();
    var built_layer: ?BuiltLayer = null;
    defer if (built_layer) |*b| b.deinit(gpa);

    if (builder.count() > 0) {
        var built = try builder.build(gpa, snap.system_id, snap.epoch, compacted_seq, min_lsn, max_lsn);
        errdefer built.deinit(gpa);

        var key_buf: [48]u8 = undefined;
        const key = format.layerKey(&key_buf, snap.epoch, compacted_seq);
        _ = try blob_store.put(key, built.bytes, .none);
        built_layer = built;
    }

    manifest.commitCompaction(.{
        .next_seq = manifest.peekNextSeq(),
        .replaced_layers = target_layers,
        .compacted_layer = if (built_layer) |b| b.entry else null,
        .prune_wal_before_checkpoint = true,
        // Only prune truncations when merging all the way down to base layer 0.
        .prune_truncations_before_seq = if (start_idx == 0) compacted_seq else null,
    }) catch |err| {
        if (err == error.Fenced) {
            if (store) |s| s.markFenced();
        }
        return err;
    };

    if (store) |s| try s.refreshCommittedLayers();

    const deleted = try collectGarbageWithOptions(gpa, blob_store, manifest, compacted_seq, .{
        .retention_ns = policy.retention_ns,
    });
    return .{
        .compacted = true,
        .start_layer_index = start_idx,
        .layers_removed = target_layers.len,
        .pages_kept = builder.count(),
        .objects_deleted = deleted,
    };
}

const LayerId = struct { epoch: u64, seq: u64 };

const HistoryRecord = struct {
    key: []u8,
    timestamp_ns: i64,
    epoch: u64,
    generation: u64,
    checkpoint_lsn: Lsn,
    wal_end_lsn: Lsn,
    manifest: format.Manifest,

    fn deinit(h: *HistoryRecord, gpa: Allocator) void {
        gpa.free(h.key);
        h.manifest.deinit(gpa);
        h.* = undefined;
    }
};

fn markManifestLive(
    gpa: Allocator,
    m: format.Manifest,
    live_layers: *std.AutoHashMapUnmanaged(LayerId, void),
    live_wal: *std.AutoHashMapUnmanaged(format.WalEntry, void),
    live_xact: *std.AutoHashMapUnmanaged(format.XactEntry, void),
) Allocator.Error!void {
    for (m.layers) |l| try live_layers.put(gpa, .{ .epoch = l.epoch, .seq = l.seq }, {});
    for (m.wal_objects) |w| try live_wal.put(gpa, w, {});
    for (m.xact_objects) |x| try live_xact.put(gpa, x, {});
}

const WalFloor = struct {
    min_lsn: Lsn,
    max_lsn: Lsn,
};

fn collectPrefixHistory(
    gpa: Allocator,
    blob_store: BlobStore,
    prefix: []const u8,
    expected_branch: ?[]const u8,
    cutoff_ns: ?i64,
    prune_expired: bool,
    live_layers: *std.AutoHashMapUnmanaged(LayerId, void),
    live_wal: *std.AutoHashMapUnmanaged(format.WalEntry, void),
    live_xact: *std.AutoHashMapUnmanaged(format.XactEntry, void),
    epoch_wal_floors: *std.AutoHashMapUnmanaged(u64, WalFloor),
    deleted_count: *usize,
) Error!void {
    const items = try blob_store.list(gpa, prefix);
    defer BlobStore.freeList(gpa, items);

    var records: std.ArrayList(HistoryRecord) = .empty;
    defer {
        for (records.items) |*r| r.deinit(gpa);
        records.deinit(gpa);
    }

    for (items) |item| {
        const parsed = format.parseHistoryKey(item.key) orelse continue;
        const branch_matches = if (expected_branch) |eb|
            (parsed.branch != null and std.mem.eql(u8, parsed.branch.?, eb))
        else
            (parsed.branch == null);
        if (!branch_matches) continue;

        const obj = blob_store.get(gpa, item.key) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        defer gpa.free(obj.bytes);

        var snap = try format.HistorySnapshot.decode(gpa, obj.bytes);
        errdefer snap.deinit(gpa);

        const key_copy = try gpa.dupe(u8, item.key);
        errdefer gpa.free(key_copy);

        try records.append(gpa, .{
            .key = key_copy,
            .timestamp_ns = snap.timestamp_ns,
            .epoch = parsed.epoch,
            .generation = parsed.generation,
            .checkpoint_lsn = snap.manifest.checkpoint_lsn,
            .wal_end_lsn = snap.manifest.wal_end_lsn,
            .manifest = snap.manifest,
        });
    }

    if (records.items.len == 0) return;

    // Sort chronologically by `(epoch, generation, timestamp_ns)`.
    std.mem.sort(HistoryRecord, records.items, {}, struct {
        fn lessThan(_: void, a: HistoryRecord, b: HistoryRecord) bool {
            if (a.epoch != b.epoch) return a.epoch < b.epoch;
            if (a.generation != b.generation) return a.generation < b.generation;
            return a.timestamp_ns < b.timestamp_ns;
        }
    }.lessThan);

    if (cutoff_ns == null) {
        // When `retention_ns == 0`, history snapshots do not pin old objects; leave or prune only
        // if requested. (With retention_ns == 0, PITR retention is disabled.)
        return;
    }

    const cutoff = cutoff_ns.?;
    // Find the anchor snapshot: the newest snapshot with `timestamp_ns <= cutoff`, if any.
    // Retaining the anchor snapshot plus all snapshots after it ensures every point in
    // `[cutoff, now]` can be restored from `anchor + subsequent WAL`.
    var keep_from_idx: usize = 0;
    var anchor_candidate: ?usize = null;
    for (records.items, 0..) |rec, idx| {
        if (rec.timestamp_ns <= cutoff) {
            anchor_candidate = idx;
        }
    }
    if (anchor_candidate) |anchor_idx| {
        keep_from_idx = anchor_idx;
    } else {
        keep_from_idx = 0;
    }

    for (records.items[0..keep_from_idx]) |expired| {
        if (prune_expired) {
            try deleteObject(blob_store, expired.key);
            deleted_count.* += 1;
        }
    }

    for (records.items[keep_from_idx..]) |kept| {
        try markManifestLive(gpa, kept.manifest, live_layers, live_wal, live_xact);
        const gop = try epoch_wal_floors.getOrPut(gpa, kept.epoch);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .min_lsn = kept.checkpoint_lsn,
                .max_lsn = kept.wal_end_lsn,
            };
        } else {
            gop.value_ptr.min_lsn = @min(gop.value_ptr.min_lsn, kept.checkpoint_lsn);
            gop.value_ptr.max_lsn = @max(gop.value_ptr.max_lsn, kept.wal_end_lsn);
        }
    }
}

/// Deletes bucket objects that are no longer referenced by ANY live manifest (`main` or any branch)
/// or any retained PITR history snapshot, and are older than `safe_seq_limit` (or from a prior
/// inactive epoch).
pub fn collectGarbage(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    safe_seq_limit: u64,
) Error!usize {
    return collectGarbageWithOptions(gpa, blob_store, manifest, safe_seq_limit, .{});
}

pub fn collectGarbageWithOptions(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    safe_seq_limit: u64,
    options: GcOptions,
) Error!usize {
    if (manifest.isFenced()) return error.Fenced;

    var snap = try manifest.snapshot(gpa);
    defer snap.deinit(gpa);

    var live_layers: std.AutoHashMapUnmanaged(LayerId, void) = .empty;
    defer live_layers.deinit(gpa);

    var live_wal: std.AutoHashMapUnmanaged(format.WalEntry, void) = .empty;
    defer live_wal.deinit(gpa);

    var live_xact: std.AutoHashMapUnmanaged(format.XactEntry, void) = .empty;
    defer live_xact.deinit(gpa);

    // Track active epochs across `main` and all branches so in-flight objects on any active
    // branch's current epoch above its `next_seq` / `checkpoint_lsn` are never touched!
    const ActiveEpochState = struct {
        next_seq: u64,
        checkpoint_lsn: Lsn,
    };
    var active_epochs: std.AutoHashMapUnmanaged(u64, ActiveEpochState) = .empty;
    defer active_epochs.deinit(gpa);

    try markManifestLive(gpa, snap, &live_layers, &live_wal, &live_xact);
    try active_epochs.put(gpa, snap.epoch, .{
        .next_seq = @min(safe_seq_limit, snap.next_seq),
        .checkpoint_lsn = snap.checkpoint_lsn,
    });

    // Mark root `main` manifest live (in case `manifest` is on a branch).
    if (ManifestStore.readOnlyBranch(gpa, blob_store, null)) |main_m| {
        var mm = main_m;
        defer mm.deinit(gpa);
        try markManifestLive(gpa, mm, &live_layers, &live_wal, &live_xact);
        if (!active_epochs.contains(mm.epoch)) {
            try active_epochs.put(gpa, mm.epoch, .{
                .next_seq = mm.next_seq,
                .checkpoint_lsn = mm.checkpoint_lsn,
            });
        }
    } else |err| switch (err) {
        error.NotInitialized => {},
        else => return err,
    }

    // Discover and mark all `branches/<name>/manifest` roots live.
    var branch_names: std.ArrayList([]u8) = .empty;
    defer {
        for (branch_names.items) |b| gpa.free(b);
        branch_names.deinit(gpa);
    }
    {
        const branch_objs = try blob_store.list(gpa, "branches/");
        defer BlobStore.freeList(gpa, branch_objs);
        for (branch_objs) |item| {
            const b = format.parseBranchManifestKey(item.key) orelse continue;
            try branch_names.append(gpa, try gpa.dupe(u8, b));
            var bm = ManifestStore.readOnlyBranch(gpa, blob_store, b) catch |err| switch (err) {
                error.NotInitialized => continue,
                else => return err,
            };
            defer bm.deinit(gpa);
            try markManifestLive(gpa, bm, &live_layers, &live_wal, &live_xact);
            if (!active_epochs.contains(bm.epoch)) {
                try active_epochs.put(gpa, bm.epoch, .{
                    .next_seq = bm.next_seq,
                    .checkpoint_lsn = bm.checkpoint_lsn,
                });
            }
        }
    }

    var max_known_epoch: u64 = snap.epoch;
    var ep_it = active_epochs.keyIterator();
    while (ep_it.next()) |ep| max_known_epoch = @max(max_known_epoch, ep.*);

    if (blob_store.get(gpa, format.epochs_key)) |ep_obj| {
        defer gpa.free(ep_obj.bytes);
        if (format.EpochCounter.decode(ep_obj.bytes)) |counter| {
            max_known_epoch = @max(max_known_epoch, counter.max_epoch);
        } else |_| {}
    } else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }

    var deleted: usize = 0;
    var epoch_wal_floors: std.AutoHashMapUnmanaged(u64, WalFloor) = .empty;
    defer epoch_wal_floors.deinit(gpa);

    if (options.retention_ns > 0) {
        const now_ns: i64 = options.now_ns orelse @intCast(Io.Clock.real.now(manifest.io).nanoseconds);
        const cutoff_ns: i64 = now_ns -| options.retention_ns;

        try collectPrefixHistory(
            gpa,
            blob_store,
            "history/",
            null,
            cutoff_ns,
            options.prune_expired_history,
            &live_layers,
            &live_wal,
            &live_xact,
            &epoch_wal_floors,
            &deleted,
        );
        for (branch_names.items) |b| {
            var prefix_buf: [128]u8 = undefined;
            const prefix = format.historyPrefix(&prefix_buf, b);
            try collectPrefixHistory(
                gpa,
                blob_store,
                prefix,
                b,
                cutoff_ns,
                options.prune_expired_history,
                &live_layers,
                &live_wal,
                &live_xact,
                &epoch_wal_floors,
                &deleted,
            );
        }
    }

    {
        const layers = try blob_store.list(gpa, "layers/");
        defer BlobStore.freeList(gpa, layers);
        for (layers) |item| {
            if (manifest.isFenced()) return error.Fenced;
            const parsed = format.parseLayerKey(item.key) orelse continue;
            if (live_layers.contains(.{ .epoch = parsed.epoch, .seq = parsed.seq })) continue;
            if (parsed.epoch > max_known_epoch) continue;
            if (active_epochs.get(parsed.epoch)) |active| {
                const limit = if (parsed.epoch == snap.epoch) safe_seq_limit else active.next_seq;
                if (parsed.seq >= limit) continue;
            }
            try deleteObject(blob_store, item.key);
            deleted += 1;
        }
    }

    {
        const wal_objs = try blob_store.list(gpa, "wal/");
        defer BlobStore.freeList(gpa, wal_objs);
        for (wal_objs) |item| {
            if (manifest.isFenced()) return error.Fenced;
            const parsed = format.parseWalKey(item.key) orelse continue;
            const key_entry: format.WalEntry = .{
                .epoch = parsed.epoch,
                .start_lsn = parsed.start_lsn,
                .end_lsn = parsed.end_lsn,
            };
            if (live_wal.contains(key_entry)) continue;
            if (parsed.epoch > max_known_epoch) continue;
            if (epoch_wal_floors.get(parsed.epoch)) |floor| {
                // Protected if this WAL segment overlaps `(floor.min_lsn .. floor.max_lsn]`.
                if (parsed.end_lsn > floor.min_lsn and parsed.start_lsn < floor.max_lsn) continue;
            }
            if (active_epochs.get(parsed.epoch)) |active| {
                if (parsed.end_lsn > active.checkpoint_lsn) continue;
            }
            try deleteObject(blob_store, item.key);
            deleted += 1;
        }
    }

    {
        const xact_objs = try blob_store.list(gpa, "xact/");
        defer BlobStore.freeList(gpa, xact_objs);
        for (xact_objs) |item| {
            if (manifest.isFenced()) return error.Fenced;
            const parsed = format.parseXactKey(item.key) orelse continue;
            const key_entry: format.XactEntry = .{
                .index = parsed.index,
                .epoch = parsed.epoch,
                .seq = parsed.seq,
            };
            if (live_xact.contains(key_entry)) continue;
            if (parsed.epoch > max_known_epoch) continue;
            if (active_epochs.get(parsed.epoch)) |active| {
                const limit = if (parsed.epoch == snap.epoch) safe_seq_limit else active.next_seq;
                if (parsed.seq >= limit) continue;
            }
            try deleteObject(blob_store, item.key);
            deleted += 1;
        }
    }

    return deleted;
}

fn deleteObject(blob_store: BlobStore, key: []const u8) blob_store_mod.Error!void {
    blob_store.delete(key) catch |err| switch (err) {
        error.NotFound => {},
        else => return err,
    };
}

const testing = std.testing;
const MemoryBlobStore = blob_store_mod.MemoryBlobStore;

fn testPage(block: u32, payload: []const u8) Page {
    var page: Page = undefined;
    page.init(1);
    page.setLsn(100 + block);
    _ = page.insert(payload);
    page.seal(block);
    return page;
}

test "compact merges layers, discards dropped/truncated pages, and collects garbage safely" {
    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    var ms: ManifestStore = try .create(testing.allocator, testing.io, bs, 101, 3);
    defer ms.deinit();

    var reader: LayerReader = .init(testing.allocator, testing.io, bs, null);
    defer reader.deinit();

    var lps: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms, &reader);
    defer lps.deinit();
    const s = lps.store();

    const rel_a: Relation = .{ .id = 1 };
    const rel_b: Relation = .{ .id = 2 };

    // Layer 1: write A[0..3] and B[0]
    try s.create(rel_a);
    try s.create(rel_b);
    try s.resize(rel_a, 3);
    try s.resize(rel_b, 1);
    try s.write(.{ .relation = rel_a, .block = 0 }, &testPage(0, "a0-v1"));
    try s.write(.{ .relation = rel_a, .block = 1 }, &testPage(1, "a1-v1"));
    try s.write(.{ .relation = rel_a, .block = 2 }, &testPage(2, "a2-v1"));
    try s.write(.{ .relation = rel_b, .block = 0 }, &testPage(0, "b0-v1"));
    try s.sync();

    // Layer 2: overwrite A[1], truncate A to 2, drop B.
    try s.write(.{ .relation = rel_a, .block = 1 }, &testPage(1, "a1-v2"));
    try s.resize(rel_a, 2);
    try s.drop(rel_b);
    try s.sync();

    // Also add an obsolete WAL object before checkpoint_lsn = 500, and a newer one after.
    var wal_key_buf1: [64]u8 = undefined;
    _ = try bs.put(format.walKey(&wal_key_buf1, 1, 0, 200), "w1", .none);
    try ms.appendWalEntry(.{ .epoch = 1, .start_lsn = 0, .end_lsn = 200 });
    var wal_key_buf2: [64]u8 = undefined;
    _ = try bs.put(format.walKey(&wal_key_buf2, 1, 200, 600), "w2", .none);
    try ms.appendWalEntry(.{ .epoch = 1, .start_lsn = 200, .end_lsn = 600 });
    try lps.checkpointFlush(500, 600, 4, &.{});

    try testing.expectEqual(2, ms.layerCount());
    const res = try compactIfNeeded(testing.allocator, bs, &ms, &reader, &lps, 2);
    try testing.expect(res.compacted);
    try testing.expectEqual(2, res.layers_removed);
    try testing.expectEqual(2, res.pages_kept); // only A[0] and A[1] survive
    try testing.expectEqual(3, res.objects_deleted); // 2 old layers + 1 old wal

    var snap = try ms.snapshot(testing.allocator);
    defer snap.deinit(testing.allocator);
    try testing.expectEqual(1, snap.layers.len);
    try testing.expectEqual(1, snap.wal_objects.len);
    try testing.expectEqual(600, snap.wal_objects[0].end_lsn);
    try testing.expectEqual(0, snap.relations[0].truncations.len);

    // Remaining layer objects in bucket should be exactly 1.
    const remaining_layers = try bs.list(testing.allocator, "layers/");
    defer BlobStore.freeList(testing.allocator, remaining_layers);
    try testing.expectEqual(1, remaining_layers.len);

    // Reads after compaction still return the exact surviving pages.
    var got: Page = undefined;
    try s.read(.{ .relation = rel_a, .block = 0 }, &got);
    try testing.expectEqualStrings("a0-v1", got.item(0).?);
    try s.read(.{ .relation = rel_a, .block = 1 }, &got);
    try testing.expectEqualStrings("a1-v2", got.item(0).?);
}

test "fenced writer stops compaction before deleting any live objects" {
    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    var ms1: ManifestStore = try .create(testing.allocator, testing.io, bs, 202, 3);
    defer ms1.deinit();
    var r1: LayerReader = .init(testing.allocator, testing.io, bs, null);
    defer r1.deinit();
    var lps1: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms1, &r1);
    defer lps1.deinit();

    const rel: Relation = .{ .id = 5 };
    try lps1.store().create(rel);
    try lps1.store().resize(rel, 1);
    try lps1.store().write(.{ .relation = rel, .block = 0 }, &testPage(0, "p1"));
    try lps1.store().sync();
    try lps1.store().write(.{ .relation = rel, .block = 0 }, &testPage(0, "p2"));
    try lps1.store().sync();

    // Writer 2 takes over before writer 1 compacts.
    var ms2: ManifestStore = try .openAndTakeOver(testing.allocator, testing.io, bs);
    defer ms2.deinit();

    try testing.expectError(error.Fenced, compact(testing.allocator, bs, &ms1, &r1, &lps1));
    try testing.expect(lps1.isFenced());

    // Both original layers must still exist in the bucket for writer 2!
    const layer_objs = try bs.list(testing.allocator, "layers/");
    defer BlobStore.freeList(testing.allocator, layer_objs);
    try testing.expect(layer_objs.len >= 2);

    var r2: LayerReader = .init(testing.allocator, testing.io, bs, null);
    defer r2.deinit();
    var lps2: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms2, &r2);
    defer lps2.deinit();
    var got: Page = undefined;
    try lps2.store().read(.{ .relation = rel, .block = 0 }, &got);
    try testing.expectEqualStrings("p2", got.item(0).?);
}

test "wave 091: tiered compaction keeps read amplification under max_layers without rewriting large base layer" {
    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    var ms: ManifestStore = try .create(testing.allocator, testing.io, bs, 303, 3);
    defer ms.deinit();
    var reader: LayerReader = .init(testing.allocator, testing.io, bs, null);
    defer reader.deinit();
    var lps: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms, &reader);
    defer lps.deinit();
    const s = lps.store();

    const rel: Relation = .{ .id = 1 };
    try s.create(rel);
    try s.resize(rel, 32);

    // Base L0 layer with 32 blocks.
    var b: u32 = 0;
    while (b < 32) : (b += 1) {
        var buf: [24]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "base-{d}", .{b});
        try s.write(.{ .relation = rel, .block = b }, &testPage(b, text));
    }
    try s.sync();

    var base_snap = try ms.snapshot(testing.allocator);
    const base_seq = base_snap.layers[0].seq;
    base_snap.deinit(testing.allocator);

    const policy: CompactionPolicy = .{
        .max_layers = 4,
        .size_ratio = 4,
    };

    var expected: [32][24]u8 = undefined;
    var expected_len: [32]usize = undefined;
    b = 0;
    while (b < 32) : (b += 1) {
        const text = try std.fmt.bufPrint(&expected[b], "base-{d}", .{b});
        expected_len[b] = text.len;
    }

    var partial_compactions: usize = 0;
    var step: u32 = 0;
    while (step < 24) : (step += 1) {
        const target_block: u32 = step % 4; // Hot working set of 4 blocks vs 32-block base layer
        const text = try std.fmt.bufPrint(&expected[target_block], "hot-{d}-{d}", .{ target_block, step });
        expected_len[target_block] = text.len;

        try s.write(.{ .relation = rel, .block = target_block }, &testPage(target_block, text));
        try s.sync();

        const res = try compactTieredIfNeeded(testing.allocator, bs, &ms, &reader, &lps, policy);
        if (res.compacted and res.start_layer_index > 0) {
            partial_compactions += 1;
        }
        // Read amplification is strictly bounded by `policy.max_layers`.
        try testing.expect(ms.layerCount() <= policy.max_layers);
    }

    // Large 32-page base layer was preserved across small upper-tier compactions!
    try testing.expect(partial_compactions > 0);
    var final_snap = try ms.snapshot(testing.allocator);
    defer final_snap.deinit(testing.allocator);
    try testing.expectEqual(base_seq, final_snap.layers[0].seq);

    // Every single block returns its exact expected value.
    b = 0;
    while (b < 32) : (b += 1) {
        var got: Page = undefined;
        try s.read(.{ .relation = rel, .block = b }, &got);
        try testing.expectEqualStrings(expected[b][0..expected_len[b]], got.item(0).?);
    }
}

test "wave 092: retention and branch-aware garbage collection never deletes reachable objects" {
    var sim: @import("../sim.zig").Sim = .init(testing.allocator, 92);
    defer sim.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, sim.io());
    defer blobs.deinit();
    const bs = blobs.store();

    var ms: ManifestStore = try .createWithOptions(testing.allocator, sim.io(), bs, 920, 3, .{
        .record_history = true,
    });
    defer ms.deinit();

    var reader: LayerReader = .init(testing.allocator, sim.io(), bs, null);
    defer reader.deinit();
    var lps: LayeredPageStore = try .init(testing.allocator, sim.io(), bs, &ms, &reader);
    defer lps.deinit();
    const s = lps.store();

    const rel: Relation = .{ .id = 7 };
    try s.create(rel);
    try s.resize(rel, 8);

    const retention_ns: i64 = 10 * std.time.ns_per_s;
    var prng: std.Random.DefaultPrng = .init(0x092);

    var round: usize = 0;
    while (round < 12) : (round += 1) {
        const blk: u32 = prng.random().uintLessThan(u32, 8);
        var buf: [32]u8 = undefined;
        const payload = try std.fmt.bufPrint(&buf, "r{d}-b{d}", .{ round, blk });
        try s.write(.{ .relation = rel, .block = blk }, &testPage(blk, payload));
        try s.sync();

        // Advance simulated clock by 2 seconds per round.
        try sim.io().sleep(.fromSeconds(2), .awake);

        // At round 3, fork a branch manifest referencing the current layers.
        if (round == 3) {
            var fork_snap = try ms.snapshot(testing.allocator);
            defer fork_snap.deinit(testing.allocator);
            const branch_epoch = try ManifestStore.reserveBucketEpoch(testing.allocator, bs, fork_snap.system_id, fork_snap.epoch + 1, true);
            fork_snap.epoch = branch_epoch;
            fork_snap.generation = 1;
            const enc = try fork_snap.encode(testing.allocator);
            defer testing.allocator.free(enc);
            var bkey_buf: [128]u8 = undefined;
            _ = try bs.put(format.branchManifestKey(&bkey_buf, "feature"), enc, .absent);
        }

        if (ms.layerCount() >= 3) {
            _ = try compactWithPolicy(testing.allocator, bs, &ms, &reader, &lps, .{
                .max_layers = 3,
                .size_ratio = 4,
                .retention_ns = retention_ns,
            }, true);
        }

        const now_ns: i64 = @intCast(Io.Clock.real.now(sim.io()).nanoseconds);
        _ = try collectGarbageWithOptions(testing.allocator, bs, &ms, ms.peekNextSeq(), .{
            .retention_ns = retention_ns,
            .now_ns = now_ns,
        });

        // Verify: main manifest's layers all exist in S3.
        {
            var main_snap = try ms.snapshot(testing.allocator);
            defer main_snap.deinit(testing.allocator);
            for (main_snap.layers) |layer| {
                var kbuf: [48]u8 = undefined;
                _ = try bs.head(format.layerKey(&kbuf, layer.epoch, layer.seq));
            }
        }
        // Verify: branch manifest's layers all exist in S3 even after main compacted past them!
        if (round >= 3) {
            var branch_snap = try ManifestStore.readOnlyBranch(testing.allocator, bs, "feature");
            defer branch_snap.deinit(testing.allocator);
            for (branch_snap.layers) |layer| {
                var kbuf: [48]u8 = undefined;
                _ = try bs.head(format.layerKey(&kbuf, layer.epoch, layer.seq));
            }
        }
        // Verify: every retained history snapshot in `[now - retention_ns, now]` has all its layers intact!
        {
            const hist_items = try bs.list(testing.allocator, "history/");
            defer BlobStore.freeList(testing.allocator, hist_items);
            for (hist_items) |hitem| {
                const obj = try bs.get(testing.allocator, hitem.key);
                defer testing.allocator.free(obj.bytes);
                var hsnap = try format.HistorySnapshot.decode(testing.allocator, obj.bytes);
                defer hsnap.deinit(testing.allocator);
                for (hsnap.manifest.layers) |layer| {
                    var kbuf: [48]u8 = undefined;
                    _ = try bs.head(format.layerKey(&kbuf, layer.epoch, layer.seq));
                }
            }
        }
    }

    // Delete the branch and advance past retention window -> GC reclaims old unreferenced layers!
    try bs.delete("branches/feature/manifest");
    const future_ns: i64 = @as(i64, @intCast(Io.Clock.real.now(sim.io()).nanoseconds)) + 100 * std.time.ns_per_s;
    _ = try collectGarbageWithOptions(testing.allocator, bs, &ms, ms.peekNextSeq(), .{
        .retention_ns = retention_ns,
        .now_ns = future_ns,
    });
    const layers_after = try bs.list(testing.allocator, "layers/");
    defer BlobStore.freeList(testing.allocator, layers_after);
    try testing.expectEqual(ms.layerCount(), layers_after.len);
}
