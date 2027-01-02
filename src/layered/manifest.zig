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
    ReadOnly,
    AlreadyInitialized,
    NotInitialized,
    InvalidBranchName,
};

pub const OpenOptions = struct {
    branch: ?[]const u8 = null,
    record_history: bool = false,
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
    branch_buf: [format.max_branch_name_len]u8 = undefined,
    branch_len: u8 = 0,
    record_history: bool = false,
    read_only: bool = false,

    /// Creates a new database manifest in an empty bucket (`If-None-Match: *`).
    pub fn create(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        system_id: u64,
        next_xid: Xid,
    ) Error!ManifestStore {
        return createWithOptions(gpa, io, blob_store, system_id, next_xid, .{});
    }

    pub fn createWithOptions(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        system_id: u64,
        next_xid: Xid,
        options: OpenOptions,
    ) Error!ManifestStore {
        var branch_buf: [format.max_branch_name_len]u8 = undefined;
        var branch_len: u8 = 0;
        if (options.branch) |b| {
            if (!format.isValidBranchName(b)) return error.InvalidBranchName;
            @memcpy(branch_buf[0..b.len], b);
            branch_len = @intCast(b.len);
        }

        const initial_epoch = try reserveBucketEpoch(gpa, blob_store, system_id, 1, options.branch != null);
        var m: format.Manifest = .{
            .system_id = system_id,
            .epoch = initial_epoch,
            .generation = 1,
            .next_seq = 1,
            .checkpoint_lsn = 0,
            .wal_end_lsn = 0,
            .next_xid = next_xid,
        };
        errdefer m.deinit(gpa);

        const encoded = try m.encode(gpa);
        defer gpa.free(encoded);

        var key_buf: [128]u8 = undefined;
        const key = format.branchManifestKey(&key_buf, options.branch);
        const etag = blob_store.put(key, encoded, .absent) catch |err| switch (err) {
            error.PreconditionFailed => return error.AlreadyInitialized,
            else => return err,
        };

        if (options.record_history) {
            try writeHistorySnapshot(gpa, io, blob_store, options.branch, m);
        }

        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .manifest = m,
            .etag = etag,
            .next_seq_alloc = m.next_seq,
            .branch_buf = branch_buf,
            .branch_len = branch_len,
            .record_history = options.record_history,
        };
    }

    /// Opens an existing manifest and fences any previous writer by bumping the epoch via CAS.
    pub fn openAndTakeOver(gpa: Allocator, io: Io, blob_store: BlobStore) Error!ManifestStore {
        return openAndTakeOverWithOptions(gpa, io, blob_store, .{});
    }

    pub fn openAndTakeOverWithOptions(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        options: OpenOptions,
    ) Error!ManifestStore {
        var branch_buf: [format.max_branch_name_len]u8 = undefined;
        var branch_len: u8 = 0;
        if (options.branch) |b| {
            if (!format.isValidBranchName(b)) return error.InvalidBranchName;
            @memcpy(branch_buf[0..b.len], b);
            branch_len = @intCast(b.len);
        }

        var key_buf: [128]u8 = undefined;
        const key = format.branchManifestKey(&key_buf, options.branch);
        const obj = blob_store.get(gpa, key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        defer gpa.free(obj.bytes);

        var m = try format.Manifest.decode(gpa, obj.bytes);
        errdefer m.deinit(gpa);

        // Ensure the prior committed manifest state is present in history if history is enabled.
        if (options.record_history) {
            try writeHistorySnapshot(gpa, io, blob_store, options.branch, m);
        }

        m.epoch = try reserveBucketEpoch(gpa, blob_store, m.system_id, m.epoch + 1, options.branch != null);
        m.generation += 1;

        const encoded = try m.encode(gpa);
        defer gpa.free(encoded);

        const new_etag = blob_store.put(key, encoded, .{ .matches = obj.etag }) catch |err| switch (err) {
            error.PreconditionFailed => return error.Fenced,
            else => return err,
        };

        if (options.record_history) {
            try writeHistorySnapshot(gpa, io, blob_store, options.branch, m);
        }

        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .manifest = m,
            .etag = new_etag,
            .next_seq_alloc = m.next_seq,
            .branch_buf = branch_buf,
            .branch_len = branch_len,
            .record_history = options.record_history,
        };
    }

    /// Opens an existing manifest in read-only replica mode without bumping the epoch or fencing the active writer.
    pub fn openReadOnly(gpa: Allocator, io: Io, blob_store: BlobStore) Error!ManifestStore {
        return openReadOnlyWithOptions(gpa, io, blob_store, .{});
    }

    pub fn openReadOnlyWithOptions(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        options: OpenOptions,
    ) Error!ManifestStore {
        var branch_buf: [format.max_branch_name_len]u8 = undefined;
        var branch_len: u8 = 0;
        if (options.branch) |b| {
            if (!format.isValidBranchName(b)) return error.InvalidBranchName;
            @memcpy(branch_buf[0..b.len], b);
            branch_len = @intCast(b.len);
        }

        var key_buf: [128]u8 = undefined;
        const key = format.branchManifestKey(&key_buf, options.branch);
        const obj = blob_store.get(gpa, key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        defer gpa.free(obj.bytes);

        const m = try format.Manifest.decode(gpa, obj.bytes);
        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .manifest = m,
            .etag = obj.etag,
            .next_seq_alloc = m.next_seq,
            .branch_buf = branch_buf,
            .branch_len = branch_len,
            .record_history = false,
            .read_only = true,
        };
    }

    /// Polls the bucket manifest ETag and reloads `manifest` if a newer commit was published.
    /// Returns `true` when the manifest changed. Never modifies S3 or bumps the epoch.
    pub fn refreshReadOnly(ms: *ManifestStore) Error!bool {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);

        var key_buf: [128]u8 = undefined;
        const key = format.branchManifestKey(&key_buf, ms.branchName());
        const info = ms.blob_store.head(key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        if (info.etag.eql(ms.etag)) return false;

        const obj = ms.blob_store.get(ms.gpa, key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        defer ms.gpa.free(obj.bytes);

        const updated = try format.Manifest.decode(ms.gpa, obj.bytes);
        ms.manifest.deinit(ms.gpa);
        ms.manifest = updated;
        ms.etag = obj.etag;
        ms.next_seq_alloc = updated.next_seq;
        return true;
    }

    /// Reads the manifest without modifying or taking over the epoch.
    pub fn readOnly(gpa: Allocator, blob_store: BlobStore) Error!format.Manifest {
        return readOnlyBranch(gpa, blob_store, null);
    }

    pub fn readOnlyBranch(gpa: Allocator, blob_store: BlobStore, branch: ?[]const u8) Error!format.Manifest {
        if (branch) |b| if (!format.isValidBranchName(b)) return error.InvalidBranchName;
        var key_buf: [128]u8 = undefined;
        const key = format.branchManifestKey(&key_buf, branch);
        const obj = blob_store.get(gpa, key) catch |err| switch (err) {
            error.NotFound => return error.NotInitialized,
            else => return err,
        };
        defer gpa.free(obj.bytes);
        return try format.Manifest.decode(gpa, obj.bytes);
    }

    pub fn branchName(ms: *const ManifestStore) ?[]const u8 {
        if (ms.branch_len == 0) return null;
        return ms.branch_buf[0..ms.branch_len];
    }

    /// Allocates a strictly unique writer epoch across the entire bucket (`main` + all branches).
    pub fn reserveBucketEpoch(
        gpa: Allocator,
        blob_store: BlobStore,
        system_id: u64,
        min_epoch: u64,
        force_persist: bool,
    ) Error!u64 {
        while (true) {
            const existing = blob_store.get(gpa, format.epochs_key) catch |err| switch (err) {
                error.NotFound => null,
                else => return err,
            };
            if (existing) |obj| {
                defer gpa.free(obj.bytes);
                const counter = try format.EpochCounter.decode(obj.bytes);
                if (counter.system_id != system_id) return error.Corrupt;
                const allocated = @max(counter.max_epoch + 1, min_epoch);
                const updated: format.EpochCounter = .{ .system_id = system_id, .max_epoch = allocated };
                var buf: [format.EpochCounter.len]u8 = undefined;
                updated.encode(&buf);
                _ = blob_store.put(format.epochs_key, &buf, .{ .matches = obj.etag }) catch |err| switch (err) {
                    error.PreconditionFailed => continue,
                    else => return err,
                };
                return allocated;
            }

            if (!force_persist) return min_epoch;

            var max_seen: u64 = 0;
            if (readOnlyBranch(gpa, blob_store, null)) |main_m| {
                var mm = main_m;
                defer mm.deinit(gpa);
                max_seen = @max(max_seen, mm.epoch);
            } else |err| switch (err) {
                error.NotInitialized => {},
                else => return err,
            }

            const branch_objs = try blob_store.list(gpa, "branches/");
            defer BlobStore.freeList(gpa, branch_objs);
            for (branch_objs) |item| {
                const b = format.parseBranchManifestKey(item.key) orelse continue;
                var bm = readOnlyBranch(gpa, blob_store, b) catch |err| switch (err) {
                    error.NotInitialized => continue,
                    else => return err,
                };
                defer bm.deinit(gpa);
                max_seen = @max(max_seen, bm.epoch);
            }

            const allocated = @max(max_seen + 1, min_epoch);
            const initial: format.EpochCounter = .{ .system_id = system_id, .max_epoch = allocated };
            var buf: [format.EpochCounter.len]u8 = undefined;
            initial.encode(&buf);
            _ = blob_store.put(format.epochs_key, &buf, .absent) catch |err| switch (err) {
                error.PreconditionFailed => continue,
                else => return err,
            };
            return allocated;
        }
    }

    pub fn writeHistorySnapshot(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        branch: ?[]const u8,
        m: format.Manifest,
    ) Error!void {
        const now_ns: i64 = @intCast(Io.Clock.real.now(io).nanoseconds);
        const snap: format.HistorySnapshot = .{
            .timestamp_ns = now_ns,
            .manifest = m,
        };
        const encoded = try snap.encode(gpa);
        defer gpa.free(encoded);

        var key_buf: [192]u8 = undefined;
        const key = format.historyKey(&key_buf, branch, m.epoch, m.generation);
        _ = blob_store.put(key, encoded, .absent) catch |err| switch (err) {
            error.PreconditionFailed => {},
            else => return err,
        };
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

    pub fn generation(ms: *ManifestStore) u64 {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.manifest.generation;
    }

    pub fn checkpointLsn(ms: *ManifestStore) Lsn {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.manifest.checkpoint_lsn;
    }

    pub fn walEndLsn(ms: *ManifestStore) Lsn {
        ms.mutex.lockUncancelable(ms.io);
        defer ms.mutex.unlock(ms.io);
        return ms.manifest.wal_end_lsn;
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
        if (ms.read_only) return error.ReadOnly;

        const encoded = try candidate.encode(ms.gpa);
        defer ms.gpa.free(encoded);

        var key_buf: [128]u8 = undefined;
        const key = format.branchManifestKey(&key_buf, ms.branchName());
        const new_etag = ms.blob_store.put(key, encoded, .{ .matches = ms.etag }) catch |err| switch (err) {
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

        if (ms.record_history) {
            try writeHistorySnapshot(ms.gpa, ms.io, ms.blob_store, ms.branchName(), ms.manifest);
        }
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

test "branch epoch reservation, history snapshots, and read-only refresh" {
    var blobs: blob_store_mod.MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const bs = blobs.store();

    var main_ms: ManifestStore = try .createWithOptions(testing.allocator, testing.io, bs, 77, 3, .{
        .record_history = true,
    });
    defer main_ms.deinit();
    try testing.expectEqual(1, main_ms.epoch());

    var replica: ManifestStore = try .openReadOnly(testing.allocator, testing.io, bs);
    defer replica.deinit();
    try testing.expectEqual(false, try replica.refreshReadOnly());
    try testing.expectError(error.ReadOnly, replica.appendWalEntry(.{ .epoch = 1, .start_lsn = 0, .end_lsn = 10 }));

    try main_ms.appendWalEntry(.{ .epoch = 1, .start_lsn = 0, .end_lsn = 64 });
    try testing.expectEqual(true, try replica.refreshReadOnly());
    try testing.expectEqual(64, replica.walEndLsn());
    try testing.expectEqual(false, try replica.refreshReadOnly());

    // Branch manifest allocates unique bucket-wide epoch without colliding with main.
    var branch_ms: ManifestStore = try .createWithOptions(testing.allocator, testing.io, bs, 77, 3, .{
        .branch = "dev",
        .record_history = true,
    });
    defer branch_ms.deinit();
    try testing.expect(branch_ms.epoch() > main_ms.epoch());

    const hist = try bs.list(testing.allocator, "history/");
    defer BlobStore.freeList(testing.allocator, hist);
    try testing.expectEqual(2, hist.len);

    const branch_hist = try bs.list(testing.allocator, "branches/dev/history/");
    defer BlobStore.freeList(testing.allocator, branch_hist);
    try testing.expectEqual(1, branch_hist.len);
}
