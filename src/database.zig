//! The tables of a data directory: their pages, the cache in front of them and the catalog.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const Catalog = @import("catalog.zig").Catalog;
const Diagnostics = @import("diag.zig").Diagnostics;
const DirFiles = @import("files.zig").DirFiles;
const LocalPageStore = @import("page_store.zig").LocalPageStore;
const page_size = @import("page.zig").size;
const SqlError = @import("diag.zig").Error;
const storageFailure = @import("catalog.zig").storageFailure;

/// Must not move while it is open.
pub const Database = struct {
    files: DirFiles,
    store: LocalPageStore,
    pool: BufferPool,
    catalog: Catalog,
    /// Held shared by statements that read tables, and exclusively by those that change them.
    lock: Io.RwLock,

    /// Creates the system catalogs in a new data directory. They are durable on return.
    pub fn create(io: Io, gpa: Allocator, diag: *Diagnostics, dir: Io.Dir) SqlError!void {
        var d: Database = undefined;
        try d.attach(io, gpa, diag, dir, 8 << 20);
        defer d.close();
        try d.catalog.bootstrap(diag);
        try d.flush(diag);
    }

    /// `cache_size` is in bytes.
    pub fn open(d: *Database, io: Io, gpa: Allocator, diag: *Diagnostics, dir: Io.Dir, cache_size: u64) SqlError!void {
        try d.attach(io, gpa, diag, dir, cache_size);
        errdefer d.close();
        try d.catalog.load(diag);
    }

    fn attach(d: *Database, io: Io, gpa: Allocator, diag: *Diagnostics, dir: Io.Dir, cache_size: u64) SqlError!void {
        d.files = .{ .io = io, .dir = dir };
        d.store = LocalPageStore.init(gpa, io, d.files.files()) catch |err| return storageFailure(diag, err);
        errdefer d.store.deinit();
        const frame_count = std.math.cast(u32, cache_size / page_size) orelse std.math.maxInt(u32);
        d.pool = BufferPool.init(gpa, io, d.store.store(), frame_count) catch return diag.outOfMemory();
        d.catalog = .init(gpa, &d.pool);
        d.lock = .init;
    }

    /// Writes all changes to stable storage. No statement may be running.
    pub fn flush(d: *Database, diag: *Diagnostics) SqlError!void {
        d.pool.flush() catch |err| return storageFailure(diag, err);
    }

    /// Changes since the last `flush` can be lost.
    pub fn close(d: *Database) void {
        d.catalog.deinit();
        d.pool.deinit();
        d.store.deinit();
        d.* = undefined;
    }
};
