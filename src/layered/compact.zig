//! Background layer compaction and post-commit object garbage collection.

const std = @import("std");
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

pub const CompactionResult = struct {
    compacted: bool,
    layers_removed: usize = 0,
    pages_kept: usize = 0,
    objects_deleted: usize = 0,
};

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

/// Merges all committed layers in `manifest` into at most one compacted layer containing only
/// surviving live pages, commits via manifest CAS, and deletes unreferenced objects afterwards.
pub fn compact(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    reader: *LayerReader,
    store: ?*LayeredPageStore,
) Error!CompactionResult {
    if (manifest.isFenced()) return error.Fenced;

    var snap = try manifest.snapshot(gpa);
    defer snap.deinit(gpa);

    if (snap.layers.len == 0) return .{ .compacted = false };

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

    var idx = snap.layers.len;
    while (idx > 0) {
        idx -= 1;
        const layer = snap.layers[idx];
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
        .replaced_layers = snap.layers,
        .compacted_layer = if (built_layer) |b| b.entry else null,
        .prune_wal_before_checkpoint = true,
        .prune_truncations_before_seq = compacted_seq,
    }) catch |err| {
        if (err == error.Fenced) {
            if (store) |s| s.markFenced();
        }
        return err;
    };

    if (store) |s| try s.refreshCommittedLayers();

    const deleted = try collectGarbage(gpa, blob_store, manifest, compacted_seq);
    return .{
        .compacted = true,
        .layers_removed = snap.layers.len,
        .pages_kept = builder.count(),
        .objects_deleted = deleted,
    };
}

/// Deletes bucket objects that are no longer referenced by the committed manifest and are strictly
/// older than `safe_seq_limit` (or from a prior epoch), or WAL objects already covered by
/// `manifest.checkpoint_lsn`.
pub fn collectGarbage(
    gpa: Allocator,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    safe_seq_limit: u64,
) Error!usize {
    if (manifest.isFenced()) return error.Fenced;

    var snap = try manifest.snapshot(gpa);
    defer snap.deinit(gpa);

    var live_layers: std.AutoHashMapUnmanaged(struct { epoch: u64, seq: u64 }, void) = .empty;
    defer live_layers.deinit(gpa);
    for (snap.layers) |l| try live_layers.put(gpa, .{ .epoch = l.epoch, .seq = l.seq }, {});

    var live_wal: std.AutoHashMapUnmanaged(format.WalEntry, void) = .empty;
    defer live_wal.deinit(gpa);
    for (snap.wal_objects) |w| try live_wal.put(gpa, w, {});

    var live_xact: std.AutoHashMapUnmanaged(format.XactEntry, void) = .empty;
    defer live_xact.deinit(gpa);
    for (snap.xact_objects) |x| try live_xact.put(gpa, x, {});

    var deleted: usize = 0;

    {
        const layers = try blob_store.list(gpa, "layers/");
        defer BlobStore.freeList(gpa, layers);
        for (layers) |item| {
            if (manifest.isFenced()) return error.Fenced;
            const parsed = format.parseLayerKey(item.key) orelse continue;
            if (live_layers.contains(.{ .epoch = parsed.epoch, .seq = parsed.seq })) continue;
            if (parsed.epoch < snap.epoch or parsed.seq < safe_seq_limit) {
                try deleteObject(blob_store, item.key);
                deleted += 1;
            }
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
            if (parsed.epoch < snap.epoch or parsed.end_lsn <= snap.checkpoint_lsn) {
                try deleteObject(blob_store, item.key);
                deleted += 1;
            }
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
            if (parsed.epoch < snap.epoch or parsed.seq < safe_seq_limit) {
                try deleteObject(blob_store, item.key);
                deleted += 1;
            }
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
