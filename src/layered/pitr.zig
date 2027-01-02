//! Point-in-time recovery (PITR): inspect retained manifest history and restore a database (in
//! place, into a copy-on-write branch, or into a separate bucket) to a target timestamp or WAL LSN
//! (wave 096).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const Condition = blob_store_mod.Condition;
const encoding = @import("../encoding.zig");
const format = @import("format.zig");
const Lsn = @import("../page.zig").Lsn;
const manifest_mod = @import("manifest.zig");
const ManifestStore = manifest_mod.ManifestStore;
const wal_mod = @import("../wal.zig");
const Xid = @import("../transactions.zig").Xid;

pub const Error = manifest_mod.Error || error{
    PointInTimeNotFound,
    BranchAlreadyExists,
};

pub const HistoryPoint = struct {
    epoch: u64,
    generation: u64,
    timestamp_ns: i64,
    checkpoint_lsn: Lsn,
    wal_end_lsn: Lsn,
    next_xid: Xid,
    layer_count: usize,
    wal_object_count: usize,
};

pub const Target = union(enum) {
    time_ns: i64,
    lsn: Lsn,
};

pub const Destination = union(enum) {
    /// Overwrites `source_branch` (or `main` when `source_branch == null`) in place, bumping the
    /// bucket epoch so any concurrent writer is fenced.
    in_place,
    /// Forks a new copy-on-write branch `branches/<name>/manifest` inside the same bucket.
    branch: []const u8,
    /// Copies all required objects and writes a standalone root `manifest` into `BlobStore`.
    external_store: BlobStore,
};

pub const RestoreOptions = struct {
    source_branch: ?[]const u8 = null,
    destination: Destination = .in_place,
    record_history: bool = true,
};

pub const RestoreResult = struct {
    epoch: u64,
    generation: u64,
    checkpoint_lsn: Lsn,
    wal_end_lsn: Lsn,
    source_timestamp_ns: i64,
};

const LoadedSnapshot = struct {
    timestamp_ns: i64,
    manifest: format.Manifest,

    fn deinit(s: *LoadedSnapshot, gpa: Allocator) void {
        s.manifest.deinit(gpa);
    }
};

fn freeSnapshots(gpa: Allocator, snaps: *std.ArrayList(LoadedSnapshot)) void {
    for (snaps.items) |*s| s.deinit(gpa);
    snaps.deinit(gpa);
}

fn loadSortedSnapshots(
    gpa: Allocator,
    blob_store: BlobStore,
    branch: ?[]const u8,
) Error!std.ArrayList(LoadedSnapshot) {
    if (branch) |b| if (!format.isValidBranchName(b)) return error.InvalidBranchName;

    var prefix_buf: [128]u8 = undefined;
    const prefix = format.historyPrefix(&prefix_buf, branch);
    const listed = try blob_store.list(gpa, prefix);
    defer BlobStore.freeList(gpa, listed);

    var snaps: std.ArrayList(LoadedSnapshot) = .empty;
    errdefer freeSnapshots(gpa, &snaps);

    for (listed) |item| {
        if (format.parseHistoryKey(item.key) == null) continue;
        const obj = blob_store.get(gpa, item.key) catch |err| switch (err) {
            error.NotFound => continue,
            else => return err,
        };
        defer gpa.free(obj.bytes);

        const decoded = try format.HistorySnapshot.decode(gpa, obj.bytes);
        try snaps.append(gpa, .{
            .timestamp_ns = decoded.timestamp_ns,
            .manifest = decoded.manifest,
        });
    }

    std.mem.sort(LoadedSnapshot, snaps.items, {}, struct {
        fn lessThan(_: void, a: LoadedSnapshot, b: LoadedSnapshot) bool {
            if (a.manifest.epoch != b.manifest.epoch) return a.manifest.epoch < b.manifest.epoch;
            if (a.manifest.generation != b.manifest.generation) return a.manifest.generation < b.manifest.generation;
            return a.timestamp_ns < b.timestamp_ns;
        }
    }.lessThan);
    return snaps;
}

/// Lists all retained PITR history points for `branch` (`null` = `main`), ordered by commit.
pub fn listHistory(
    gpa: Allocator,
    blob_store: BlobStore,
    branch: ?[]const u8,
) Error![]HistoryPoint {
    var snaps = try loadSortedSnapshots(gpa, blob_store, branch);
    defer freeSnapshots(gpa, &snaps);

    const out = try gpa.alloc(HistoryPoint, snaps.items.len);
    for (snaps.items, 0..) |s, i| {
        out[i] = .{
            .epoch = s.manifest.epoch,
            .generation = s.manifest.generation,
            .timestamp_ns = s.timestamp_ns,
            .checkpoint_lsn = s.manifest.checkpoint_lsn,
            .wal_end_lsn = s.manifest.wal_end_lsn,
            .next_xid = s.manifest.next_xid,
            .layer_count = s.manifest.layers.len,
            .wal_object_count = s.manifest.wal_objects.len,
        };
    }
    return out;
}

pub fn restoreToTime(
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    target_time_ns: i64,
    options: RestoreOptions,
) Error!RestoreResult {
    return restore(gpa, io, blob_store, .{ .time_ns = target_time_ns }, options);
}

pub fn restoreToLsn(
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    target_lsn: Lsn,
    options: RestoreOptions,
) Error!RestoreResult {
    return restore(gpa, io, blob_store, .{ .lsn = target_lsn }, options);
}

pub fn restore(
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    target: Target,
    options: RestoreOptions,
) Error!RestoreResult {
    if (options.source_branch) |b| if (!format.isValidBranchName(b)) return error.InvalidBranchName;
    switch (options.destination) {
        .branch => |b| if (!format.isValidBranchName(b)) return error.InvalidBranchName,
        else => {},
    }

    var snaps = try loadSortedSnapshots(gpa, blob_store, options.source_branch);
    defer freeSnapshots(gpa, &snaps);

    // For LSN restores, also include the live manifest on `source_branch` if newer than snapshots.
    if (target == .lsn) {
        if (ManifestStore.readOnlyBranch(gpa, blob_store, options.source_branch)) |live_m| {
            var owned_live = live_m;
            errdefer owned_live.deinit(gpa);
            const is_dup = snaps.items.len > 0 and
                snaps.items[snaps.items.len - 1].manifest.epoch == owned_live.epoch and
                snaps.items[snaps.items.len - 1].manifest.generation == owned_live.generation;
            if (is_dup) {
                owned_live.deinit(gpa);
            } else {
                const now_ns: i64 = @intCast(Io.Clock.real.now(io).nanoseconds);
                try snaps.append(gpa, .{ .timestamp_ns = now_ns, .manifest = owned_live });
            }
        } else |err| switch (err) {
            error.NotInitialized => {},
            else => return err,
        }
    }

    return switch (target) {
        .time_ns => |t| restoreFromTimeSnapshots(gpa, io, blob_store, snaps.items, t, options),
        .lsn => |target_lsn| restoreFromLsnSnapshots(gpa, io, blob_store, snaps.items, target_lsn, options),
    };
}

fn restoreFromTimeSnapshots(
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    snaps: []const LoadedSnapshot,
    target_time_ns: i64,
    options: RestoreOptions,
) Error!RestoreResult {
    var chosen_idx: ?usize = null;
    for (snaps, 0..) |s, i| {
        if (s.timestamp_ns <= target_time_ns) {
            if (chosen_idx == null or s.timestamp_ns >= snaps[chosen_idx.?].timestamp_ns) {
                chosen_idx = i;
            }
        }
    }
    const idx = chosen_idx orelse return error.PointInTimeNotFound;
    var candidate = try snaps[idx].manifest.clone(gpa);
    defer candidate.deinit(gpa);

    return publishRestoredManifest(gpa, io, blob_store, &candidate, snaps[idx].timestamp_ns, null, options);
}

const TrimmedWalTail = struct {
    entry: format.WalEntry,
    raw_wal: []u8,
};

fn restoreFromLsnSnapshots(
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    snaps: []const LoadedSnapshot,
    target_lsn: Lsn,
    options: RestoreOptions,
) Error!RestoreResult {
    if (snaps.len == 0) return error.PointInTimeNotFound;

    // Pick the highest `checkpoint_lsn <= target_lsn`, using the latest snapshot at that checkpoint
    // so compacted layers remain reachable.
    var best_cp: ?Lsn = null;
    var base_idx: usize = 0;
    for (snaps, 0..) |s, i| {
        const cp = s.manifest.checkpoint_lsn;
        if (cp <= target_lsn) {
            if (best_cp == null or cp >= best_cp.?) {
                best_cp = cp;
                base_idx = i;
            }
        }
    }
    const anchor_cp = best_cp orelse return error.PointInTimeNotFound;
    const base_snap = snaps[base_idx];

    // Collect contiguous WAL entries starting at or covering `anchor_cp`.
    var wal_chain: std.ArrayList(format.WalEntry) = .empty;
    defer wal_chain.deinit(gpa);

    try wal_chain.appendSlice(gpa, base_snap.manifest.wal_objects);
    std.mem.sort(format.WalEntry, wal_chain.items, {}, walEntryLess);

    var chain_end = base_snap.manifest.wal_end_lsn;
    // Also stitch contiguous WAL objects from subsequent snapshots (e.g. WAL uploaded during the
    // next checkpoint) if `target_lsn > chain_end`!
    if (chain_end < target_lsn) {
        for (snaps[base_idx + 1 ..]) |later| {
            for (later.manifest.wal_objects) |w| {
                if (w.start_lsn <= chain_end and w.end_lsn > chain_end) {
                    try wal_chain.append(gpa, w);
                    chain_end = w.end_lsn;
                }
            }
        }
        // Also scan `wal/` objects in `blob_store` from the base epoch if any unreferenced WAL
        // batch sits right after `chain_end`.
        const listed_wal = try blob_store.list(gpa, "wal/");
        defer BlobStore.freeList(gpa, listed_wal);
        for (listed_wal) |item| {
            const parsed = format.parseWalKey(item.key) orelse continue;
            if (parsed.epoch == base_snap.manifest.epoch and
                parsed.start_lsn <= chain_end and
                parsed.end_lsn > chain_end)
            {
                try wal_chain.append(gpa, .{
                    .epoch = parsed.epoch,
                    .start_lsn = parsed.start_lsn,
                    .end_lsn = parsed.end_lsn,
                });
                chain_end = parsed.end_lsn;
            }
        }
        std.mem.sort(format.WalEntry, wal_chain.items, {}, walEntryLess);
    }

    // Materialize raw WAL stream `[stream_start .. stream_end)` covering `[anchor_cp .. ...)`.
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    var relevant_entries: std.ArrayList(format.WalEntry) = .empty;
    defer relevant_entries.deinit(gpa);

    var stream_start: ?Lsn = null;
    var stream_end: Lsn = anchor_cp;
    for (wal_chain.items) |entry| {
        if (entry.end_lsn <= anchor_cp) continue;
        if (stream_start == null) {
            if (entry.start_lsn > anchor_cp) return error.PointInTimeNotFound;
            stream_start = entry.start_lsn;
            stream_end = entry.start_lsn;
        }
        if (entry.start_lsn > stream_end) break;
        if (entry.end_lsn <= stream_end) continue;

        var key_buf: [64]u8 = undefined;
        const key = format.walKey(&key_buf, entry.epoch, entry.start_lsn, entry.end_lsn);
        const raw_obj = blob_store.get(gpa, key) catch |err| switch (err) {
            error.NotFound => break,
            else => return err,
        };
        defer gpa.free(raw_obj.bytes);

        const decoded = try format.WalObject.decode(raw_obj.bytes);
        if (decoded.system_id != base_snap.manifest.system_id) return error.Corrupt;

        const skip: usize = @intCast(stream_end - entry.start_lsn);
        try stream.appendSlice(gpa, decoded.data[skip..]);
        try relevant_entries.append(gpa, .{
            .epoch = entry.epoch,
            .start_lsn = stream_end,
            .end_lsn = entry.end_lsn,
        });
        // Note: keep original `entry` if `skip == 0`, otherwise we may need to upload a trimmed slice.
        relevant_entries.items[relevant_entries.items.len - 1] = entry;
        stream_end = entry.end_lsn;
        if (stream_end >= target_lsn and stream_end > anchor_cp + wal_mod.max_record_len) break;
    }

    const s_start = stream_start orelse return error.PointInTimeNotFound;
    const cut_lsn = try scanWalCutBoundary(
        base_snap.manifest.system_id,
        s_start,
        stream.items,
        anchor_cp,
        target_lsn,
    );

    var candidate = try base_snap.manifest.clone(gpa);
    defer candidate.deinit(gpa);

    // Rebuild `candidate.wal_objects` to end cleanly at `cut_lsn`.
    var final_wal: std.ArrayList(format.WalEntry) = .empty;
    defer final_wal.deinit(gpa);

    var trimmed_tail: ?TrimmedWalTail = null;
    defer if (trimmed_tail) |t| gpa.free(t.raw_wal);

    var covered_up_to: Lsn = s_start;
    for (relevant_entries.items) |entry| {
        if (entry.start_lsn >= cut_lsn) break;
        if (entry.end_lsn <= cut_lsn and entry.start_lsn >= covered_up_to) {
            try final_wal.append(gpa, entry);
            covered_up_to = entry.end_lsn;
        } else if (entry.end_lsn > cut_lsn) {
            const slice_from_lsn = @max(entry.start_lsn, covered_up_to);
            const stream_off_start: usize = @intCast(slice_from_lsn - s_start);
            const stream_off_end: usize = @intCast(cut_lsn - s_start);
            trimmed_tail = .{
                .entry = .{ .epoch = 0, .start_lsn = slice_from_lsn, .end_lsn = cut_lsn },
                .raw_wal = try gpa.dupe(u8, stream.items[stream_off_start..stream_off_end]),
            };
            covered_up_to = cut_lsn;
            break;
        }
    }

    gpa.free(candidate.wal_objects);
    candidate.wal_objects = try final_wal.toOwnedSlice(gpa);
    candidate.wal_end_lsn = cut_lsn;

    return publishRestoredManifest(
        gpa,
        io,
        blob_store,
        &candidate,
        base_snap.timestamp_ns,
        if (trimmed_tail) |*t| t else null,
        options,
    );
}

fn walEntryLess(_: void, a: format.WalEntry, b: format.WalEntry) bool {
    if (a.start_lsn != b.start_lsn) return a.start_lsn < b.start_lsn;
    return a.end_lsn < b.end_lsn;
}

const wal_header_len: usize = 10;

fn verifyWalRecord(system_id: u64, start_lsn: Lsn, bytes: []const u8) ?struct { len: u32, resource: u8, kind: u8 } {
    if (bytes.len < wal_header_len) return null;
    const len = std.mem.readInt(u32, bytes[0..4], .little);
    if (len < wal_header_len or len > wal_mod.max_record_len or bytes.len < len) return null;

    var crc: encoding.Crc32c = .init();
    crc.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, system_id)));
    crc.update(bytes[0..4]);
    crc.update(bytes[8..wal_header_len]);
    crc.update(bytes[wal_header_len..len]);
    crc.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, start_lsn)));

    const expected = std.mem.readInt(u32, bytes[4..8], .little);
    if (crc.final() != expected) return null;
    return .{ .len = len, .resource = bytes[8], .kind = bytes[9] };
}

fn scanWalCutBoundary(
    system_id: u64,
    stream_start: Lsn,
    stream: []const u8,
    checkpoint_lsn: Lsn,
    target_lsn: Lsn,
) Error!Lsn {
    if (checkpoint_lsn < stream_start) return error.PointInTimeNotFound;
    var offset: usize = @intCast(checkpoint_lsn - stream_start);
    if (offset >= stream.len) return error.PointInTimeNotFound;

    const first = verifyWalRecord(system_id, checkpoint_lsn, stream[offset..]) orelse return error.Corrupt;
    if (first.resource != @intFromEnum(wal_mod.Resource.wal) or first.kind != @intFromEnum(wal_mod.Kind.checkpoint)) {
        return error.Corrupt;
    }

    // Always include at least the anchor checkpoint record so `Wal.open` validates `redo`.
    var cut_lsn: Lsn = checkpoint_lsn + first.len;
    offset += first.len;

    while (offset < stream.len) {
        const rec_start = stream_start + offset;
        if (rec_start >= target_lsn) break;
        const rec = verifyWalRecord(system_id, rec_start, stream[offset..]) orelse break;
        const rec_end = rec_start + rec.len;
        if (rec_end > target_lsn) break;
        cut_lsn = rec_end;
        offset += rec.len;
    }
    return cut_lsn;
}

fn publishRestoredManifest(
    gpa: Allocator,
    io: Io,
    src_store: BlobStore,
    candidate: *format.Manifest,
    source_timestamp_ns: i64,
    trimmed_tail: ?*TrimmedWalTail,
    options: RestoreOptions,
) Error!RestoreResult {
    const dst_store: BlobStore = switch (options.destination) {
        .in_place, .branch => src_store,
        .external_store => |ext| ext,
    };

    const dst_branch: ?[]const u8 = switch (options.destination) {
        .in_place => options.source_branch,
        .branch => |b| b,
        .external_store => null,
    };

    var condition: Condition = .absent;
    var min_epoch: u64 = candidate.epoch + 1;
    var next_gen: u64 = 1;

    switch (options.destination) {
        .in_place => {
            var key_buf: [128]u8 = undefined;
            const key = format.branchManifestKey(&key_buf, dst_branch);
            if (dst_store.get(gpa, key)) |existing| {
                defer gpa.free(existing.bytes);
                var prev = try format.Manifest.decode(gpa, existing.bytes);
                defer prev.deinit(gpa);
                min_epoch = @max(min_epoch, prev.epoch + 1);
                next_gen = prev.generation + 1;
                condition = .{ .matches = existing.etag };
            } else |err| switch (err) {
                error.NotFound => condition = .absent,
                else => return err,
            }
        },
        .branch => |b| {
            var key_buf: [128]u8 = undefined;
            const key = format.branchManifestKey(&key_buf, b);
            if (dst_store.head(key)) |_| {
                return error.BranchAlreadyExists;
            } else |err| switch (err) {
                error.NotFound => {},
                else => return err,
            }
            condition = .absent;
        },
        .external_store => {
            if (dst_store.head(format.manifest_key)) |_| {
                return error.AlreadyInitialized;
            } else |err| switch (err) {
                error.NotFound => {},
                else => return err,
            }
            condition = .absent;
            try copyReferencedObjects(gpa, src_store, dst_store, candidate.*);
        },
    }

    const new_epoch = try ManifestStore.reserveBucketEpoch(
        gpa,
        dst_store,
        candidate.system_id,
        min_epoch,
        true,
    );
    candidate.epoch = new_epoch;
    candidate.generation = next_gen;

    if (trimmed_tail) |tail| {
        const wal_obj: format.WalObject = .{
            .system_id = candidate.system_id,
            .epoch = new_epoch,
            .start_lsn = tail.entry.start_lsn,
            .end_lsn = tail.entry.end_lsn,
            .data = tail.raw_wal,
        };
        const encoded_wal = try wal_obj.encode(gpa);
        defer gpa.free(encoded_wal);

        var wal_key_buf: [64]u8 = undefined;
        const wal_key = format.walKey(&wal_key_buf, new_epoch, tail.entry.start_lsn, tail.entry.end_lsn);
        _ = try dst_store.put(wal_key, encoded_wal, .none);

        const old_list = candidate.wal_objects;
        const new_list = try gpa.alloc(format.WalEntry, old_list.len + 1);
        @memcpy(new_list[0..old_list.len], old_list);
        new_list[old_list.len] = .{
            .epoch = new_epoch,
            .start_lsn = tail.entry.start_lsn,
            .end_lsn = tail.entry.end_lsn,
        };
        gpa.free(old_list);
        candidate.wal_objects = new_list;
    }

    const encoded_manifest = try candidate.encode(gpa);
    defer gpa.free(encoded_manifest);

    var dst_key_buf: [128]u8 = undefined;
    const dst_key = format.branchManifestKey(&dst_key_buf, dst_branch);
    _ = dst_store.put(dst_key, encoded_manifest, condition) catch |err| switch (err) {
        error.PreconditionFailed => return switch (options.destination) {
            .branch => error.BranchAlreadyExists,
            .external_store => error.AlreadyInitialized,
            .in_place => error.Fenced,
        },
        else => return err,
    };

    if (options.record_history) {
        try ManifestStore.writeHistorySnapshot(gpa, io, dst_store, dst_branch, candidate.*);
    }

    return .{
        .epoch = candidate.epoch,
        .generation = candidate.generation,
        .checkpoint_lsn = candidate.checkpoint_lsn,
        .wal_end_lsn = candidate.wal_end_lsn,
        .source_timestamp_ns = source_timestamp_ns,
    };
}

fn copyReferencedObjects(
    gpa: Allocator,
    src: BlobStore,
    dst: BlobStore,
    m: format.Manifest,
) blob_store_mod.Error!void {
    for (m.layers) |l| {
        var buf: [48]u8 = undefined;
        try copyBlobIfMissing(gpa, src, dst, format.layerKey(&buf, l.epoch, l.seq));
    }
    for (m.wal_objects) |w| {
        var buf: [64]u8 = undefined;
        try copyBlobIfMissing(gpa, src, dst, format.walKey(&buf, w.epoch, w.start_lsn, w.end_lsn));
    }
    for (m.xact_objects) |x| {
        var buf: [48]u8 = undefined;
        try copyBlobIfMissing(gpa, src, dst, format.xactKey(&buf, x.epoch, x.seq, x.index));
    }
}

fn copyBlobIfMissing(gpa: Allocator, src: BlobStore, dst: BlobStore, key: []const u8) blob_store_mod.Error!void {
    if (dst.head(key)) |_| return else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }
    const obj = try src.get(gpa, key);
    defer gpa.free(obj.bytes);
    _ = dst.put(key, obj.bytes, .absent) catch |err| switch (err) {
        error.PreconditionFailed => {},
        else => return err,
    };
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

fn pitrDbOptions(bs: BlobStore, branch: ?[]const u8) database_mod.Options {
    return .{
        .cache_size = 16 * page_size,
        .segment_blocks = 4,
        .wal = .{ .segment_size = 32_768, .buffer_size = 2 * wal_mod.max_record_len },
        .s3 = .{
            .blob_store = bs,
            .commit_durability = .remote,
            .disk_cache_size = 0,
            .branch = branch,
            .record_history = true,
            .pitr_retention = .fromSeconds(3600),
        },
    };
}

test "wave 096: point-in-time recovery restores exact recorded SQL states by timestamp and mid-WAL LSN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var sim: Sim = .init(testing.allocator, 960);
    defer sim.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, sim.io());
    defer blobs.deinit();
    const bs = blobs.store();

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    try Database.create(sim.io(), testing.allocator, &diag, sim.files(), pitrDbOptions(bs, null));

    var t1_ns: i64 = 0;
    var t2_ns: i64 = 0;
    var t3_ns: i64 = 0;
    var lsn_after_row2: Lsn = 0;

    {
        var db: Database = undefined;
        try db.open(sim.io(), testing.allocator, &diag, sim.files(), pitrDbOptions(bs, null));
        defer db.close();

        // State 1 (t1): table created + row 1 inserted, checkpointed.
        _ = try execSql(sim.io(), &db, &diag, arena.allocator(), "create table ledger (id int, amount int, note text)");
        _ = try execSql(sim.io(), &db, &diag, arena.allocator(), "insert into ledger values (1, 100, 'opening')");
        try db.checkpoint(&diag);
        t1_ns = @intCast(Io.Clock.real.now(sim.io()).nanoseconds);

        // Advance clock 10 seconds -> State 2 (t2): row 2 inserted via WAL (NO checkpoint!), record exact WAL LSN!
        try sim.io().sleep(.fromSeconds(10), .awake);
        _ = try execSql(sim.io(), &db, &diag, arena.allocator(), "insert into ledger values (2, 250, 'deposit')");
        lsn_after_row2 = db.wal.end();
        t2_ns = @intCast(Io.Clock.real.now(sim.io()).nanoseconds);

        // Immediately insert row 3 in the SAME checkpoint interval (before checkpoint), then advance 10s & checkpoint!
        try sim.io().sleep(.fromSeconds(10), .awake);
        _ = try execSql(sim.io(), &db, &diag, arena.allocator(), "insert into ledger values (3, 500, 'bonus')");
        try db.checkpoint(&diag);
        t3_ns = @intCast(Io.Clock.real.now(sim.io()).nanoseconds);

        // Advance clock 10 seconds -> accidental destructive DELETE + checkpoint + compaction + GC!
        try sim.io().sleep(.fromSeconds(10), .awake);
        _ = try execSql(sim.io(), &db, &diag, arena.allocator(), "delete from ledger");
        try db.checkpoint(&diag);
        _ = try db.compactIfNeeded();

        // Run GC with 1-hour retention: MUST preserve all PITR states!
        const now_ns: i64 = @intCast(Io.Clock.real.now(sim.io()).nanoseconds);
        const ms = &db.store.layered.manifest;
        _ = try compact.collectGarbageWithOptions(testing.allocator, bs, ms, std.math.maxInt(u64), .{
            .retention_ns = 3600 * 1_000_000_000,
            .now_ns = now_ns,
        });
    }

    try testing.expect(t1_ns < t2_ns and t2_ns < t3_ns);

    const history = try listHistory(testing.allocator, bs, null);
    defer testing.allocator.free(history);
    try testing.expect(history.len >= 4);

    // 1. Restore to t1 (+2s) into branch `pitr_t1` -> must see ONLY row 1!
    _ = try restoreToTime(testing.allocator, sim.io(), bs, t1_ns + 2_000_000_000, .{
        .destination = .{ .branch = "pitr_t1" },
    });
    {
        var sim_r1: Sim = .init(testing.allocator, 961);
        defer sim_r1.deinit();
        var db_r1: Database = undefined;
        try db_r1.open(sim_r1.io(), testing.allocator, &diag, sim_r1.files(), pitrDbOptions(bs, "pitr_t1"));
        defer db_r1.close();

        const rows = try execSql(sim_r1.io(), &db_r1, &diag, arena.allocator(), "select id, amount, note from ledger order by id");
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqualStrings("1|100|opening", rows[0]);
    }

    // 2. Restore by exact mid-WAL LSN `lsn_after_row2` into an external bucket -> must see rows 1 and 2 (not 3, not delete)!
    var ext_blobs: MemoryBlobStore = .init(testing.allocator, sim.io());
    defer ext_blobs.deinit();
    _ = try restoreToLsn(testing.allocator, sim.io(), bs, lsn_after_row2, .{
        .destination = .{ .external_store = ext_blobs.store() },
    });
    {
        var sim_r2: Sim = .init(testing.allocator, 962);
        defer sim_r2.deinit();
        var db_r2: Database = undefined;
        try db_r2.open(sim_r2.io(), testing.allocator, &diag, sim_r2.files(), pitrDbOptions(ext_blobs.store(), null));
        defer db_r2.close();

        const rows = try execSql(sim_r2.io(), &db_r2, &diag, arena.allocator(), "select id, amount, note from ledger order by id");
        try testing.expectEqual(@as(usize, 2), rows.len);
        try testing.expectEqualStrings("1|100|opening", rows[0]);
        try testing.expectEqualStrings("2|250|deposit", rows[1]);
    }

    // 3. Restore `main` in-place to t3 (right before the accidental DELETE) -> must recover all 3 rows!
    _ = try restoreToTime(testing.allocator, sim.io(), bs, t3_ns, .{
        .destination = .in_place,
    });
    {
        var sim_r3: Sim = .init(testing.allocator, 963);
        defer sim_r3.deinit();
        var db_r3: Database = undefined;
        try db_r3.open(sim_r3.io(), testing.allocator, &diag, sim_r3.files(), pitrDbOptions(bs, null));
        defer db_r3.close();

        const rows = try execSql(sim_r3.io(), &db_r3, &diag, arena.allocator(), "select id, amount, note from ledger order by id");
        try testing.expectEqual(@as(usize, 3), rows.len);
        try testing.expectEqualStrings("1|100|opening", rows[0]);
        try testing.expectEqualStrings("2|250|deposit", rows[1]);
        try testing.expectEqualStrings("3|500|bonus", rows[2]);
    }
}
