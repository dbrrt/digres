//! `PageStore` implementation backed by immutable S3 layers, a conditional-write manifest, and
//! a local disk cache.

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
const PageStore = page_store.PageStore;
const Relation = page_store.Relation;
const prefetch_mod = @import("prefetch.zig");
const ReadAhead = prefetch_mod.ReadAhead;
const transactions_mod = @import("../transactions.zig");
const Transactions = transactions_mod.Transactions;
const Xid = transactions_mod.Xid;
const wal_mod = @import("../wal.zig");
const Wal = wal_mod.Wal;
const wal_upload = @import("wal_upload.zig");
const WalUploader = wal_upload.WalUploader;
const xact = @import("xact.zig");

pub const CommitError = manifest_mod.Error || wal_upload.Error || blob_store_mod.Error || format.Error;

const RelationMeta = struct {
    blocks: u32,
    created_seq: u64,
    truncations: std.ArrayList(format.Truncation) = .empty,

    fn deinit(m: *RelationMeta, gpa: Allocator) void {
        m.truncations.deinit(gpa);
        m.* = undefined;
    }
};

pub const LayeredPageStore = struct {
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    manifest: *ManifestStore,
    reader: *LayerReader,
    read_ahead: ReadAhead,
    wal: ?*Wal = null,
    wal_uploader: ?*WalUploader = null,
    wal_upload_mutex: Io.Mutex = .init,
    mutex: Io.Mutex = .init,
    relations: std.AutoHashMapUnmanaged(Relation, RelationMeta) = .empty,
    staged: std.AutoHashMapUnmanaged(PageId, Page) = .empty,
    flushing: std.AutoHashMapUnmanaged(PageId, Page) = .empty,
    committed_layers: []format.LayerEntry = &.{},
    meta_dirty: bool = false,
    fenced: std.atomic.Value(bool) = .init(false),

    pub fn init(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        manifest: *ManifestStore,
        reader: *LayerReader,
    ) Allocator.Error!LayeredPageStore {
        return initWithOptions(gpa, io, blob_store, manifest, reader, .{});
    }

    pub fn initWithOptions(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        manifest: *ManifestStore,
        reader: *LayerReader,
        prefetch_options: prefetch_mod.Options,
    ) Allocator.Error!LayeredPageStore {
        var snap = try manifest.snapshot(gpa);
        defer snap.deinit(gpa);

        var relations: std.AutoHashMapUnmanaged(Relation, RelationMeta) = .empty;
        errdefer {
            var it = relations.valueIterator();
            while (it.next()) |meta| meta.deinit(gpa);
            relations.deinit(gpa);
        }
        for (snap.relations) |rel| {
            var truncs: std.ArrayList(format.Truncation) = .empty;
            errdefer truncs.deinit(gpa);
            try truncs.appendSlice(gpa, rel.truncations);
            try relations.put(gpa, rel.relation, .{
                .blocks = rel.blocks,
                .created_seq = rel.created_seq,
                .truncations = truncs,
            });
        }

        const committed_layers = try gpa.dupe(format.LayerEntry, snap.layers);
        errdefer gpa.free(committed_layers);

        var read_ahead = try ReadAhead.init(gpa, io, blob_store, reader, prefetch_options);
        errdefer read_ahead.deinit();

        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .manifest = manifest,
            .reader = reader,
            .read_ahead = read_ahead,
            .relations = relations,
            .committed_layers = committed_layers,
        };
    }

    pub fn deinit(l: *LayeredPageStore) void {
        l.read_ahead.deinit();
        var it = l.relations.valueIterator();
        while (it.next()) |meta| meta.deinit(l.gpa);
        l.relations.deinit(l.gpa);
        l.staged.deinit(l.gpa);
        l.flushing.deinit(l.gpa);
        l.gpa.free(l.committed_layers);
        l.* = undefined;
    }

    pub fn attachWal(l: *LayeredPageStore, wal: *Wal, uploader: *WalUploader) void {
        l.wal = wal;
        l.wal_uploader = uploader;
    }

    pub fn remoteSync(l: *LayeredPageStore) wal_mod.RemoteSync {
        return .{ .ptr = l, .syncFn = remoteSyncFn };
    }

    pub fn isFenced(l: *const LayeredPageStore) bool {
        return l.fenced.load(.acquire) or l.manifest.isFenced();
    }

    pub fn markFenced(l: *LayeredPageStore) void {
        l.fenced.store(true, .release);
        if (l.wal) |w| w.fail();
    }

    pub fn hasUnflushedMeta(l: *LayeredPageStore) bool {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return l.meta_dirty;
    }

    pub fn refreshCommittedLayers(l: *LayeredPageStore) Allocator.Error!void {
        const layers = try l.manifest.cloneLayers(l.gpa);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.gpa.free(l.committed_layers);
        l.committed_layers = layers;
    }

    /// Reloads both `relations` and `committed_layers` from `l.manifest` (used by read-only
    /// replicas or branch refreshes when no uncommitted local writes are staged).
    pub fn refreshFromManifest(l: *LayeredPageStore) Allocator.Error!void {
        var snap = try l.manifest.snapshot(l.gpa);
        defer snap.deinit(l.gpa);

        var new_relations: std.AutoHashMapUnmanaged(Relation, RelationMeta) = .empty;
        errdefer {
            var it = new_relations.valueIterator();
            while (it.next()) |meta| meta.deinit(l.gpa);
            new_relations.deinit(l.gpa);
        }
        for (snap.relations) |rel| {
            var truncs: std.ArrayList(format.Truncation) = .empty;
            errdefer truncs.deinit(l.gpa);
            try truncs.appendSlice(l.gpa, rel.truncations);
            try new_relations.put(l.gpa, rel.relation, .{
                .blocks = rel.blocks,
                .created_seq = rel.created_seq,
                .truncations = truncs,
            });
        }
        const layers = try l.gpa.dupe(format.LayerEntry, snap.layers);

        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        var old_it = l.relations.valueIterator();
        while (old_it.next()) |meta| meta.deinit(l.gpa);
        l.relations.deinit(l.gpa);
        l.relations = new_relations;
        l.gpa.free(l.committed_layers);
        l.committed_layers = layers;
    }

    pub fn store(l: *LayeredPageStore) PageStore {
        return .{ .ptr = l, .vtable = &.{
            .create = create,
            .drop = drop,
            .exists = exists,
            .blockCount = blockCount,
            .resize = resize,
            .read = read,
            .write = write,
            .sync = sync,
        } };
    }

    fn self(ctx: *anyopaque) *LayeredPageStore {
        return @ptrCast(@alignCast(ctx));
    }

    fn mapPageStoreError(err: anyerror) page_store.Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt, error.UnsupportedVersion => error.Corrupt,
            else => error.InputOutput,
        };
    }

    fn create(ctx: *anyopaque, relation: Relation) page_store.Error!void {
        const l = self(ctx);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        if (l.relations.contains(relation)) return error.AlreadyExists;
        const seq = l.manifest.allocSeq();
        try l.relations.put(l.gpa, relation, .{ .blocks = 0, .created_seq = seq });
        l.meta_dirty = true;
    }

    fn drop(ctx: *anyopaque, relation: Relation) page_store.Error!void {
        const l = self(ctx);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);

        var removed = l.relations.fetchRemove(relation) orelse return error.NotFound;
        removed.value.deinit(l.gpa);
        try l.removeStagedRelationLocked(relation, 0);
        l.meta_dirty = true;
    }

    fn exists(ctx: *anyopaque, relation: Relation) page_store.Error!bool {
        const l = self(ctx);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return l.relations.contains(relation);
    }

    fn blockCount(ctx: *anyopaque, relation: Relation) page_store.Error!u32 {
        const l = self(ctx);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        const rel = l.relations.get(relation) orelse return error.NotFound;
        return rel.blocks;
    }

    fn resize(ctx: *anyopaque, relation: Relation, blocks: u32) page_store.Error!void {
        const l = self(ctx);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);

        const rel = l.relations.getPtr(relation) orelse return error.NotFound;
        if (blocks < rel.blocks) {
            try l.removeStagedRelationLocked(relation, blocks);
            const seq = l.manifest.allocSeq();
            // Any existing truncation at >= blocks is subsumed by this newer truncation.
            var write_idx: usize = 0;
            for (rel.truncations.items) |t| {
                if (t.blocks < blocks) {
                    rel.truncations.items[write_idx] = t;
                    write_idx += 1;
                }
            }
            rel.truncations.items.len = write_idx;
            try rel.truncations.append(l.gpa, .{ .blocks = blocks, .seq = seq });
            l.meta_dirty = true;
        } else if (blocks > rel.blocks) {
            l.meta_dirty = true;
        }
        rel.blocks = blocks;
    }

    fn removeStagedRelationLocked(l: *LayeredPageStore, relation: Relation, min_block: u32) Allocator.Error!void {
        var to_remove: std.ArrayList(PageId) = .empty;
        defer to_remove.deinit(l.gpa);
        var it = l.staged.keyIterator();
        while (it.next()) |id| {
            if (std.meta.eql(id.relation, relation) and id.block >= min_block) {
                try to_remove.append(l.gpa, id.*);
            }
        }
        for (to_remove.items) |id| _ = l.staged.remove(id);
    }

    fn write(ctx: *anyopaque, id: PageId, page: *const Page) page_store.Error!void {
        const l = self(ctx);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);

        const rel = l.relations.get(id.relation) orelse return error.NotFound;
        if (id.block >= rel.blocks) return error.NotFound;
        try l.staged.put(l.gpa, id, page.*);
    }

    fn read(ctx: *anyopaque, id: PageId, out_page: *Page) page_store.Error!void {
        const l = self(ctx);

        var stack_layers: [64]format.LayerEntry = undefined;
        var heap_layers: std.ArrayList(format.LayerEntry) = .empty;
        defer heap_layers.deinit(l.gpa);
        var stack_len: usize = 0;
        var use_heap = false;

        var rel_blocks: u32 = 0;
        {
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);

            const rel = l.relations.get(id.relation) orelse return error.NotFound;
            if (id.block >= rel.blocks) return error.NotFound;
            rel_blocks = rel.blocks;

            if (l.staged.get(id)) |p| {
                out_page.* = p;
                return;
            }
            if (l.flushing.get(id)) |p| {
                out_page.* = p;
                return;
            }

            var i = l.committed_layers.len;
            while (i > 0) {
                i -= 1;
                const layer = l.committed_layers[i];
                if (!layerVisibleForBlock(layer.seq, rel.created_seq, rel.truncations.items, id.block)) continue;
                if (!use_heap and stack_len < stack_layers.len) {
                    stack_layers[stack_len] = layer;
                    stack_len += 1;
                } else {
                    if (!use_heap) {
                        try heap_layers.appendSlice(l.gpa, stack_layers[0..stack_len]);
                        use_heap = true;
                    }
                    try heap_layers.append(l.gpa, layer);
                }
            }
        }

        const candidates = if (use_heap) heap_layers.items else stack_layers[0..stack_len];
        if (candidates.len > 0) {
            if (l.read_ahead.observeRead(id, rel_blocks)) |win| {
                var pids_stack: [64]PageId = undefined;
                const count: usize = @min(win.count, pids_stack.len);
                for (0..count) |idx| {
                    pids_stack[idx] = .{
                        .relation = id.relation,
                        .block = win.start_block + @as(u32, @intCast(idx)),
                    };
                }
                // Best-effort coalesced prefetch; any real error will surface on `readPage` below.
                _ = l.read_ahead.prefetchPagesAcrossLayers(candidates, pids_stack[0..count]) catch {};
            }
        }
        for (candidates) |layer| {
            const found = l.read_ahead.readPage(layer, id, out_page) catch |err| return mapPageStoreError(err);
            if (found) return;
        }
        @memset(&out_page.bytes, 0);
    }

    pub fn layerVisibleForBlock(
        layer_seq: u64,
        created_seq: u64,
        truncations: []const format.Truncation,
        block: u32,
    ) bool {
        if (layer_seq < created_seq) return false;
        for (truncations) |t| {
            if (t.seq >= layer_seq and block >= t.blocks) return false;
        }
        return true;
    }

    fn sync(ctx: *anyopaque) page_store.Error!void {
        const l = self(ctx);
        l.syncToBucket() catch |err| return mapPageStoreError(err);
    }

    pub fn syncToBucket(l: *LayeredPageStore) CommitError!void {
        if (l.isFenced()) {
            l.markFenced();
            return error.Fenced;
        }
        const needs_flush = needs: {
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);
            break :needs l.meta_dirty or l.staged.count() > 0;
        };
        if (!needs_flush) return;
        try l.checkpointFlush(null, null, null, &.{});
    }

    /// Publishes staged pages (as an immutable layer), dirty commit-log segments, and WAL up to
    /// `wal_end_lsn` in a single atomic manifest CAS commit.
    pub fn checkpointFlush(
        l: *LayeredPageStore,
        checkpoint_lsn: ?Lsn,
        wal_end_lsn: ?Lsn,
        next_xid: ?Xid,
        dirty_xact: []const Transactions.DirtySegment,
    ) CommitError!void {
        if (l.isFenced()) {
            l.markFenced();
            return error.Fenced;
        }

        const snapshot = snap: {
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);

            std.debug.assert(l.flushing.count() == 0);
            l.flushing = l.staged;
            l.staged = .empty;
            const was_meta_dirty = l.meta_dirty;
            l.meta_dirty = false;

            const rels = l.cloneRelationsLocked() catch |err| {
                l.staged = l.flushing;
                l.flushing = .empty;
                l.meta_dirty = was_meta_dirty;
                return err;
            };
            break :snap .{ .relations = rels, .was_meta_dirty = was_meta_dirty };
        };
        defer ManifestStore.freeRelations(l.gpa, snapshot.relations);

        var layer_seq: ?u64 = null;
        var committed = false;
        errdefer if (!committed) l.restoreFlushingToStaged(layer_seq, snapshot.was_meta_dirty);

        const sys_id = l.manifest.systemId();
        const epoch = l.manifest.epoch();

        var built_layer: ?BuiltLayer = null;
        defer if (built_layer) |*b| b.deinit(l.gpa);

        if (l.flushing.count() > 0) {
            const seq = l.manifest.allocSeq();
            layer_seq = seq;

            var builder: LayerBuilder = .init(l.gpa);
            defer builder.deinit();

            var min_lsn: Lsn = std.math.maxInt(Lsn);
            var max_lsn: Lsn = 0;
            var it = l.flushing.iterator();
            while (it.next()) |entry| {
                try builder.put(entry.key_ptr.*, entry.value_ptr);
                const page_lsn = entry.value_ptr.lsn();
                min_lsn = @min(min_lsn, page_lsn);
                max_lsn = @max(max_lsn, page_lsn);
            }
            if (min_lsn == std.math.maxInt(Lsn)) min_lsn = 0;

            var built = try builder.build(l.gpa, sys_id, epoch, seq, min_lsn, max_lsn);
            errdefer built.deinit(l.gpa);

            var key_buf: [48]u8 = undefined;
            const key = format.layerKey(&key_buf, epoch, seq);
            _ = try l.blob_store.put(key, built.bytes, .none);
            built_layer = built;
        }

        var xact_entries: std.ArrayList(format.XactEntry) = .empty;
        defer xact_entries.deinit(l.gpa);
        for (dirty_xact) |seg| {
            const seq = l.manifest.allocSeq();
            const entry = try xact.uploadXactSegment(l.gpa, l.blob_store, sys_id, epoch, seq, seg.index, seg.bytes);
            try xact_entries.append(l.gpa, entry);
        }

        var wal_entries_buf: [1]format.WalEntry = undefined;
        var wal_entries: []const format.WalEntry = &.{};

        {
            l.wal_upload_mutex.lockUncancelable(l.io);
            defer l.wal_upload_mutex.unlock(l.io);

            if (l.isFenced()) {
                l.markFenced();
                return error.Fenced;
            }

            const prev_uploaded = if (l.wal_uploader) |u| u.uploadedLsn() else 0;
            errdefer if (l.wal_uploader) |u| u.setUploadedLsn(prev_uploaded);

            if (l.wal != null and l.wal_uploader != null and wal_end_lsn != null) {
                if (try l.wal_uploader.?.uploadUpTo(l.wal.?, wal_end_lsn.?)) |entry| {
                    wal_entries_buf[0] = entry;
                    wal_entries = wal_entries_buf[0..1];
                }
            }

            l.manifest.commitCheckpoint(.{
                .next_seq = l.manifest.peekNextSeq(),
                .checkpoint_lsn = checkpoint_lsn,
                .wal_end_lsn = wal_end_lsn,
                .next_xid = next_xid,
                .relations = snapshot.relations,
                .new_layer = if (built_layer) |b| b.entry else null,
                .new_wal_entries = wal_entries,
                .new_xact_entries = xact_entries.items,
                .prune_wal_before_checkpoint = checkpoint_lsn != null,
            }) catch |err| {
                if (err == error.Fenced) l.markFenced();
                return err;
            };
        }

        committed = true;
        const new_layers = try l.manifest.cloneLayers(l.gpa);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.flushing.clearAndFree(l.gpa);
        l.gpa.free(l.committed_layers);
        l.committed_layers = new_layers;
    }

    fn cloneRelationsLocked(l: *const LayeredPageStore) Allocator.Error![]format.RelationEntry {
        const out = try l.gpa.alloc(format.RelationEntry, l.relations.count());
        var i: usize = 0;
        errdefer {
            for (out[0..i]) |rel| l.gpa.free(rel.truncations);
            l.gpa.free(out);
        }
        var it = l.relations.iterator();
        while (it.next()) |entry| {
            const truncs = try l.gpa.dupe(format.Truncation, entry.value_ptr.truncations.items);
            out[i] = .{
                .relation = entry.key_ptr.*,
                .blocks = entry.value_ptr.blocks,
                .created_seq = entry.value_ptr.created_seq,
                .truncations = truncs,
            };
            i += 1;
        }
        return out;
    }

    fn restoreFlushingToStaged(l: *LayeredPageStore, layer_seq: ?u64, was_meta_dirty: bool) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);

        var it = l.flushing.iterator();
        while (it.next()) |entry| {
            const id = entry.key_ptr.*;
            if (l.staged.contains(id)) continue;
            const rel = l.relations.get(id.relation) orelse continue;
            if (id.block >= rel.blocks) continue;
            if (layer_seq) |seq| {
                if (!layerVisibleForBlock(seq, rel.created_seq, rel.truncations.items, id.block)) continue;
            }
            l.staged.put(l.gpa, id, entry.value_ptr.*) catch {};
        }
        l.flushing.clearAndFree(l.gpa);
        if (was_meta_dirty) l.meta_dirty = true;
    }

    fn remoteSyncFn(ctx: *anyopaque, target_lsn: Lsn) wal_mod.Error!void {
        const l = self(ctx);
        l.uploadAndPublishWalUpTo(target_lsn) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Fenced => {
                l.markFenced();
                return error.InputOutput;
            },
            else => return error.InputOutput,
        };
    }

    pub fn uploadAndPublishWalUpTo(l: *LayeredPageStore, target_lsn: Lsn) (manifest_mod.Error || wal_upload.Error)!void {
        l.wal_upload_mutex.lockUncancelable(l.io);
        defer l.wal_upload_mutex.unlock(l.io);
        if (l.isFenced()) {
            l.markFenced();
            return error.Fenced;
        }
        const wal = l.wal orelse return;
        const uploader = l.wal_uploader orelse return;

        const prev_uploaded = uploader.uploadedLsn();
        const entry = (try uploader.uploadUpTo(wal, target_lsn)) orelse return;
        errdefer uploader.setUploadedLsn(prev_uploaded);

        l.manifest.appendWalEntry(entry) catch |err| {
            if (err == error.Fenced) l.markFenced();
            return err;
        };
    }

    pub fn uploadWalIfDue(l: *LayeredPageStore) (manifest_mod.Error || wal_upload.Error)!bool {
        l.wal_upload_mutex.lockUncancelable(l.io);
        defer l.wal_upload_mutex.unlock(l.io);
        if (l.isFenced()) {
            l.markFenced();
            return error.Fenced;
        }
        const wal = l.wal orelse return false;
        const uploader = l.wal_uploader orelse return false;

        const prev_uploaded = uploader.uploadedLsn();
        const entry = (try uploader.uploadIfDue(wal)) orelse return false;
        errdefer uploader.setUploadedLsn(prev_uploaded);

        l.manifest.appendWalEntry(entry) catch |err| {
            if (err == error.Fenced) l.markFenced();
            return err;
        };
        return true;
    }
};

const testing = std.testing;
const MemoryBlobStore = blob_store_mod.MemoryBlobStore;
const DiskCache = @import("cache.zig").DiskCache;
const Sim = @import("../sim.zig").Sim;

fn testPage(block: u32, payload: []const u8) Page {
    var page: Page = undefined;
    page.init(1);
    page.setLsn(100 + block);
    _ = page.insert(payload);
    page.seal(block);
    return page;
}

test "LayeredPageStore passes PageStore conformance suite" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    var ms: ManifestStore = try .create(testing.allocator, testing.io, bs, 42, 3);
    defer ms.deinit();

    var dc: DiskCache = try .init(testing.allocator, testing.io, sim.files(), 1 << 20);
    defer dc.deinit();

    var reader: LayerReader = .init(testing.allocator, testing.io, bs, &dc);
    defer reader.deinit();

    var lps: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms, &reader);
    defer lps.deinit();

    try page_store.testConformance(lps.store());
}

test "LayeredPageStore resolves across multiple layers, truncations, drops, and reopens" {
    var sim: Sim = .init(testing.allocator, 2);
    defer sim.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    const rel_a: Relation = .{ .id = 10 };
    const rel_b: Relation = .{ .id = 11 };

    {
        var ms: ManifestStore = try .create(testing.allocator, testing.io, bs, 77, 3);
        defer ms.deinit();
        var reader: LayerReader = .init(testing.allocator, testing.io, bs, null);
        defer reader.deinit();
        var lps: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms, &reader);
        defer lps.deinit();
        const s = lps.store();

        try s.create(rel_a);
        try s.create(rel_b);
        try s.resize(rel_a, 4);
        try s.resize(rel_b, 2);
        const p0 = testPage(0, "a0-v1");
        const p1 = testPage(1, "a1-v1");
        const p2 = testPage(2, "a2-v1");
        const b0 = testPage(0, "b0-v1");
        try s.write(.{ .relation = rel_a, .block = 0 }, &p0);
        try s.write(.{ .relation = rel_a, .block = 1 }, &p1);
        try s.write(.{ .relation = rel_a, .block = 2 }, &p2);
        try s.write(.{ .relation = rel_b, .block = 0 }, &b0);
        try s.sync();

        // Layer 2: overwrite a1, truncate rel_a to 1 then re-extend to 3, drop & recreate rel_b.
        try s.resize(rel_a, 1);
        try s.resize(rel_a, 3);
        const p1_new = testPage(1, "a1-v2");
        try s.write(.{ .relation = rel_a, .block = 1 }, &p1_new);
        try s.drop(rel_b);
        try s.create(rel_b);
        try s.resize(rel_b, 1);
        try s.sync();
    }

    // Reopen on a fresh writer (takeover) and fresh cache/reader.
    var ms2: ManifestStore = try .openAndTakeOver(testing.allocator, testing.io, bs);
    defer ms2.deinit();
    try testing.expectEqual(2, ms2.epoch());

    var dc2: DiskCache = try .init(testing.allocator, testing.io, sim.files(), 1 << 20);
    defer dc2.deinit();
    var reader2: LayerReader = .init(testing.allocator, testing.io, bs, &dc2);
    defer reader2.deinit();

    var lps2: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms2, &reader2);
    defer lps2.deinit();
    const s2 = lps2.store();

    var got: Page = undefined;
    try s2.read(.{ .relation = rel_a, .block = 0 }, &got);
    try testing.expectEqualStrings("a0-v1", got.item(0).?);

    try s2.read(.{ .relation = rel_a, .block = 1 }, &got);
    try testing.expectEqualStrings("a1-v2", got.item(0).?);

    // Block 2 was truncated away before re-extending to 3, so it must read as a fresh empty page.
    try s2.read(.{ .relation = rel_a, .block = 2 }, &got);
    try testing.expect(got.isNew());

    // Recreated rel_b must not see pre-drop b0-v1.
    try s2.read(.{ .relation = rel_b, .block = 0 }, &got);
    try testing.expect(got.isNew());
}

test "LayeredPageStore fences old writer after takeover" {
    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    var ms1: ManifestStore = try .create(testing.allocator, testing.io, bs, 99, 3);
    defer ms1.deinit();
    var r1: LayerReader = .init(testing.allocator, testing.io, bs, null);
    defer r1.deinit();
    var lps1: LayeredPageStore = try .init(testing.allocator, testing.io, bs, &ms1, &r1);
    defer lps1.deinit();

    const rel: Relation = .{ .id = 1 };
    try lps1.store().create(rel);
    try lps1.store().resize(rel, 1);
    const p = testPage(0, "from-w1");
    try lps1.store().write(.{ .relation = rel, .block = 0 }, &p);
    try lps1.store().sync();

    // New writer takes over.
    var ms2: ManifestStore = try .openAndTakeOver(testing.allocator, testing.io, bs);
    defer ms2.deinit();

    // Old writer tries to commit another sync -> fenced!
    const p2 = testPage(0, "stale-w1");
    try lps1.store().write(.{ .relation = rel, .block = 0 }, &p2);
    try testing.expectError(error.InputOutput, lps1.store().sync());
    try testing.expect(lps1.isFenced());
}
