//! The tables of a data directory: their pages, the cache in front of them, the log and the catalog.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const Catalog = @import("catalog.zig").Catalog;
const Control = @import("control.zig").Control;
const Diagnostics = @import("diag.zig").Diagnostics;
const Files = @import("files.zig").Files;
const LocalPageStore = @import("page_store.zig").LocalPageStore;
const page_size = @import("page.zig").size;
const recovery = @import("recovery.zig");
const SqlError = @import("diag.zig").Error;
const storageFailure = @import("catalog.zig").storageFailure;
const Transactions = @import("transactions.zig").Transactions;
const wal_mod = @import("wal.zig");
const Wal = wal_mod.Wal;
const Xid = @import("transactions.zig").Xid;

pub const Options = struct {
    /// In bytes.
    cache_size: u64 = 8 << 20,
    /// Pages in a file of a table. Must stay the same.
    segment_blocks: u32 = LocalPageStore.default_segment_blocks,
    wal: wal_mod.Options = .{},
    checkpoint_interval: Io.Duration = .fromSeconds(5 * 60),
    /// Checkpoints begin early enough to keep the log below this size, if the disk keeps up.
    max_wal_size: u64 = 1 << 30,
};

/// Must not move while it is open.
pub const Database = struct {
    io: Io,
    files: Files,
    options: Options,
    control: Control,
    wal: Wal,
    store: LocalPageStore,
    pool: BufferPool,
    catalog: Catalog,
    transactions: Transactions,
    /// Held shared by statements that read tables, and exclusively by those that change them.
    lock: Io.RwLock,
    checkpoint_mutex: Io.Mutex,
    last_checkpoint: Io.Timestamp,
    /// Changes that were replayed when it was opened.
    replayed_count: u64,

    /// Fills a new data directory. It is complete and durable once the control file exists.
    pub fn create(io: Io, gpa: Allocator, diag: *Diagnostics, files: Files, options: Options) SqlError!void {
        const control: Control = .create(io);
        const wal = Wal.create(gpa, io, files, control.system_id, options.wal) catch |err| return storageFailure(diag, err);
        var d: Database = undefined;
        try d.attach(io, gpa, diag, files, options, control, wal);
        defer d.close();
        try d.catalog.bootstrap(diag);
        try d.checkpoint(diag);
    }

    /// Opens what `create` made, and recovers it after a crash. `files` must stay valid.
    pub fn open(d: *Database, io: Io, gpa: Allocator, diag: *Diagnostics, files: Files, options: Options) SqlError!void {
        const control = try Control.load(diag, files) orelse
            return diag.fail(.data_corrupted, "there is no control file", .{});
        const wal = Wal.open(gpa, io, files, control.system_id, control.checkpoint, options.wal) catch |err|
            return storageFailure(diag, err);
        try d.attach(io, gpa, diag, files, options, control, wal orelse
            return diag.fail(.data_corrupted, "the write-ahead log has no checkpoint at position {d}", .{control.checkpoint}));
        errdefer d.close();

        d.transactions.load(files, control.next_xid) catch |err| return recoveryFailure(diag, err);
        d.replayed_count = recovery.replay(gpa, &d.pool, &d.transactions) catch |err| return recoveryFailure(diag, err);
        if (d.replayed_count > 0) try d.catalog.removeLeftovers(diag);
        // The next crash should not have to replay all this again.
        if (d.replayed_count > 0) try d.checkpoint(diag);
        try d.catalog.load(diag);
    }

    fn recoveryFailure(diag: *Diagnostics, err: anyerror) SqlError {
        return switch (err) {
            error.OutOfMemory => diag.outOfMemory(),
            error.Corrupt => diag.fail(.data_corrupted, "the write-ahead log or the commit log is damaged", .{}),
            else => diag.fail(.io_error, "could not access storage: {t}", .{err}),
        };
    }

    /// Takes over the log, also on failure.
    fn attach(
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
        d.files = files;
        d.options = options;
        d.control = control;
        d.wal = wal;
        errdefer d.wal.deinit();
        d.store = LocalPageStore.initWithSegments(gpa, io, files, options.segment_blocks) catch |err| return storageFailure(diag, err);
        errdefer d.store.deinit();
        const frame_count = std.math.cast(u32, options.cache_size / page_size) orelse std.math.maxInt(u32);
        d.pool = BufferPool.init(gpa, io, d.store.store(), frame_count) catch return diag.outOfMemory();
        d.pool.wal = &d.wal;
        d.catalog = .init(gpa, &d.pool);
        d.transactions = .init(io, gpa, &d.wal);
        d.lock = .init;
        d.checkpoint_mutex = .init;
        d.last_checkpoint = Io.Clock.awake.now(io);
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
        const spare_count: u32 = @intCast(size / d.options.wal.segment_size + 1);
        d.wal.recycle(start, spare_count) catch |err| return storageFailure(diag, err);
    }

    fn storeAll(d: *Database) !struct { u64, Xid } {
        const record = record: {
            d.transactions.commit_gate.lockUncancelable(d.io);
            defer d.transactions.commit_gate.unlock(d.io);
            break :record try d.pool.beginCheckpoint();
        };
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
        return d.wal.hasFailed();
    }

    /// Changes stay only in the log until the next start, and those that were not flushed are
    /// lost. No statement may be running.
    pub fn close(d: *Database) void {
        d.catalog.deinit();
        d.transactions.deinit();
        d.pool.deinit();
        d.store.deinit();
        d.wal.deinit();
        d.* = undefined;
    }
};
