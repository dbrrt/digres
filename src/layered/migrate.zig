//! Backend migration between local directory storage and S3 layered storage, with full end-to-end
//! cryptographic checksum verification in both directions (wave 098).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const Control = @import("../control.zig").Control;
const Database = @import("../database.zig").Database;
const database_mod = @import("../database.zig");
const Diagnostics = @import("../diag.zig").Diagnostics;
const SqlError = @import("../diag.zig").Error;
const files_mod = @import("../files.zig");
const Files = files_mod.Files;
const format = @import("format.zig");
const layer_mod = @import("layer.zig");
const BuiltLayer = layer_mod.BuiltLayer;
const LayerBuilder = layer_mod.LayerBuilder;
const LayerReader = layer_mod.LayerReader;
const Lsn = @import("../page.zig").Lsn;
const ManifestStore = @import("manifest.zig").ManifestStore;
const Page = @import("../page.zig").Page;
const page_store_mod = @import("../page_store.zig");
const Fork = page_store_mod.Fork;
const LocalPageStore = page_store_mod.LocalPageStore;
const Relation = page_store_mod.Relation;
const Sim = @import("../sim.zig").Sim;
const LayeredPageStore = @import("store.zig").LayeredPageStore;
const first_xid = @import("../transactions.zig").first_xid;
const Xid = @import("../transactions.zig").Xid;
const wal_mod = @import("../wal.zig");
const Wal = wal_mod.Wal;
const wal_upload = @import("wal_upload.zig");
const xact_mod = @import("xact.zig");

pub const Checksum = [Sha256.digest_length]u8;

const checksum_magic = "DGRSMIG\x01";
const base_directory = "base";
const xact_words_len = 8192;
const xact_ids_per_segment: u64 = xact_words_len * 64;
const xact_segment_file_len: usize = 4 + xact_words_len * 8;

pub const MigrationStats = struct {
    system_id: u64,
    checkpoint_lsn: Lsn,
    next_xid: Xid,
    relations_copied: u32,
    blocks_copied: u64,
    non_zero_pages_copied: u64,
    xact_segments_copied: u32,
    wal_bytes_copied: u64,
    checksum: Checksum,
};

pub const LocalToS3Options = struct {
    /// Target S3 branch (`null` = `main`).
    branch: ?[]const u8 = null,
    /// Record an initial PITR history snapshot on the migrated S3 database.
    record_history: bool = false,
    /// Storage/WAL options used when opening the local database for checkpoint/verification.
    db_options: database_mod.Options = .{},
    /// Re-read the migrated S3 database and verify its SHA-256 checksum matches the local source.
    verify_checksum: bool = true,
};

pub const S3ToLocalOptions = struct {
    /// Source S3 branch (`null` = `main`).
    branch: ?[]const u8 = null,
    /// Storage/WAL options used for the target local directory (such as `segment_blocks` and WAL size).
    db_options: database_mod.Options = .{},
    /// Verify the migrated local database SHA-256 checksum matches the S3 source.
    verify_checksum: bool = true,
};

fn xactSegmentCount(next_xid: Xid) u32 {
    if (next_xid <= first_xid) return 0;
    return @intCast((next_xid - 1) / xact_ids_per_segment + 1);
}

fn parseBaseSegment0Name(name: []const u8) ?Relation {
    // Segment > 0 files have `.N` suffixes; segment 0 always exists for every live relation.
    if (std.mem.indexOfScalar(u8, name, '.') != null) return null;
    var fork: Fork = .main;
    var id_str = name;
    if (std.mem.endsWith(u8, name, "_fsm")) {
        fork = .free_space;
        id_str = name[0 .. name.len - 4];
    } else if (std.mem.endsWith(u8, name, "_vm")) {
        fork = .visibility;
        id_str = name[0 .. name.len - 3];
    }
    if (id_str.len == 0) return null;
    const id = std.fmt.parseInt(u32, id_str, 10) catch return null;
    return .{ .id = id, .fork = fork };
}

fn relationLessThan(_: void, a: Relation, b: Relation) bool {
    if (a.id != b.id) return a.id < b.id;
    return @intFromEnum(a.fork) < @intFromEnum(b.fork);
}

fn relationEntryLessThan(_: void, a: format.RelationEntry, b: format.RelationEntry) bool {
    return relationLessThan({}, a.relation, b.relation);
}

fn discoverLocalRelations(gpa: Allocator, files: Files) (files_mod.Error || error{OutOfMemory})![]Relation {
    const names = files.list(gpa, base_directory) catch |err| switch (err) {
        error.FileNotFound => return try gpa.alloc(Relation, 0),
        else => return err,
    };
    defer Files.freeList(gpa, names);

    var list: std.ArrayList(Relation) = .empty;
    errdefer list.deinit(gpa);
    for (names) |name| {
        if (parseBaseSegment0Name(name)) |rel| {
            try list.append(gpa, rel);
        }
    }
    std.mem.sort(Relation, list.items, {}, relationLessThan);
    return try list.toOwnedSlice(gpa);
}

fn hashInt(hasher: *Sha256, comptime T: type, value: T) void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    hasher.update(&buf);
}

fn computeCleanOpenLocalChecksum(
    gpa: Allocator,
    diag: *Diagnostics,
    files: Files,
    db: *Database,
) SqlError!Checksum {
    var hasher = Sha256.init(.{});
    hasher.update(checksum_magic);
    hashInt(&hasher, u64, db.control.system_id);
    hashInt(&hasher, u64, db.control.next_xid);

    const xact_count = xactSegmentCount(db.control.next_xid);
    hashInt(&hasher, u32, xact_count);
    for (0..xact_count) |idx| {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, xact_mod.directory ++ "/{x:0>8}", .{idx}) catch unreachable;
        const bytes = files.readAlloc(gpa, path) catch |err| switch (err) {
            error.OutOfMemory => return diag.outOfMemory(),
            else => return diag.fail(.io_error, "could not read \"{s}\": {t}", .{ path, err }),
        };
        defer gpa.free(bytes);
        if (bytes.len != xact_segment_file_len) {
            return diag.fail(.data_corrupted, "commit-log segment \"{s}\" has invalid size", .{path});
        }
        hashInt(&hasher, u32, @intCast(idx));
        hasher.update(bytes);
    }

    const relations = discoverLocalRelations(gpa, files) catch |err| switch (err) {
        error.OutOfMemory => return diag.outOfMemory(),
        else => return diag.fail(.io_error, "could not list local relations: {t}", .{err}),
    };
    defer gpa.free(relations);

    hashInt(&hasher, u32, @intCast(relations.len));
    const ps = db.store.store();
    var page: Page = undefined;
    for (relations) |rel| {
        const blocks = ps.blockCount(rel) catch |err| return mapPageError(diag, err);
        hashInt(&hasher, u32, rel.id);
        hashInt(&hasher, u8, @intFromEnum(rel.fork));
        hashInt(&hasher, u32, blocks);
        for (0..blocks) |blk| {
            const block: u32 = @intCast(blk);
            ps.read(.{ .relation = rel, .block = block }, &page) catch |err| return mapPageError(diag, err);
            hasher.update(&page.bytes);
        }
    }

    var digest: Checksum = undefined;
    hasher.final(&digest);
    return digest;
}

/// Computes the canonical SHA-256 checksum of a local database directory (recovering any unapplied
/// WAL records to a clean checkpoint first).
pub fn computeLocalChecksum(
    io: Io,
    gpa: Allocator,
    diag: *Diagnostics,
    files: Files,
    options: database_mod.Options,
) SqlError!Checksum {
    var local_opts = options;
    local_opts.s3 = null;

    var db: Database = undefined;
    try db.open(io, gpa, diag, files, local_opts);
    defer db.close();

    if (db.wal.sizeSinceCheckpoint() > 0) {
        try db.checkpoint(diag);
    }
    return try computeCleanOpenLocalChecksum(gpa, diag, files, &db);
}

/// Computes the canonical SHA-256 checksum of an S3 database (or branch) completely read-only
/// without advancing the S3 manifest epoch or fencing an active S3 writer.
pub fn computeS3Checksum(
    io: Io,
    gpa: Allocator,
    diag: *Diagnostics,
    blob_store: BlobStore,
    branch: ?[]const u8,
    options: database_mod.Options,
) SqlError!Checksum {
    var scratch: Sim = .init(gpa, 0x5333_4d49_4752_4154);
    defer scratch.deinit();

    const stats = try materializeS3IntoLocalFiles(io, gpa, diag, blob_store, scratch.files(), branch, options);
    return stats.checksum;
}

/// Copies a local database directory into an uninitialized S3 bucket (or branch) and verifies
/// end-to-end cryptographic checksum equality.
pub fn migrateLocalToS3(
    io: Io,
    gpa: Allocator,
    diag: *Diagnostics,
    local_files: Files,
    blob_store: BlobStore,
    options: LocalToS3Options,
) SqlError!MigrationStats {
    var local_opts = options.db_options;
    local_opts.s3 = null;

    var system_id: u64 = 0;
    var checkpoint_lsn: Lsn = 0;
    var wal_end_lsn: Lsn = 0;
    var next_xid: Xid = first_xid;
    var src_checksum: Checksum = undefined;

    var builder: LayerBuilder = .init(gpa);
    defer builder.deinit();

    var relation_entries: std.ArrayList(format.RelationEntry) = .empty;
    defer relation_entries.deinit(gpa);

    var xact_buffers: std.ArrayList([]u8) = .empty;
    defer {
        for (xact_buffers.items) |buf| gpa.free(buf);
        xact_buffers.deinit(gpa);
    }

    var wal_raw: []u8 = &.{};
    defer if (wal_raw.len > 0) gpa.free(wal_raw);

    var blocks_copied: u64 = 0;
    var non_zero_pages_copied: u64 = 0;
    var min_lsn: Lsn = std.math.maxInt(Lsn);
    var max_lsn: Lsn = 0;

    {
        var db: Database = undefined;
        try db.open(io, gpa, diag, local_files, local_opts);
        defer db.close();

        if (db.wal.sizeSinceCheckpoint() > 0) {
            try db.checkpoint(diag);
        }

        src_checksum = try computeCleanOpenLocalChecksum(gpa, diag, local_files, &db);
        system_id = db.control.system_id;
        checkpoint_lsn = db.control.checkpoint;
        wal_end_lsn = db.wal.end();
        next_xid = db.control.next_xid;

        wal_raw = db.wal.readRange(gpa, checkpoint_lsn, wal_end_lsn) catch |err| switch (err) {
            error.OutOfMemory => return diag.outOfMemory(),
            else => return diag.fail(.io_error, "could not read local write-ahead log: {t}", .{err}),
        };

        const relations = discoverLocalRelations(gpa, local_files) catch |err| switch (err) {
            error.OutOfMemory => return diag.outOfMemory(),
            else => return diag.fail(.io_error, "could not list local relations: {t}", .{err}),
        };
        defer gpa.free(relations);

        const ps = db.store.store();
        var page: Page = undefined;
        for (relations) |rel| {
            const blocks = ps.blockCount(rel) catch |err| return mapPageError(diag, err);
            relation_entries.append(gpa, .{
                .relation = rel,
                .blocks = blocks,
                .created_seq = 0,
                .truncations = &.{},
            }) catch return diag.outOfMemory();

            blocks_copied += blocks;
            for (0..blocks) |blk| {
                const block: u32 = @intCast(blk);
                ps.read(.{ .relation = rel, .block = block }, &page) catch |err| return mapPageError(diag, err);
                if (!page.isNew()) {
                    builder.put(.{ .relation = rel, .block = block }, &page) catch return diag.outOfMemory();
                    const p_lsn = page.lsn();
                    min_lsn = @min(min_lsn, p_lsn);
                    max_lsn = @max(max_lsn, p_lsn);
                    non_zero_pages_copied += 1;
                }
            }
        }

        const xact_count = xactSegmentCount(next_xid);
        for (0..xact_count) |idx| {
            var path_buf: [32]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, xact_mod.directory ++ "/{x:0>8}", .{idx}) catch unreachable;
            const bytes = local_files.readAlloc(gpa, path) catch |err| switch (err) {
                error.OutOfMemory => return diag.outOfMemory(),
                else => return diag.fail(.io_error, "could not read \"{s}\": {t}", .{ path, err }),
            };
            errdefer gpa.free(bytes);
            if (bytes.len != xact_segment_file_len) {
                return diag.fail(.data_corrupted, "commit-log segment \"{s}\" has invalid size", .{path});
            }
            xact_buffers.append(gpa, bytes) catch return diag.outOfMemory();
        }
    }

    var manifest = ManifestStore.createWithOptions(gpa, io, blob_store, system_id, next_xid, .{
        .branch = options.branch,
        .record_history = options.record_history,
    }) catch |err| return mapS3Error(diag, err);
    defer manifest.deinit();

    const epoch = manifest.epoch();

    var built_layer: ?BuiltLayer = null;
    defer if (built_layer) |*b| b.deinit(gpa);

    if (non_zero_pages_copied > 0) {
        if (min_lsn == std.math.maxInt(Lsn)) min_lsn = 0;
        const seq = manifest.allocSeq();
        var built = builder.build(gpa, system_id, epoch, seq, min_lsn, max_lsn) catch return diag.outOfMemory();
        errdefer built.deinit(gpa);

        var key_buf: [48]u8 = undefined;
        const key = format.layerKey(&key_buf, epoch, seq);
        _ = blob_store.put(key, built.bytes, .none) catch |err| return mapS3Error(diag, err);
        built_layer = built;
    }

    var xact_entries: std.ArrayList(format.XactEntry) = .empty;
    defer xact_entries.deinit(gpa);
    for (xact_buffers.items, 0..) |bytes, idx| {
        const seq = manifest.allocSeq();
        const entry = xact_mod.uploadXactSegment(
            gpa,
            blob_store,
            system_id,
            epoch,
            seq,
            @intCast(idx),
            bytes,
        ) catch |err| return mapS3Error(diag, err);
        xact_entries.append(gpa, entry) catch return diag.outOfMemory();
    }

    var wal_entries_buf: [1]format.WalEntry = undefined;
    var wal_entries: []const format.WalEntry = &.{};
    if (wal_end_lsn > checkpoint_lsn) {
        const wal_obj: format.WalObject = .{
            .system_id = system_id,
            .epoch = epoch,
            .start_lsn = checkpoint_lsn,
            .end_lsn = wal_end_lsn,
            .data = wal_raw,
        };
        const encoded_wal = wal_obj.encode(gpa) catch return diag.outOfMemory();
        defer gpa.free(encoded_wal);

        var wal_key_buf: [64]u8 = undefined;
        const wal_key = format.walKey(&wal_key_buf, epoch, checkpoint_lsn, wal_end_lsn);
        _ = blob_store.put(wal_key, encoded_wal, .none) catch |err| return mapS3Error(diag, err);
        wal_entries_buf[0] = .{
            .epoch = epoch,
            .start_lsn = checkpoint_lsn,
            .end_lsn = wal_end_lsn,
        };
        wal_entries = wal_entries_buf[0..1];
    }

    manifest.commitCheckpoint(.{
        .next_seq = manifest.peekNextSeq(),
        .checkpoint_lsn = checkpoint_lsn,
        .wal_end_lsn = wal_end_lsn,
        .next_xid = next_xid,
        .relations = relation_entries.items,
        .new_layer = if (built_layer) |b| b.entry else null,
        .new_wal_entries = wal_entries,
        .new_xact_entries = xact_entries.items,
        .prune_wal_before_checkpoint = true,
    }) catch |err| return mapS3Error(diag, err);

    if (options.verify_checksum) {
        const dst_checksum = try computeS3Checksum(io, gpa, diag, blob_store, options.branch, local_opts);
        if (!std.mem.eql(u8, &src_checksum, &dst_checksum)) {
            return diag.fail(.data_corrupted, "local-to-S3 migration checksum verification failed", .{});
        }
    }

    return .{
        .system_id = system_id,
        .checkpoint_lsn = checkpoint_lsn,
        .next_xid = next_xid,
        .relations_copied = @intCast(relation_entries.items.len),
        .blocks_copied = blocks_copied,
        .non_zero_pages_copied = non_zero_pages_copied,
        .xact_segments_copied = @intCast(xact_entries.items.len),
        .wal_bytes_copied = wal_raw.len,
        .checksum = src_checksum,
    };
}

/// Copies an S3 database (or branch) into an empty local data directory and verifies end-to-end
/// cryptographic checksum equality. Reads S3 without advancing its manifest epoch or fencing writers.
pub fn migrateS3ToLocal(
    io: Io,
    gpa: Allocator,
    diag: *Diagnostics,
    blob_store: BlobStore,
    target_files: Files,
    options: S3ToLocalOptions,
) SqlError!MigrationStats {
    if ((try Control.load(diag, target_files)) != null) {
        return diag.fail(.io_error, "target directory already contains a database", .{});
    }

    const stats = try materializeS3IntoLocalFiles(
        io,
        gpa,
        diag,
        blob_store,
        target_files,
        options.branch,
        options.db_options,
    );

    if (options.verify_checksum) {
        const s3_checksum = try computeS3Checksum(io, gpa, diag, blob_store, options.branch, options.db_options);
        if (!std.mem.eql(u8, &s3_checksum, &stats.checksum)) {
            return diag.fail(.data_corrupted, "S3-to-local migration checksum verification failed", .{});
        }
    }

    return stats;
}

fn materializeS3IntoLocalFiles(
    io: Io,
    gpa: Allocator,
    diag: *Diagnostics,
    blob_store: BlobStore,
    target_files: Files,
    branch: ?[]const u8,
    db_options: database_mod.Options,
) SqlError!MigrationStats {
    var local_opts = db_options;
    local_opts.s3 = null;

    var blocks_copied: u64 = 0;
    var non_zero_pages_copied: u64 = 0;
    var relations_copied: u32 = 0;
    var xact_segments_copied: u32 = 0;
    var wal_bytes_copied: u64 = 0;

    {
        var manifest = ManifestStore.openReadOnlyWithOptions(gpa, io, blob_store, .{
            .branch = branch,
        }) catch |err| return mapS3Error(diag, err);
        defer manifest.deinit();

        var snap = manifest.snapshot(gpa) catch return diag.outOfMemory();
        defer snap.deinit(gpa);

        var reader = LayerReader.init(gpa, io, blob_store, null);
        defer reader.deinit();

        var layered_ps = LayeredPageStore.init(gpa, io, blob_store, &manifest, &reader) catch
            return diag.outOfMemory();
        defer layered_ps.deinit();

        var local_ps = LocalPageStore.initWithSegments(gpa, io, target_files, local_opts.segment_blocks) catch |err|
            return mapPageError(diag, err);
        defer local_ps.deinit();

        const sorted_rels = gpa.dupe(format.RelationEntry, snap.relations) catch return diag.outOfMemory();
        defer gpa.free(sorted_rels);
        std.mem.sort(format.RelationEntry, sorted_rels, {}, relationEntryLessThan);

        const src_ps = layered_ps.store();
        const dst_ps = local_ps.store();
        var page: Page = undefined;
        for (sorted_rels) |rel_entry| {
            dst_ps.create(rel_entry.relation) catch |err| return mapPageError(diag, err);
            relations_copied += 1;
            if (rel_entry.blocks > 0) {
                dst_ps.resize(rel_entry.relation, rel_entry.blocks) catch |err| return mapPageError(diag, err);
                blocks_copied += rel_entry.blocks;
                for (0..rel_entry.blocks) |blk| {
                    const block: u32 = @intCast(blk);
                    src_ps.read(.{ .relation = rel_entry.relation, .block = block }, &page) catch |err|
                        return mapPageError(diag, err);
                    if (!page.isNew()) {
                        dst_ps.write(.{ .relation = rel_entry.relation, .block = block }, &page) catch |err|
                            return mapPageError(diag, err);
                        non_zero_pages_copied += 1;
                    }
                }
            }
        }
        dst_ps.sync() catch |err| return mapPageError(diag, err);

        xact_mod.restoreXact(gpa, blob_store, target_files, snap.system_id, snap.xact_objects) catch |err|
            return mapS3Error(diag, err);
        xact_segments_copied = @intCast(snap.xact_objects.len);

        if (snap.wal_objects.len > 0) {
            wal_upload.restoreWal(
                gpa,
                blob_store,
                target_files,
                snap.system_id,
                local_opts.wal.segment_size,
                snap.wal_objects,
            ) catch |err| return mapS3Error(diag, err);
            for (snap.wal_objects) |w| wal_bytes_copied += w.end_lsn - w.start_lsn;

            const control: Control = .{
                .system_id = snap.system_id,
                .checkpoint = snap.checkpoint_lsn,
                .next_xid = snap.next_xid,
            };
            try control.save(diag, target_files);
        } else {
            // Fallback for an empty synthetic manifest with no uploaded WAL objects yet.
            var wal = Wal.create(gpa, io, target_files, snap.system_id, local_opts.wal) catch |err|
                return diag.fail(.io_error, "could not create local write-ahead log: {t}", .{err});
            defer wal.deinit();
            const cp = wal.beginCheckpoint() catch |err|
                return diag.fail(.io_error, "could not write initial checkpoint: {t}", .{err});
            wal.flush(cp.end) catch |err|
                return diag.fail(.io_error, "could not flush initial checkpoint: {t}", .{err});
            const control: Control = .{
                .system_id = snap.system_id,
                .checkpoint = cp.start,
                .next_xid = snap.next_xid,
            };
            try control.save(diag, target_files);
        }
    }

    var db: Database = undefined;
    try db.open(io, gpa, diag, target_files, local_opts);
    defer db.close();

    if (db.wal.sizeSinceCheckpoint() > 0) {
        try db.checkpoint(diag);
    }

    const checksum = try computeCleanOpenLocalChecksum(gpa, diag, target_files, &db);
    return .{
        .system_id = db.control.system_id,
        .checkpoint_lsn = db.control.checkpoint,
        .next_xid = db.control.next_xid,
        .relations_copied = relations_copied,
        .blocks_copied = blocks_copied,
        .non_zero_pages_copied = non_zero_pages_copied,
        .xact_segments_copied = xact_segments_copied,
        .wal_bytes_copied = wal_bytes_copied,
        .checksum = checksum,
    };
}

fn mapPageError(diag: *Diagnostics, err: page_store_mod.Error) SqlError {
    return switch (err) {
        error.OutOfMemory => diag.outOfMemory(),
        error.Corrupt => diag.fail(.data_corrupted, "page checksum or layout is damaged", .{}),
        error.NoSpaceLeft => diag.fail(.io_error, "storage is full", .{}),
        else => diag.fail(.io_error, "page storage failure: {t}", .{err}),
    };
}

fn mapS3Error(diag: *Diagnostics, err: anyerror) SqlError {
    return switch (err) {
        error.OutOfMemory => diag.outOfMemory(),
        error.NotInitialized => diag.fail(.data_corrupted, "S3 bucket or branch has no manifest", .{}),
        error.AlreadyInitialized => diag.fail(.io_error, "S3 bucket or branch already contains a database", .{}),
        error.InvalidBranchName => diag.fail(.invalid_parameter_value, "invalid S3 branch name", .{}),
        error.Fenced => diag.fail(.io_error, "S3 manifest was modified concurrently", .{}),
        error.Corrupt, error.UnsupportedVersion => diag.fail(.data_corrupted, "S3 storage object is damaged", .{}),
        else => diag.fail(.io_error, "S3 migration storage failure: {t}", .{err}),
    };
}

const testing = std.testing;
const branch_mod = @import("branch.zig");
const Column = @import("../protocol.zig").Column;
const Interrupt = @import("../interrupt.zig").Interrupt;
const MemoryBlobStore = blob_store_mod.MemoryBlobStore;
const page_size = @import("../page.zig").size;
const parser = @import("../parser.zig");
const Report = @import("../diag.zig").Report;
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

fn testLocalOptions() database_mod.Options {
    return .{
        .cache_size = 16 * page_size,
        // Small segment_blocks forces multi-segment `base/<id>.<seg>` files to exercise segment handling.
        .segment_blocks = 2,
        .wal = .{ .segment_size = 32_768, .buffer_size = 2 * wal_mod.max_record_len },
    };
}

fn testS3Options(bs: BlobStore, branch: ?[]const u8) database_mod.Options {
    var opts = testLocalOptions();
    opts.s3 = .{
        .blob_store = bs,
        .commit_durability = .remote,
        .disk_cache_size = 0,
        .branch = branch,
        .compaction_threshold = 3,
    };
    return opts;
}

test "wave 098: local-to-S3 and S3-to-local migrations preserve matching checksums and SQL state in both directions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var sim_local_src: Sim = .init(testing.allocator, 980);
    defer sim_local_src.deinit();
    var sim_s3_cache: Sim = .init(testing.allocator, 981);
    defer sim_s3_cache.deinit();
    var sim_local_dst: Sim = .init(testing.allocator, 982);
    defer sim_local_dst.deinit();

    var blobs_1: MemoryBlobStore = .init(testing.allocator, sim_local_src.io());
    defer blobs_1.deinit();
    const bs_1 = blobs_1.store();

    var blobs_2: MemoryBlobStore = .init(testing.allocator, sim_local_src.io());
    defer blobs_2.deinit();
    const bs_2 = blobs_2.store();

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    // 1. Create and populate a local database (including multi-page data across multiple segments,
    // updates, deletes, dropped tables, and uncheckpointed WAL records).
    try Database.create(sim_local_src.io(), testing.allocator, &diag, sim_local_src.files(), testLocalOptions());
    {
        var db: Database = undefined;
        try db.open(sim_local_src.io(), testing.allocator, &diag, sim_local_src.files(), testLocalOptions());
        defer db.close();

        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "create table scratch_drop (x int)");
        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "insert into scratch_drop values (99)");
        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "drop table scratch_drop");

        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "create table ledger (id int, note text)");
        // Insert enough large rows to span several pages and multiple 2-block segments (`base/<id>`, `base/<id>.1`, ...).
        var i: usize = 0;
        while (i < 60) : (i += 1) {
            const sql = try std.fmt.allocPrint(
                arena.allocator(),
                "insert into ledger values ({d}, 'entry-payload-padding-0123456789abcdef-0123456789abcdef-{d}')",
                .{ i, i },
            );
            _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), sql);
        }
        try db.checkpoint(&diag);

        // Leave post-checkpoint WAL mutations (update + delete + insert) before closing without checkpoint.
        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "update ledger set note = 'updated-5' where id = 5");
        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "delete from ledger where id = 10");
        _ = try execSql(sim_local_src.io(), &db, &diag, arena.allocator(), "insert into ledger values (100, 'post-checkpoint-local')");
    }

    // 2. Migrate Local -> S3 (`bs_1`) and verify SHA-256 checksums match identically.
    const to_s3_stats = try migrateLocalToS3(
        sim_local_src.io(),
        testing.allocator,
        &diag,
        sim_local_src.files(),
        bs_1,
        .{ .db_options = testLocalOptions(), .verify_checksum = true },
    );
    try testing.expect(to_s3_stats.relations_copied > 0);
    try testing.expect(to_s3_stats.non_zero_pages_copied >= 4);

    const local_src_checksum = try computeLocalChecksum(
        sim_local_src.io(),
        testing.allocator,
        &diag,
        sim_local_src.files(),
        testLocalOptions(),
    );
    const s3_1_checksum = try computeS3Checksum(
        sim_local_src.io(),
        testing.allocator,
        &diag,
        bs_1,
        null,
        testLocalOptions(),
    );
    try testing.expectEqualSlices(u8, &local_src_checksum, &to_s3_stats.checksum);
    try testing.expectEqualSlices(u8, &local_src_checksum, &s3_1_checksum);

    // Re-migrating into an already populated S3 bucket must be rejected safely.
    try testing.expectError(
        error.SqlError,
        migrateLocalToS3(sim_local_src.io(), testing.allocator, &diag, sim_local_src.files(), bs_1, .{
            .db_options = testLocalOptions(),
        }),
    );

    // 3. Open the migrated S3 database on a blank local cache directory (`sim_s3_cache`), verify SQL
    // contents, perform multi-layer checkpoints + uncheckpointed S3 WAL mutations + branch creation.
    {
        var s3_db: Database = undefined;
        try s3_db.open(sim_s3_cache.io(), testing.allocator, &diag, sim_s3_cache.files(), testS3Options(bs_1, null));
        defer s3_db.close();

        const count_rows = try execSql(sim_s3_cache.io(), &s3_db, &diag, arena.allocator(), "select count(*), min(id), max(id) from ledger");
        try testing.expectEqual(@as(usize, 1), count_rows.len);
        try testing.expectEqualStrings("60|0|100", count_rows[0]);

        const row5 = try execSql(sim_s3_cache.io(), &s3_db, &diag, arena.allocator(), "select note from ledger where id = 5");
        try testing.expectEqual(@as(usize, 1), row5.len);
        try testing.expectEqualStrings("updated-5", row5[0]);

        // Add another layer via checkpoint, plus uncheckpointed remote WAL commits.
        _ = try execSql(sim_s3_cache.io(), &s3_db, &diag, arena.allocator(), "insert into ledger values (200, 'added-on-s3-layer')");
        try s3_db.checkpoint(&diag);

        _ = try execSql(sim_s3_cache.io(), &s3_db, &diag, arena.allocator(), "update ledger set note = 's3-wal-only' where id = 0");
        _ = try execSql(sim_s3_cache.io(), &s3_db, &diag, arena.allocator(), "insert into ledger values (201, 'added-on-s3-wal')");
    }

    // Fork a branch on S3 and verify branch migration works too.
    var fork_info = try branch_mod.createBranch(testing.allocator, sim_s3_cache.io(), bs_1, "export-snap", .{});
    defer fork_info.deinit(testing.allocator);

    // 4. Migrate S3 (`export-snap` branch) -> Local (`sim_local_dst`) and verify checksums match.
    const to_local_stats = try migrateS3ToLocal(
        sim_local_dst.io(),
        testing.allocator,
        &diag,
        bs_1,
        sim_local_dst.files(),
        .{ .branch = "export-snap", .db_options = testLocalOptions(), .verify_checksum = true },
    );

    const s3_after_checksum = try computeS3Checksum(
        sim_local_dst.io(),
        testing.allocator,
        &diag,
        bs_1,
        "export-snap",
        testLocalOptions(),
    );
    const local_dst_checksum = try computeLocalChecksum(
        sim_local_dst.io(),
        testing.allocator,
        &diag,
        sim_local_dst.files(),
        testLocalOptions(),
    );
    try testing.expectEqualSlices(u8, &s3_after_checksum, &to_local_stats.checksum);
    try testing.expectEqualSlices(u8, &s3_after_checksum, &local_dst_checksum);

    // Migrating S3 into a non-empty local database directory must be rejected safely.
    try testing.expectError(
        error.SqlError,
        migrateS3ToLocal(sim_local_dst.io(), testing.allocator, &diag, bs_1, sim_local_dst.files(), .{
            .db_options = testLocalOptions(),
        }),
    );

    // 5. Open the migrated local database standalone (`.s3 = null`) and verify every SQL mutation,
    // then migrate Local -> S3 (`bs_2`) once more to confirm full round-trip checksum invariance!
    {
        var local_db: Database = undefined;
        try local_db.open(sim_local_dst.io(), testing.allocator, &diag, sim_local_dst.files(), testLocalOptions());
        defer local_db.close();

        const rows = try execSql(sim_local_dst.io(), &local_db, &diag, arena.allocator(), "select count(*), min(id), max(id) from ledger");
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqualStrings("62|0|201", rows[0]);

        const r0 = try execSql(sim_local_dst.io(), &local_db, &diag, arena.allocator(), "select note from ledger where id = 0");
        try testing.expectEqual(@as(usize, 1), r0.len);
        try testing.expectEqualStrings("s3-wal-only", r0[0]);

        const r201 = try execSql(sim_local_dst.io(), &local_db, &diag, arena.allocator(), "select note from ledger where id = 201");
        try testing.expectEqual(@as(usize, 1), r201.len);
        try testing.expectEqualStrings("added-on-s3-wal", r201[0]);
    }

    const roundtrip_stats = try migrateLocalToS3(
        sim_local_dst.io(),
        testing.allocator,
        &diag,
        sim_local_dst.files(),
        bs_2,
        .{ .db_options = testLocalOptions(), .verify_checksum = true },
    );
    try testing.expectEqualSlices(u8, &local_dst_checksum, &roundtrip_stats.checksum);
}
