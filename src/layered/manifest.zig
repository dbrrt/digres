//! Conditional-write manifest state management and epoch-based writer fencing.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const Etag = blob_store_mod.Etag;
const format = @import("format.zig");
const Lsn = @import("../page.zig").Lsn;
const Xid = @import("../transactions.zig").Xid;

pub const Error = blob_store_mod.Error || format.Error || error{
    Fenced,
    AlreadyInitialized,
    NotInitialized,
};

pub const CheckpointCommit = struct {
    next_seq: u64,
    checkpoint_lsn: ?Lsn = null,
    wal_end_lsn: ?Lsn = null,
    next_xid: ?Xid = null,
    relations: []const format.RelationEntry,
    new_layer: ?format.LayerEntry = null,
    new_wal_entries: []const format.WalEntry = &.{},
    new_xact_entries: []const format.XactEntry = &.{},
    prune_wal_before_checkpoint: bool = false,
};

pub const CompactionCommit = struct {
    next_seq: u64,
    replaced_layers: []const format.LayerEntry,
    compacted_layer: ?format.LayerEntry = null,
    prune_wal_before_checkpoint: bool = true,
    prune_truncations_before_seq: ?u64 = null,
};

pub const ManifestStore = struct {
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    mutex: Io.Mutex = .init,
    manifest: format.Manifest,
    etag: Etag,
    next_seq_alloc: u64 = 1,
    fenced: std.atomic.Value(bool) = .init(false),

    /// Creates a new database manifest in an empty bucket (`If-None-Match: *`).
    pub fn create(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        system_id: u64,
        next_xid: Xid,
    ) Error!ManifestStore {
        var m: format.Manifest = .{
            .system_id = system_id,
            .epoch = 1,
            .generation = 1,
            .next_seq = 1,
            .checkpoint_lsn = 0,
            .wal_end_lsn = 0,
            .next_xid = next_xid,
        };
        errdefer m.deinit(gpa);

        const encoded = try m.encode(gpa);
        defer gpa.free(encoded);

        const etag = blob_store.put(format.manifest_key, encoded, .absent) catch |err| switch (err) {
            error.PreconditionFailed => return error.AlreadyInitialized,
            else => return err,
        };

        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .manifest = m,
            .etag = etag,
            .next_seq_alloc = m.next_seq,
        };
    }

    /// Opens an existing manifest and fences any previous writer by bumping the epoch via CAS.
    pub fn openAndTakeOver(gpa: Allocator, io: Io, blob_store: BlobStore) Error!ManifestStore {
        const obj = blob_store.get(gpa, format.manifest_key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        defer gpa.free(obj.bytes);

        var m = try format.Manifest.decode(gpa, obj.bytes);
        errdefer m.deinit(gpa);

        m.epoch += 1;
        m.generation += 1;

        const encoded = try m.encode(gpa);
        defer gpa.free(encoded);

        const new_etag = blob_store.put(format.manifest_key, encoded, .{ .matches = obj.etag }) catch |err| switch (err) {
            error.PreconditionFailed => return error.Fenced,
            else => return err,
        };

        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .manifest = m,
            .etag = new_etag,
            .next_seq_alloc = m.next_seq,
        };
    }

    /// Reads the manifest without modifying or taking over the epoch.
    pub fn readOnly(gpa: Allocator, blob_store: BlobStore) Error!format.Manifest {
        const obj = blob_store.get(gpa, format.manifest_key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        defer gpa.free(obj.bytes);
        return try format.Manifest.decode(gpa, obj.bytes);
    }

    pub fn deinit(ms: *ManifestStore) void {
        ms.manifest.deinit(ms.gpa);
        ms.* = undefined;
    }

    pub fn isFenced(ms: *const ManifestStore) bool {
        return ms.fenced.load(.acquire);
    }

    pub fn systemId(ms: *ManifestStore) u64 {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.manifest.system_id;
    }

    pub fn epoch(ms: *ManifestStore) u64 {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.manifest.epoch;
    }

    /// Allocates a monotonically increasing sequence number for layers, relation creations, and truncations.
    pub fn allocSeq(ms: *ManifestStore) u64 {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        const seq = ms.next_seq_alloc;
        ms.next_seq_alloc += 1;
        return seq;
    }

    pub fn peekNextSeq(ms: *ManifestStore) u64 {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.next_seq_alloc;
    }

    pub fn snapshot(ms: *ManifestStore, gpa: Allocator) Allocator.Error!format.Manifest {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return try cloneManifest(gpa, ms.manifest);
    }

    /// Atomically publishes a newly uploaded WAL object to the manifest.
    pub fn appendWalEntry(ms: *ManifestStore, entry: format.WalEntry) Error!void {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        if (ms.fenced.load(.acquire)) return error.Fenced;

        var candidate = try cloneManifest(ms.gpa, ms.manifest);
        errdefer candidate.deinit(ms.gpa);

        const new_wal = try ms.gpa.alloc(format.WalEntry, candidate.wal_objects.len + 1);
        @memcpy(new_wal[0..candidate.wal_objects.len], candidate.wal_objects);
        new_wal[candidate.wal_objects.len] = entry;
        ms.gpa.free(candidate.wal_objects);
        candidate.wal_objects = new_wal;
        candidate.wal_end_lsn = @max(candidate.wal_end_lsn, entry.end_lsn);
        candidate.generation += 1;

        try ms.commitCandidateLocked(&candidate);
    }

    /// Atomically publishes relations, a new layer, WAL entries, and xact objects to the manifest.
    pub fn commitCheckpoint(ms: *ManifestStore, params: CheckpointCommit) Error!void {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        if (ms.fenced.load(.acquire)) return error.Fenced;

        const new_checkpoint = params.checkpoint_lsn orelse ms.manifest.checkpoint_lsn;
        const relations = try cloneRelations(ms.gpa, params.relations);
        errdefer freeRelations(ms.gpa, relations);

        const extra_layer: usize = if (params.new_layer != null) 1 else 0;
        const layers = try ms.gpa.alloc(format.LayerEntry, ms.manifest.layers.len + extra_layer);
        errdefer ms.gpa.free(layers);
        @memcpy(layers[0..ms.manifest.layers.len], ms.manifest.layers);
        if (params.new_layer) |layer| layers[ms.manifest.layers.len] = layer;

        var wal_list: std.ArrayList(format.WalEntry) = .empty;
        errdefer wal_list.deinit(ms.gpa);
        for (ms.manifest.wal_objects) |w| {
            if (params.prune_wal_before_checkpoint and w.end_lsn <= new_checkpoint) continue;
            try wal_list.append(ms.gpa, w);
        }
        for (params.new_wal_entries) |w| {
            if (params.prune_wal_before_checkpoint and w.end_lsn <= new_checkpoint) continue;
            var exists = false;
            for (wal_list.items) |existing| {
                if (std.meta.eql(existing, w)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) try wal_list.append(ms.gpa, w);
        }
        const wal_objects = try wal_list.toOwnedSlice(ms.gpa);
        errdefer ms.gpa.free(wal_objects);

        var xact_list: std.ArrayList(format.XactEntry) = .empty;
        errdefer xact_list.deinit(ms.gpa);
        for (ms.manifest.xact_objects) |x| {
            var replaced = false;
            for (params.new_xact_entries) |nx| {
                if (nx.index == x.index) {
                    replaced = true;
                    break;
                }
            }
            if (!replaced) try xact_list.append(ms.gpa, x);
        }
        try xact_list.appendSlice(ms.gpa, params.new_xact_entries);
        std.mem.sort(format.XactEntry, xact_list.items, {}, struct {
            fn lessThan(_: void, a: format.XactEntry, b: format.XactEntry) bool {
                return a.index < b.index;
            }
        }.lessThan);
        const xact_objects = try xact_list.toOwnedSlice(ms.gpa);
        errdefer ms.gpa.free(xact_objects);

        const resolved_next_seq = @max(ms.next_seq_alloc, @max(ms.manifest.next_seq, params.next_seq));
        var candidate: format.Manifest = .{
            .system_id = ms.manifest.system_id,
            .epoch = ms.manifest.epoch,
            .generation = ms.manifest.generation + 1,
            .next_seq = resolved_next_seq,
            .checkpoint_lsn = new_checkpoint,
            .wal_end_lsn = @max(ms.manifest.wal_end_lsn, params.wal_end_lsn orelse ms.manifest.wal_end_lsn),
            .next_xid = params.next_xid orelse ms.manifest.next_xid,
            .relations = relations,
            .layers = layers,
            .wal_objects = wal_objects,
            .xact_objects = xact_objects,
        };
        try ms.commitCandidateLocked(&candidate);
        ms.next_seq_alloc = @max(ms.next_seq_alloc, ms.manifest.next_seq);
    }

    /// Atomically replaces `params.replaced_layers` with `params.compacted_layer` (if any),
    /// preserving any newer layers added since compaction started, and optionally prunes obsolete
    /// WAL objects and truncations.
    pub fn commitCompaction(ms: *ManifestStore, params: CompactionCommit) Error!void {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        if (ms.fenced.load(.acquire)) return error.Fenced;

        var layer_list: std.ArrayList(format.LayerEntry) = .empty;
        errdefer layer_list.deinit(ms.gpa);

        var inserted_compacted = false;
        for (ms.manifest.layers) |layer| {
            var is_replaced = false;
            for (params.replaced_layers) |rep| {
                if (layer.epoch == rep.epoch and layer.seq == rep.seq) {
                    is_replaced = true;
                    break;
                }
            }
            if (is_replaced) {
                if (!inserted_compacted) {
                    if (params.compacted_layer) |compacted| {
                        try layer_list.append(ms.gpa, compacted);
                    }
                    inserted_compacted = true;
                }
            } else {
                try layer_list.append(ms.gpa, layer);
            }
        }
        if (!inserted_compacted) {
            if (params.compacted_layer) |compacted| {
                try layer_list.append(ms.gpa, compacted);
            }
        }
        const layers = try layer_list.toOwnedSlice(ms.gpa);
        errdefer ms.gpa.free(layers);

        const relations = try cloneRelations(ms.gpa, ms.manifest.relations);
        errdefer freeRelations(ms.gpa, relations);

        if (params.prune_truncations_before_seq) |seq_limit| {
            for (relations) |*rel| {
                if (rel.truncations.len == 0) continue;
                var kept: std.ArrayList(format.Truncation) = .empty;
                errdefer kept.deinit(ms.gpa);
                for (rel.truncations) |t| {
                    var covered_by_older_layer = false;
                    if (t.seq < seq_limit) {
                        for (layers) |l| {
                            if (l.seq <= t.seq) {
                                covered_by_older_layer = true;
                                break;
                            }
                        }
                    } else {
                        covered_by_older_layer = true;
                    }
                    if (covered_by_older_layer) try kept.append(ms.gpa, t);
                }
                const new_truncs = try kept.toOwnedSlice(ms.gpa);
                ms.gpa.free(rel.truncations);
                rel.truncations = new_truncs;
            }
        }

        var wal_list: std.ArrayList(format.WalEntry) = .empty;
        errdefer wal_list.deinit(ms.gpa);
        for (ms.manifest.wal_objects) |w| {
            if (params.prune_wal_before_checkpoint and w.end_lsn <= ms.manifest.checkpoint_lsn) continue;
            try wal_list.append(ms.gpa, w);
        }
        const wal_objects = try wal_list.toOwnedSlice(ms.gpa);
        errdefer ms.gpa.free(wal_objects);

        const xact_objects = try ms.gpa.dupe(format.XactEntry, ms.manifest.xact_objects);
        errdefer ms.gpa.free(xact_objects);

        const resolved_next_seq = @max(ms.next_seq_alloc, @max(ms.manifest.next_seq, params.next_seq));
        var candidate: format.Manifest = .{
            .system_id = ms.manifest.system_id,
            .epoch = ms.manifest.epoch,
            .generation = ms.manifest.generation + 1,
            .next_seq = resolved_next_seq,
            .checkpoint_lsn = ms.manifest.checkpoint_lsn,
            .wal_end_lsn = ms.manifest.wal_end_lsn,
            .next_xid = ms.manifest.next_xid,
            .relations = relations,
            .layers = layers,
            .wal_objects = wal_objects,
            .xact_objects = xact_objects,
        };
        try ms.commitCandidateLocked(&candidate);
        ms.next_seq_alloc = @max(ms.next_seq_alloc, ms.manifest.next_seq);
    }

    fn commitCandidateLocked(ms: *ManifestStore, candidate: *format.Manifest) Error!void {
        const encoded = try candidate.encode(ms.gpa);
        defer ms.gpa.free(encoded);

        const new_etag = ms.blob_store.put(format.manifest_key, encoded, .{ .matches = ms.etag }) catch |err| switch (err) {
            error.PreconditionFailed => {
                ms.fenced.store(true, .release);
                return error.Fenced;
            },
            else => return err,
        };

        ms.manifest.deinit(ms.gpa);
        ms.manifest = candidate.*;
        candidate.* = .{
            .system_id = 0,
            .epoch = 0,
            .generation = 0,
            .next_seq = 0,
            .checkpoint_lsn = 0,
            .wal_end_lsn = 0,
            .next_xid = 0,
        };
        ms.etag = new_etag;
    }

    pub fn cloneLayers(ms: *ManifestStore, gpa: Allocator) Allocator.Error![]format.LayerEntry {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return try gpa.dupe(format.LayerEntry, ms.manifest.layers);
    }

    pub fn layerCount(ms: *ManifestStore) usize {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.manifest.layers.len;
    }

    pub fn cloneRelations(gpa: Allocator, src: []const format.RelationEntry) Allocator.Error![]format.RelationEntry {
        const dst = try gpa.alloc(format.RelationEntry, src.len);
        var init_count: usize = 0;
        errdefer {
            for (dst[0..init_count]) |rel| gpa.free(rel.truncations);
            gpa.free(dst);
        }
        for (src, 0..) |rel, i| {
            const truncs = try gpa.dupe(format.Truncation, rel.truncations);
            dst[i] = .{
                .relation = rel.relation,
                .blocks = rel.blocks,
                .created_seq = rel.created_seq,
                .truncations = truncs,
            };
            init_count += 1;
        }
        return dst;
    }

    pub fn freeRelations(gpa: Allocator, rels: []const format.RelationEntry) void {
        for (rels) |rel| gpa.free(rel.truncations);
        gpa.free(rels);
    }

    fn cloneManifest(gpa: Allocator, m: format.Manifest) Allocator.Error!format.Manifest {
        const relations = try cloneRelations(gpa, m.relations);
        errdefer freeRelations(gpa, relations);
        const layers = try gpa.dupe(format.LayerEntry, m.layers);
        errdefer gpa.free(layers);
        const wal_objects = try gpa.dupe(format.WalEntry, m.wal_objects);
        errdefer gpa.free(wal_objects);
        const xact_objects = try gpa.dupe(format.XactEntry, m.xact_objects);
        errdefer gpa.free(xact_objects);
        return .{
            .system_id = m.system_id,
            .epoch = m.epoch,
            .generation = m.generation,
            .next_seq = m.next_seq,
            .checkpoint_lsn = m.checkpoint_lsn,
            .wal_end_lsn = m.wal_end_lsn,
            .next_xid = m.next_xid,
            .relations = relations,
            .layers = layers,
            .wal_objects = wal_objects,
            .xact_objects = xact_objects,
        };
    }
};

const testing = std.testing;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const s3_client = @import("../s3/client.zig");
const s3_creds = @import("../s3/credentials.zig");
const s3_store = @import("../s3/store.zig");

test "epoch takeover fences a paused old writer" {
    var sim: @import("../sim.zig").Sim = .init(testing.allocator, 1);
    defer sim.deinit();

    var service: FakeS3 = .init(testing.allocator, sim.io(), 1);
    defer service.deinit();
    const sources = [_]s3_creds.Source{.{ .static = .{ .access_key = "key", .secret_key = "secret" } }};
    var provider: s3_creds.Provider = .init(testing.allocator, sim.io(), service.transport(), &sources);
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var client: s3_client.Client = .{
        .io = sim.io(),
        .gpa = testing.allocator,
        .transport = service.transport(),
        .endpoint = try .init(arena.allocator(), .{ .bucket = FakeS3.bucket, .url = "https://" ++ FakeS3.host }),
        .credentials = &provider,
    };
    const store = s3_store.store(&client);

    // Writer 1 initializes epoch 1.
    var w1: ManifestStore = try .create(testing.allocator, sim.io(), store, 1001, 3);
    defer w1.deinit();
    try testing.expectEqual(1, w1.epoch());
    try testing.expectError(error.AlreadyInitialized, ManifestStore.create(testing.allocator, sim.io(), store, 1001, 3));

    // Writer 1 commits a WAL entry under epoch 1.
    try w1.appendWalEntry(.{ .epoch = 1, .start_lsn = 0, .end_lsn = 100 });

    // Writer 2 takes over -> epoch 2.
    var w2: ManifestStore = try .openAndTakeOver(testing.allocator, sim.io(), store);
    defer w2.deinit();
    try testing.expectEqual(2, w2.epoch());

    // Paused writer 1 wakes up and tries to commit WAL or checkpoint -> fenced!
    try testing.expectError(error.Fenced, w1.appendWalEntry(.{ .epoch = 1, .start_lsn = 100, .end_lsn = 200 }));
    try testing.expect(w1.isFenced());
    try testing.expectError(error.Fenced, w1.commitCheckpoint(.{
        .next_seq = 5,
        .checkpoint_lsn = 100,
        .relations = &.{},
    }));

    // Writer 2 can still commit normally.
    try w2.appendWalEntry(.{ .epoch = 2, .start_lsn = 100, .end_lsn = 300 });
    var snap = try ManifestStore.readOnly(testing.allocator, store);
    defer snap.deinit(testing.allocator);
    try testing.expectEqual(2, snap.epoch);
    try testing.expectEqual(300, snap.wal_end_lsn);
    try testing.expectEqual(2, snap.wal_objects.len);
}
