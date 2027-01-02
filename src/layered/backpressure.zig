//! WAL upload backpressure and bounded local WAL disk quota during S3 slowdowns or outages
//! (wave 094).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const files_mod = @import("../files.zig");
const Files = files_mod.Files;
const Lsn = @import("../page.zig").Lsn;
const ManifestStore = @import("manifest.zig").ManifestStore;
const LayeredPageStore = @import("store.zig").LayeredPageStore;
const wal_mod = @import("../wal.zig");
const Wal = wal_mod.Wal;
const WalUploader = @import("wal_upload.zig").WalUploader;

pub const Options = struct {
    /// Hard budget (in bytes) for unpushed/unrecycled local WAL (`0` = unlimited).
    max_local_wal_bytes: u64 = 0,
    /// Soft watermark in per-mille (`0..1000`) of `max_local_wal_bytes` at which writers begin
    /// slowing down proportionally to upload lag.
    soft_limit_permille: u16 = 500,
    /// Minimum throttle sleep once `soft_limit` is exceeded.
    base_delay: Io.Duration = .fromMilliseconds(2),
    /// Maximum throttle sleep per write as usage approaches `max_local_wal_bytes`.
    max_delay: Io.Duration = .fromMilliseconds(50),
    /// Maximum wait time at the hard limit while retrying uploads before refusing the write with
    /// `error.NoSpaceLeft` so an S3 outage never fills the local disk.
    hard_timeout: Io.Duration = .fromMilliseconds(60),
};

pub const DrainHook = struct {
    ptr: *anyopaque,
    drainFn: *const fn (*anyopaque, target_lsn: Lsn) void,
};

pub const UploadBackpressure = struct {
    gpa: Allocator,
    io: Io,
    files: ?Files = null,
    segment_size: u32,
    manifest: *ManifestStore,
    uploader: *WalUploader,
    options: Options,
    drain_hook: ?DrainHook = null,

    throttled_writes: std.atomic.Value(u64) = .init(0),
    throttle_sleep_ns: std.atomic.Value(u64) = .init(0),
    rejected_writes: std.atomic.Value(u64) = .init(0),

    pub fn init(
        gpa: Allocator,
        io: Io,
        files: ?Files,
        segment_size: u32,
        manifest: *ManifestStore,
        uploader: *WalUploader,
        options: Options,
    ) UploadBackpressure {
        return .{
            .gpa = gpa,
            .io = io,
            .files = files,
            .segment_size = @max(1, segment_size),
            .manifest = manifest,
            .uploader = uploader,
            .options = options,
        };
    }

    pub fn attachPageStoreDrain(bp: *UploadBackpressure, page_store: *LayeredPageStore) void {
        bp.drain_hook = .{
            .ptr = page_store,
            .drainFn = drainPageStore,
        };
    }

    fn drainPageStore(ptr: *anyopaque, target_lsn: Lsn) void {
        const lps: *LayeredPageStore = @ptrCast(@alignCast(ptr));
        lps.uploadAndPublishWalUpTo(target_lsn) catch {};
    }

    pub fn walHook(bp: *UploadBackpressure) wal_mod.Backpressure {
        return .{
            .ptr = bp,
            .acquireFn = acquireFn,
        };
    }

    fn acquireFn(ptr: *anyopaque, current_lsn: Lsn, record_len: usize) wal_mod.Error!void {
        const bp: *UploadBackpressure = @ptrCast(@alignCast(ptr));
        return bp.acquire(current_lsn, record_len);
    }

    pub fn estimateUsageBytes(bp: *UploadBackpressure, projected_lsn: Lsn, include_dir_scan: bool) u64 {
        const uploaded = bp.uploader.uploadedLsn();
        const unpushed = projected_lsn -| uploaded;

        const ckpt = bp.manifest.checkpointLsn();
        const first_retained_lsn = (ckpt / bp.segment_size) * bp.segment_size;
        const unrecycled = projected_lsn -| first_retained_lsn;

        var usage = @max(unpushed, unrecycled);
        if (include_dir_scan) {
            if (bp.files) |f| {
                const disk_wal = measureWalDirBytes(bp.gpa, f);
                const written_approx = @max(uploaded, ckpt);
                const unushed_tail = projected_lsn -| written_approx;
                usage = @max(usage, @max(disk_wal, unushed_tail));
            }
        }
        return usage;
    }

    pub fn measureWalDirBytes(gpa: Allocator, files: Files) u64 {
        const names = files.list(gpa, wal_mod.directory) catch return 0;
        defer Files.freeList(gpa, names);

        var total: u64 = 0;
        var path_buf: [64]u8 = undefined;
        for (names) |name| {
            const path = std.fmt.bufPrint(&path_buf, wal_mod.directory ++ "/{s}", .{name}) catch continue;
            const f = files.open(path, .never) catch continue;
            defer f.close();
            total += f.length() catch 0;
        }
        return total;
    }

    pub fn acquire(bp: *UploadBackpressure, current_lsn: Lsn, record_len: usize) wal_mod.Error!void {
        const max_bytes = bp.options.max_local_wal_bytes;
        if (max_bytes == 0) return;

        const projected_lsn = current_lsn + record_len;
        const soft_permille: u64 = @min(1000, @as(u64, bp.options.soft_limit_permille));
        const soft_limit: u64 = (max_bytes * soft_permille) / 1000;

        var usage = bp.estimateUsageBytes(projected_lsn, false);
        if (usage < soft_limit) return;

        // Re-check with actual disk measurement once past soft watermark.
        usage = bp.estimateUsageBytes(projected_lsn, true);
        if (usage < soft_limit) return;

        if (bp.drain_hook) |dh| {
            dh.drainFn(dh.ptr, current_lsn);
            usage = bp.estimateUsageBytes(projected_lsn, true);
            if (usage < soft_limit) return;
        }

        if (usage > max_bytes) {
            const started = Io.Clock.awake.now(bp.io);
            const step_delay: Io.Duration = if (bp.options.base_delay.nanoseconds > 0)
                bp.options.base_delay
            else
                .fromMilliseconds(2);

            while (usage > max_bytes) {
                const elapsed = started.durationTo(Io.Clock.awake.now(bp.io));
                if (elapsed.nanoseconds >= bp.options.hard_timeout.nanoseconds) {
                    _ = bp.rejected_writes.fetchAdd(1, .monotonic);
                    return error.NoSpaceLeft;
                }
                _ = bp.throttled_writes.fetchAdd(1, .monotonic);
                bp.io.sleep(step_delay, .awake) catch {};
                _ = bp.throttle_sleep_ns.fetchAdd(@intCast(@max(0, step_delay.nanoseconds)), .monotonic);
                if (bp.drain_hook) |dh| dh.drainFn(dh.ptr, current_lsn);
                usage = bp.estimateUsageBytes(projected_lsn, true);
            }
            return;
        }

        // Between `soft_limit` and `max_bytes`: slow the writer proportionally to upload lag.
        const range = @max(1, max_bytes - soft_limit);
        const over = usage - soft_limit;
        const base_ns: i96 = bp.options.base_delay.nanoseconds;
        const max_ns: i96 = @max(base_ns, bp.options.max_delay.nanoseconds);
        const scaled_ns: i96 = base_ns + @divFloor((max_ns - base_ns) * @as(i96, over), @as(i96, range));
        const sleep_dur: Io.Duration = .{ .nanoseconds = scaled_ns };

        _ = bp.throttled_writes.fetchAdd(1, .monotonic);
        if (scaled_ns > 0) {
            bp.io.sleep(sleep_dur, .awake) catch {};
            _ = bp.throttle_sleep_ns.fetchAdd(@intCast(scaled_ns), .monotonic);
        }
    }
};

const testing = std.testing;
const Column = @import("../protocol.zig").Column;
const Database = @import("../database.zig").Database;
const Diagnostics = @import("../diag.zig").Diagnostics;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const Interrupt = @import("../interrupt.zig").Interrupt;
const parser = @import("../parser.zig");
const Report = @import("../diag.zig").Report;
const Sim = @import("../sim.zig").Sim;
const statement = @import("../statement.zig");
const Transaction = @import("../transaction.zig").Transaction;
const s3_client = @import("../s3/client.zig");
const s3_creds = @import("../s3/credentials.zig");
const s3_store = @import("../s3/store.zig");

const NoopCollector = struct {
    pub fn rowDescription(_: NoopCollector, _: []const Column) !void {}
    pub fn dataRow(_: NoopCollector, _: []const ?[]const u8) !void {}
    pub fn report(_: NoopCollector, _: Report) !void {}
};

fn execSqlNoop(io: Io, db: *Database, diag: *Diagnostics, sql: []const u8) !void {
    var sql_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer sql_arena.deinit();
    const a = sql_arena.allocator();

    var interrupt: Interrupt = .{ .io = io };
    var tx: Transaction = undefined;
    tx.init(testing.allocator, &db.catalog, &db.transactions, &db.locks, &interrupt, 1);
    defer tx.deinit();
    errdefer tx.rollback();

    const statements = try parser.parse(diag, a, sql);
    for (statements) |stmt| {
        var ctx: statement.Context = .{
            .gpa = testing.allocator,
            .rt = .{
                .diag = diag,
                .arena = a,
                .interrupt = &interrupt,
                .catalog = &tx.catalog,
                .user = "postgres",
                .database = "postgres",
            },
            .tx = &tx,
            .search_path = "public",
        };
        _ = try statement.run(&ctx, NoopCollector{}, stmt.kind, sql);
    }
    try tx.commit(diag);
}

test "wave 094: upload lag slows writers proportionally" {
    var sim: Sim = .init(testing.allocator, 940);
    defer sim.deinit();

    var blobs: @import("../blob_store.zig").MemoryBlobStore = .init(testing.allocator, sim.io());
    defer blobs.deinit();
    const bs = blobs.store();

    var ms: ManifestStore = try .create(testing.allocator, sim.io(), bs, 9400, 3);
    defer ms.deinit();

    var wal = try Wal.create(testing.allocator, sim.io(), sim.files(), 9400, .{
        .segment_size = 4096,
        .buffer_size = wal_mod.max_record_len,
    });
    defer wal.deinit();

    var uploader: WalUploader = .init(testing.allocator, sim.io(), bs, 9400, 1, 0, .{});
    var bp: UploadBackpressure = .init(testing.allocator, sim.io(), sim.files(), 4096, &ms, &uploader, .{
        .max_local_wal_bytes = 2048,
        .soft_limit_permille = 500, // 1024 bytes soft limit
        .base_delay = .fromMilliseconds(5),
        .max_delay = .fromMilliseconds(25),
        .hard_timeout = .fromMilliseconds(15),
    });
    wal.backpressure = bp.walHook();

    // Below soft limit: 0 throttling.
    var payload_small: [300]u8 = @splat('a');
    _ = try wal.append(.heap, 1, &payload_small);
    try testing.expectEqual(0, bp.throttled_writes.load(.monotonic));

    // Cross soft limit (1024 bytes) while staying <= 2048 bytes: writer is slowed!
    var payload_mid: [900]u8 = @splat('b');
    _ = try wal.append(.heap, 1, &payload_mid);
    _ = try wal.append(.heap, 1, &payload_small);
    try testing.expect(bp.throttled_writes.load(.monotonic) >= 1);
    try testing.expect(bp.throttle_sleep_ns.load(.monotonic) >= 5 * 1_000_000);

    // Cross hard limit (2048 bytes) with no drain: refused with NoSpaceLeft before filling disk!
    try testing.expectError(error.NoSpaceLeft, wal.append(.heap, 1, &payload_mid));
    try testing.expect(bp.rejected_writes.load(.monotonic) >= 1);
    try testing.expect(!wal.hasFailed());
}

test "wave 094: S3 outage never fills a capacity-bounded simulated disk and recovers once S3 returns" {
    var sim: Sim = .init(testing.allocator, 941);
    defer sim.deinit();

    var service: FakeS3 = .init(testing.allocator, sim.io(), 941);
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
        .options = .{
            .attempt_timeout = .fromMilliseconds(20),
            .deadline = .fromMilliseconds(50),
            .first_delay = .fromMilliseconds(5),
            .max_delay = .fromMilliseconds(15),
        },
    };
    const bs = s3_store.store(&client);

    const db_opts: @import("../database.zig").Options = .{
        .cache_size = 512 * 1024,
        .wal = .{ .segment_size = 64 * 1024, .buffer_size = 64 * 1024 },
        .s3 = .{
            .blob_store = bs,
            .commit_durability = .local,
            .disk_cache_size = 0,
            .max_local_wal_bytes = 128 * 1024,
        },
    };

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try Database.create(sim.io(), testing.allocator, &diag, sim.files(), db_opts);

    var db: Database = undefined;
    try db.open(sim.io(), testing.allocator, &diag, sim.files(), db_opts);
    defer db.close();

    try execSqlNoop(sim.io(), &db, &diag, "create table logs (id int, body text)");
    try db.checkpoint(&diag);

    // Impose a strict simulated disk capacity! (Current used + 300 KiB headroom; WAL quota is 128 KiB.)
    const disk_cap: u64 = sim.used + 300 * 1024;
    sim.faults.capacity = disk_cap;

    // Trigger a 100% S3 outage!
    service.faults = .{ .not_sent = 1000 };

    var accepted_during_outage: usize = 0;
    var refused_by_quota: usize = 0;
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        var sql_buf: [600]u8 = undefined;
        const filler = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ** 6;
        const sql = try std.fmt.bufPrint(&sql_buf, "insert into logs values ({d}, '{s}')", .{ i, filler });
        if (execSqlNoop(sim.io(), &db, &diag, sql)) |_| {
            accepted_during_outage += 1;
        } else |_| {
            refused_by_quota += 1;
            diag.clear();
            if (refused_by_quota >= 5) break;
        }
        try testing.expect(sim.used < disk_cap);
    }

    try testing.expect(accepted_during_outage > 0);
    try testing.expect(refused_by_quota >= 5);
    // Crucial: the disk NEVER filled up, and the WAL/Database did NOT enter fatal failure!
    try testing.expect(sim.used < disk_cap);
    try testing.expect(!db.hasFailed());

    // Now S3 recovers! Drain WAL via checkpoint (which recycles old WAL segments) and verify new writes work!
    service.faults = .{};
    try db.checkpoint(&diag);
    try testing.expect(sim.used < disk_cap);

    try execSqlNoop(sim.io(), &db, &diag, "insert into logs values (9999, 'after-recovery')");
}
