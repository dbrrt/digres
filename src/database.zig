//! The tables of a data directory: their pages, the cache in front of them, the log and the catalog.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const blob_store_mod = @import("blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const Catalog = @import("catalog.zig").Shared;
const Control = @import("control.zig").Control;
const Diagnostics = @import("diag.zig").Diagnostics;
const Files = @import("files.zig").Files;
const DiskCache = @import("layered/cache.zig").DiskCache;
const UploadBackpressure = @import("layered/backpressure.zig").UploadBackpressure;
const compact_mod = @import("layered/compact.zig");
const LayerReader = @import("layered/layer.zig").LayerReader;
const ManifestStore = @import("layered/manifest.zig").ManifestStore;
const StorageMetrics = @import("layered/metrics.zig").StorageMetrics;
const LayeredPageStore = @import("layered/store.zig").LayeredPageStore;
const wal_upload = @import("layered/wal_upload.zig");
const WalUploader = wal_upload.WalUploader;
const xact_mod = @import("layered/xact.zig");
const LocalPageStore = @import("page_store.zig").LocalPageStore;
const PageStore = @import("page_store.zig").PageStore;
const Locks = @import("locks.zig").Locks;
const page_size = @import("page.zig").size;
const recovery = @import("recovery.zig");
const SqlError = @import("diag.zig").Error;
const storageFailure = @import("catalog.zig").storageFailure;
const Transactions = @import("transactions.zig").Transactions;
const wal_mod = @import("wal.zig");
const Wal = wal_mod.Wal;
const Xid = @import("transactions.zig").Xid;

pub const CommitDurability = enum { remote, local };

pub const S3Options = struct {
    blob_store: BlobStore,
    commit_durability: CommitDurability = .remote,
    disk_cache_size: u64 = 64 << 20,
    wal_upload_batch_size: usize = 1 << 20,
    wal_upload_interval: Io.Duration = .fromMilliseconds(200),
    compaction_threshold: u32 = 8,
    compaction_size_ratio: u32 = 4,
    read_ahead_pages: u32 = 32,
    max_local_wal_bytes: u64 = 0,
    branch: ?[]const u8 = null,
    record_history: bool = false,
    pitr_retention: Io.Duration = .zero,
    metrics: ?*StorageMetrics = null,
};

pub const Options = struct {
    /// In bytes.
    cache_size: u64 = 8 << 20,
    /// Pages in a file of a table. Must stay the same.
    segment_blocks: u32 = LocalPageStore.default_segment_blocks,
    wal: wal_mod.Options = .{},
    checkpoint_interval: Io.Duration = .fromSeconds(5 * 60),
    /// Checkpoints begin early enough to keep the log below this size, if the disk keeps up.
    max_wal_size: u64 = 1 << 30,
    s3: ?S3Options = null,
};

pub const LayeredStore = struct {
    manifest: ManifestStore,
    disk_cache: ?DiskCache = null,
    reader: LayerReader,
    uploader: WalUploader,
    backpressure: UploadBackpressure,
    page_store: LayeredPageStore,
};

pub const Store = union(enum) {
    local: LocalPageStore,
    layered: LayeredStore,

    pub fn store(s: *Store) PageStore {
        return switch (s.*) {
            .local => |*l| l.store(),
            .layered => |*l| l.page_store.store(),
        };
    }

    pub fn deinit(s: *Store) void {
        switch (s.*) {
            .local => |*l| l.deinit(),
            .layered => |*l| {
                l.page_store.deinit();
                l.reader.deinit();
                if (l.disk_cache) |*dc| dc.deinit();
                l.manifest.deinit();
            },
        }
    }
};

/// Must not move while it is open.
pub const Database = struct {
    io: Io,
    gpa: Allocator,
    files: Files,
    options: Options,
    control: Control,
    wal: Wal,
    store: Store,
    pool: BufferPool,
    catalog: Catalog,
    transactions: Transactions,
    locks: Locks,
    checkpoint_mutex: Io.Mutex,
    last_checkpoint: Io.Timestamp,
    /// Changes that were replayed when it was opened.
    replayed_count: u64,

    /// Fills a new data directory. It is complete and durable once the control file exists.
    pub fn create(io: Io, gpa: Allocator, diag: *Diagnostics, files: Files, options: Options) SqlError!void {
        const control: Control = .create(io);
        var wal = Wal.create(gpa, io, files, control.system_id, options.wal) catch |err| return storageFailure(diag, err);
        var d: Database = undefined;
        if (options.s3) |s3| {
            const manifest = ManifestStore.createWithOptions(gpa, io, s3.blob_store, control.system_id, control.next_xid, .{
                .branch = s3.branch,
                .record_history = s3.record_history or s3.pitr_retention.nanoseconds > 0,
            }) catch |err| {
                wal.deinit();
                return manifestFailure(diag, err);
            };
            try d.attachLayered(io, gpa, diag, files, options, control, wal, manifest, 0, s3);
        } else {
            try d.attachLocal(io, gpa, diag, files, options, control, wal);
        }
        defer d.close();
        try d.catalog.bootstrap(diag);
        try d.checkpoint(diag);
    }

    /// Opens what `create` made, and recovers it after a crash. `files` must stay valid.
    pub fn open(d: *Database, io: Io, gpa: Allocator, diag: *Diagnostics, files: Files, options: Options) SqlError!void {
        if (options.s3) |s3| {
            try d.openLayered(io, gpa, diag, files, options, s3);
        } else {
            const control = try Control.load(diag, files) orelse
                return diag.fail(.data_corrupted, "there is no control file", .{});
            const wal = Wal.open(gpa, io, files, control.system_id, control.checkpoint, options.wal) catch |err|
                return storageFailure(diag, err);
            try d.attachLocal(io, gpa, diag, files, options, control, wal orelse
                return diag.fail(.data_corrupted, "the write-ahead log has no checkpoint at position {d}", .{control.checkpoint}));
        }
        errdefer d.close();

        d.transactions.load(files, d.control.next_xid) catch |err| return recoveryFailure(diag, err);
        d.replayed_count = recovery.replay(gpa, &d.pool, &d.transactions) catch |err| return recoveryFailure(diag, err);
        try d.catalog.removeLeftovers(diag, &d.transactions);
        // The next crash should not have to replay all this again.
        if (d.replayed_count > 0) try d.checkpoint(diag);
        try d.catalog.load(diag, &d.transactions);
    }

    fn openLayered(
        d: *Database,
        io: Io,
        gpa: Allocator,
        diag: *Diagnostics,
        files: Files,
        options: Options,
        s3: S3Options,
    ) SqlError!void {
        var manifest = ManifestStore.openAndTakeOverWithOptions(gpa, io, s3.blob_store, .{
            .branch = s3.branch,
            .record_history = s3.record_history or s3.pitr_retention.nanoseconds > 0,
        }) catch |err| return manifestFailure(diag, err);
        errdefer manifest.deinit();

        var snap = manifest.snapshot(gpa) catch return diag.outOfMemory();
        defer snap.deinit(gpa);

        const local_control = try Control.load(diag, files);
        if (local_control) |lc| {
            if (lc.system_id != snap.system_id) {
                return diag.fail(.data_corrupted, "data directory belongs to another database", .{});
            }
        }

        var need_restore = local_control == null or local_control.?.checkpoint != snap.checkpoint_lsn;
        var opened_wal: ?Wal = null;
        if (!need_restore) {
            opened_wal = Wal.open(gpa, io, files, snap.system_id, snap.checkpoint_lsn, options.wal) catch |err|
                return storageFailure(diag, err);
            if (opened_wal == null or
                opened_wal.?.end() < snap.wal_end_lsn or
                (s3.commit_durability == .remote and opened_wal.?.end() > snap.wal_end_lsn))
            {
                if (opened_wal) |*w| w.deinit();
                opened_wal = null;
                need_restore = true;
            }
        }

        if (need_restore) {
            clearDir(gpa, files, wal_mod.directory) catch |err| return recoveryFailure(diag, err);
            clearDir(gpa, files, xact_mod.directory) catch |err| return recoveryFailure(diag, err);
            xact_mod.restoreXact(gpa, s3.blob_store, files, snap.system_id, snap.xact_objects) catch |err|
                return recoveryFailure(diag, err);
            wal_upload.restoreWal(gpa, s3.blob_store, files, snap.system_id, options.wal.segment_size, snap.wal_objects) catch |err|
                return recoveryFailure(diag, err);
            const restored_control: Control = .{
                .system_id = snap.system_id,
                .checkpoint = snap.checkpoint_lsn,
                .next_xid = snap.next_xid,
            };
            try restored_control.save(diag, files);
            opened_wal = Wal.open(gpa, io, files, snap.system_id, snap.checkpoint_lsn, options.wal) catch |err|
                return storageFailure(diag, err);
        }

        const wal = opened_wal orelse
            return diag.fail(.data_corrupted, "the write-ahead log has no checkpoint at position {d}", .{snap.checkpoint_lsn});
        const control: Control = .{
            .system_id = snap.system_id,
            .checkpoint = snap.checkpoint_lsn,
            .next_xid = snap.next_xid,
        };
        try d.attachLayered(io, gpa, diag, files, options, control, wal, manifest, snap.wal_end_lsn, s3);
    }

    fn clearDir(gpa: Allocator, files: Files, dir_path: []const u8) !void {
        const names = files.list(gpa, dir_path) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer Files.freeList(gpa, names);
        for (names) |name| {
            var buf: [128]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir_path, name }) catch continue;
            files.delete(path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }

    fn manifestFailure(diag: *Diagnostics, err: anyerror) SqlError {
        return switch (err) {
            error.OutOfMemory => diag.outOfMemory(),
            error.NotInitialized => diag.fail(.data_corrupted, "S3 bucket has no manifest", .{}),
            error.AlreadyInitialized => diag.fail(.io_error, "S3 bucket already contains a database", .{}),
            error.Fenced => diag.fail(.io_error, "manifest was changed by another server", .{}),
            error.Corrupt, error.UnsupportedVersion => diag.fail(.data_corrupted, "the S3 manifest is damaged", .{}),
            else => diag.fail(.io_error, "could not access S3 storage: {t}", .{err}),
        };
    }

    fn recoveryFailure(diag: *Diagnostics, err: anyerror) SqlError {
        return switch (err) {
            error.OutOfMemory => diag.outOfMemory(),
            error.Fenced => diag.fail(.io_error, "database writer was fenced by another instance", .{}),
            error.Corrupt, error.UnsupportedVersion => diag.fail(.data_corrupted, "the write-ahead log or the commit log is damaged", .{}),
            else => diag.fail(.io_error, "could not access storage: {t}", .{err}),
        };
    }

    /// Takes over the log, also on failure.
    fn attachLocal(
        d: *Database,
        io: Io,
        gpa: Allocator,
        diag: *Diagnostics,
        files: Files,
        options: Options,
        control: Control,
        wal: Wal,
    ) SqlError!void {
        d.io = io;
        d.gpa = gpa;
        d.files = files;
        d.options = options;
        d.control = control;
        d.wal = wal;
        errdefer d.wal.deinit();
        d.store = .{ .local = LocalPageStore.initWithSegments(gpa, io, files, options.segment_blocks) catch |err| return storageFailure(diag, err) };
        errdefer d.store.deinit();
        try d.finishAttach(gpa, diag, options);
    }

    /// Takes over `wal` and `manifest`, also on failure.
    fn attachLayered(
        d: *Database,
        io: Io,
        gpa: Allocator,
        diag: *Diagnostics,
        files: Files,
        options: Options,
        control: Control,
        wal: Wal,
        manifest: ManifestStore,
        wal_uploaded_lsn: u64,
        s3: S3Options,
    ) SqlError!void {
        d.io = io;
        d.gpa = gpa;
        d.files = files;
        d.options = options;
        d.control = control;
        d.wal = wal;
        d.wal.local_sync = (s3.commit_durability == .local);
        errdefer d.wal.deinit();

        var owned_manifest = manifest;
        errdefer owned_manifest.deinit();

        var disk_cache: ?DiskCache = if (s3.disk_cache_size > 0)
            DiskCache.init(gpa, io, files, s3.disk_cache_size) catch |err| return recoveryFailure(diag, err)
        else
            null;
        errdefer if (disk_cache) |*dc| dc.deinit();

        d.store = .{ .layered = .{
            .manifest = owned_manifest,
            .disk_cache = disk_cache,
            .reader = undefined,
            .uploader = WalUploader.init(gpa, io, s3.blob_store, control.system_id, owned_manifest.epoch(), wal_uploaded_lsn, .{
                .max_batch_bytes = s3.wal_upload_batch_size,
                .max_batch_age = s3.wal_upload_interval,
            }),
            .backpressure = undefined,
            .page_store = undefined,
        } };
        // Ownership of manifest and disk_cache moved into `d.store`.
        owned_manifest = undefined;
        disk_cache = null;
        errdefer d.store.layered.manifest.deinit();
        errdefer if (d.store.layered.disk_cache) |*dc| dc.deinit();

        if (d.store.layered.disk_cache) |*dc| {
            dc.attachMetrics(s3.metrics);
        }

        const dc_ptr: ?*DiskCache = if (d.store.layered.disk_cache) |*dc| dc else null;
        d.store.layered.reader = LayerReader.init(gpa, io, s3.blob_store, dc_ptr);
        errdefer d.store.layered.reader.deinit();

        d.store.layered.page_store = LayeredPageStore.initWithOptions(
            gpa,
            io,
            s3.blob_store,
            &d.store.layered.manifest,
            &d.store.layered.reader,
            .{ .max_window_pages = s3.read_ahead_pages },
        ) catch return diag.outOfMemory();
        errdefer d.store.layered.page_store.deinit();

        d.store.layered.page_store.attachWal(&d.wal, &d.store.layered.uploader);
        d.store.layered.backpressure = UploadBackpressure.init(
            gpa,
            io,
            files,
            options.wal.segment_size,
            &d.store.layered.manifest,
            &d.store.layered.uploader,
            .{ .max_local_wal_bytes = s3.max_local_wal_bytes },
        );
        d.store.layered.backpressure.attachPageStoreDrain(&d.store.layered.page_store);
        if (s3.max_local_wal_bytes > 0) {
            d.wal.backpressure = d.store.layered.backpressure.walHook();
        }
        if (s3.commit_durability == .remote) {
            d.wal.remote_sync = d.store.layered.page_store.remoteSync();
        }
        try d.finishAttach(gpa, diag, options);
    }

    fn finishAttach(d: *Database, gpa: Allocator, diag: *Diagnostics, options: Options) SqlError!void {
        const frame_count = std.math.cast(u32, options.cache_size / page_size) orelse std.math.maxInt(u32);
        d.pool = BufferPool.init(gpa, d.io, d.store.store(), frame_count) catch return diag.outOfMemory();
        d.pool.wal = &d.wal;
        d.catalog = .init(gpa, &d.pool);
        d.transactions = .init(d.io, gpa, &d.wal);
        d.locks = .init(d.io, gpa);
        d.checkpoint_mutex = .init;
        d.last_checkpoint = Io.Clock.awake.now(d.io);
        d.replayed_count = 0;
    }

    /// Everything that was logged so far becomes durable in its place, and recovery starts here
    /// from now on. Statements may be running.
    pub fn checkpoint(d: *Database, diag: *Diagnostics) SqlError!void {
        d.checkpoint_mutex.lockUncancelable(d.io);
        defer d.checkpoint_mutex.unlock(d.io);
        d.last_checkpoint = Io.Clock.awake.now(d.io);
        const start, const next_xid = d.storeAll() catch |err| return recoveryFailure(diag, err);

        var control = d.control;
        control.checkpoint = start;
        control.next_xid = next_xid;
        try control.save(diag, d.files);
        // The log up to the next checkpoint will probably be as long as the last one.
        const size = @min(start - d.control.checkpoint, d.options.max_wal_size);
        d.control = control;
        const spare_count: u32 = if (d.options.s3) |s3|
            (if (s3.max_local_wal_bytes > 0) @as(u32, 0) else @as(u32, @intCast(size / d.options.wal.segment_size + 1)))
        else
            @intCast(size / d.options.wal.segment_size + 1);
        d.wal.recycle(start, spare_count) catch |err| return storageFailure(diag, err);
    }

    fn storeAll(d: *Database) !struct { u64, Xid } {
        const record = record: {
            d.transactions.commit_gate.lockUncancelable(d.io);
            defer d.transactions.commit_gate.unlock(d.io);
            break :record try d.pool.beginCheckpoint();
        };
        switch (d.store) {
            .local => {
                const next_xid = try d.transactions.save(d.files);
                try d.pool.writeAll();
                // After a failed sync, pages may be lost that the pool no longer knows as changed. Only the
                // log still has them, so nothing may go on from here.
                d.store.store().sync() catch |err| {
                    d.wal.fail();
                    return err;
                };
                try d.wal.flush(record.end);
                return .{ record.start, next_xid };
            },
            .layered => |*l| {
                var dirty_xact: std.ArrayList(Transactions.DirtySegment) = .empty;
                defer {
                    for (dirty_xact.items) |seg| d.gpa.free(seg.bytes);
                    dirty_xact.deinit(d.gpa);
                }
                const next_xid = try d.transactions.saveAndCollectDirty(d.gpa, d.files, &dirty_xact);
                errdefer d.transactions.markDirty(dirty_xact.items);

                try d.pool.writeAll();
                try l.page_store.checkpointFlush(record.start, record.end, next_xid, dirty_xact.items);
                try d.wal.flush(record.end);
                return .{ record.start, next_xid };
            },
        }
    }

    pub fn isLayered(d: *const Database) bool {
        return d.store == .layered;
    }

    pub fn uploadWalIfDue(d: *Database) !bool {
        return switch (d.store) {
            .local => false,
            .layered => |*l| l.page_store.uploadWalIfDue(),
        };
    }

    pub fn compactIfNeeded(d: *Database) !compact_mod.CompactionResult {
        switch (d.store) {
            .local => return .{ .compacted = false },
            .layered => |*l| {
                const s3 = d.options.s3 orelse return .{ .compacted = false };
                d.checkpoint_mutex.lockUncancelable(d.io);
                defer d.checkpoint_mutex.unlock(d.io);
                return try compact_mod.compactTieredIfNeeded(
                    d.gpa,
                    l.page_store.blob_store,
                    &l.manifest,
                    &l.reader,
                    &l.page_store,
                    .{
                        .max_layers = s3.compaction_threshold,
                        .size_ratio = s3.compaction_size_ratio,
                        .retention_ns = @intCast(@max(0, s3.pitr_retention.nanoseconds)),
                    },
                );
            },
        }
    }

    /// Whether enough time has passed or enough has been logged since the last checkpoint.
    pub fn isCheckpointDue(d: *Database) bool {
        const size = d.wal.sizeSinceCheckpoint();
        if (size == 0) return false;
        // By the end of the checkpoint, the log of almost two intervals exists.
        if (size >= d.options.max_wal_size / 2) return true;
        const age = d.last_checkpoint.durationTo(Io.Clock.awake.now(d.io));
        return age.nanoseconds >= d.options.checkpoint_interval.nanoseconds;
    }

    /// After a failed write or sync of the log, only a new start can tell what is durable.
    pub fn hasFailed(d: *const Database) bool {
        if (d.wal.hasFailed()) return true;
        return switch (d.store) {
            .local => false,
            .layered => |*l| l.page_store.isFenced(),
        };
    }

    /// Changes stay only in the log until the next start, and those that were not flushed are
    /// lost. No session may be there.
    pub fn close(d: *Database) void {
        d.catalog.deinit();
        d.locks.deinit();
        d.transactions.deinit();
        d.pool.deinit();
        d.store.deinit();
        d.wal.deinit();
        d.* = undefined;
    }
};
