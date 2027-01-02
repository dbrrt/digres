//! End-to-end tests for layered S3 storage: cold start into an empty directory, `remote` vs
//! `local` commit durability modes, writer fencing, compaction under S3 faults, and full `Server`
//! wire-protocol sessions.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const access = @import("../access.zig");
const Config = @import("../config.zig").Config;
const Control = @import("../control.zig").Control;
const database_mod = @import("../database.zig");
const Database = database_mod.Database;
const Diagnostics = @import("../diag.zig").Diagnostics;
const DirFiles = @import("../files.zig").DirFiles;
const Interrupt = @import("../interrupt.zig").Interrupt;
const Logger = @import("../log.zig").Logger;
const Maintenance = @import("../maintenance.zig").Maintenance;
const page_size = @import("../page.zig").size;
const parser = @import("../parser.zig");
const Column = @import("../protocol.zig").Column;
const Report = @import("../diag.zig").Report;
const s3_client_mod = @import("../s3/client.zig");
const s3_credentials = @import("../s3/credentials.zig");
const Endpoint = @import("../s3/endpoint.zig").Endpoint;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const s3_store = @import("../s3/store.zig");
const Server = @import("../server.zig").Server;
const server_test = @import("../server_test.zig");
const Sim = @import("../sim.zig").Sim;
const statement = @import("../statement.zig");
const Transaction = @import("../transaction.zig").Transaction;

const gpa = testing.allocator;
const static_source: s3_credentials.Source = .{ .static = .{ .access_key = "key", .secret_key = "secret" } };

const ClientCollector = struct {
    arena: Allocator,
    rows: *std.ArrayList([]const u8),

    pub fn rowDescription(_: ClientCollector, _: []const Column) !void {}

    pub fn dataRow(c: ClientCollector, values: []const ?[]const u8) !void {
        var line: std.ArrayList(u8) = .empty;
        for (values, 0..) |v, i| {
            if (i > 0) line.append(c.arena, '|') catch return error.WriteFailed;
            line.appendSlice(c.arena, v orelse "NULL") catch return error.WriteFailed;
        }
        c.rows.append(c.arena, line.toOwnedSlice(c.arena) catch return error.WriteFailed) catch return error.WriteFailed;
    }

    pub fn report(_: ClientCollector, _: Report) !void {}
};

const S3ClientRig = struct {
    arena: std.heap.ArenaAllocator,
    provider: s3_credentials.Provider,
    client: s3_client_mod.Client,

    fn init(rig: *S3ClientRig, io: Io, service: *FakeS3) !void {
        rig.arena = .init(gpa);
        errdefer rig.arena.deinit();
        const transport = service.transport();
        rig.provider = .init(gpa, io, transport, &.{static_source});
        rig.client = .{
            .io = io,
            .gpa = gpa,
            .transport = transport,
            .endpoint = try .init(rig.arena.allocator(), .{
                .bucket = FakeS3.bucket,
                .prefix = "db/",
                .url = "https://" ++ FakeS3.host,
            }),
            .credentials = &rig.provider,
        };
    }

    fn deinit(rig: *S3ClientRig) void {
        rig.provider.deinit();
        rig.arena.deinit();
    }

    fn store(rig: *S3ClientRig) @import("../blob_store.zig").BlobStore {
        return s3_store.store(&rig.client);
    }
};

fn execSql(
    io: Io,
    db: *Database,
    diag: *Diagnostics,
    arena: Allocator,
    sql: []const u8,
) ![]const []const u8 {
    var interrupt: Interrupt = .{ .io = io };
    var tx: Transaction = undefined;
    tx.init(gpa, &db.catalog, &db.transactions, &db.locks, &interrupt, 1);
    defer tx.deinit();

    var rows: std.ArrayList([]const u8) = .empty;
    errdefer tx.rollback();

    const statements = try parser.parse(diag, arena, sql);
    for (statements) |stmt| {
        var ctx: statement.Context = .{
            .gpa = gpa,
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
        _ = try statement.run(&ctx, ClientCollector{ .arena = arena, .rows = &rows }, stmt.kind, sql);
    }
    try tx.commit(diag);
    return rows.items;
}

fn dbOptions(s3: database_mod.S3Options) database_mod.Options {
    return .{
        .cache_size = 16 * page_size,
        .segment_blocks = 4,
        .wal = .{ .segment_size = 32_768, .buffer_size = 2 * @import("../wal.zig").max_record_len },
        .max_wal_size = 128_000,
        .s3 = s3,
    };
}

test "layered database recovers into an empty directory from S3" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var sim1: Sim = .init(gpa, 1);
    defer sim1.deinit();
    var service: FakeS3 = .init(gpa, sim1.io(), 101);
    defer service.deinit();

    // Node 1: create, write, checkpoint, close.
    {
        var rig: S3ClientRig = undefined;
        try rig.init(sim1.io(), &service);
        defer rig.deinit();

        const bs = rig.store();
        try s3_store.probe(bs, 1);

        var diag: Diagnostics = .init(gpa);
        defer diag.deinit();
        const opts = dbOptions(.{
            .blob_store = bs,
            .commit_durability = .remote,
            .compaction_threshold = 2,
        });
        try Database.create(sim1.io(), gpa, &diag, sim1.files(), opts);

        var db: Database = undefined;
        try db.open(sim1.io(), gpa, &diag, sim1.files(), opts);
        defer db.close();

        _ = try execSql(sim1.io(), &db, &diag, arena.allocator(), "CREATE TABLE city (id int, name text)");
        _ = try execSql(sim1.io(), &db, &diag, arena.allocator(), "INSERT INTO city VALUES (1, 'Paris'), (2, 'Lyon')");
        _ = try execSql(sim1.io(), &db, &diag, arena.allocator(), "UPDATE city SET name = 'Marseille' WHERE id = 2");
        try db.checkpoint(&diag);
    }

    // Node 2: completely empty Sim directory restores control, wal, xact, catalog, and data.
    {
        var sim2: Sim = .init(gpa, 2);
        defer sim2.deinit();
        service.io = sim2.io();
        var rig: S3ClientRig = undefined;
        try rig.init(sim2.io(), &service);
        defer rig.deinit();

        var diag: Diagnostics = .init(gpa);
        defer diag.deinit();
        const opts = dbOptions(.{
            .blob_store = rig.store(),
            .commit_durability = .remote,
            .compaction_threshold = 2,
        });

        try testing.expectEqual(null, try Control.load(&diag, sim2.files()));

        var db: Database = undefined;
        try db.open(sim2.io(), gpa, &diag, sim2.files(), opts);
        defer db.close();

        try testing.expect((try Control.load(&diag, sim2.files())) != null);
        const rows = try execSql(sim2.io(), &db, &diag, arena.allocator(), "SELECT id, name FROM city ORDER BY id");
        try testing.expectEqual(2, rows.len);
        try testing.expectEqualStrings("1|Paris", rows[0]);
        try testing.expectEqualStrings("2|Marseille", rows[1]);

        _ = try execSql(sim2.io(), &db, &diag, arena.allocator(), "INSERT INTO city VALUES (3, 'Nice')");
        try db.checkpoint(&diag);
        _ = try db.compactIfNeeded();
    }

    // Node 3: empty directory after compaction still reads everything cleanly.
    {
        var sim3: Sim = .init(gpa, 3);
        defer sim3.deinit();
        service.io = sim3.io();
        var rig: S3ClientRig = undefined;
        try rig.init(sim3.io(), &service);
        defer rig.deinit();

        var diag: Diagnostics = .init(gpa);
        defer diag.deinit();
        var db: Database = undefined;
        try db.open(sim3.io(), gpa, &diag, sim3.files(), dbOptions(.{
            .blob_store = rig.store(),
            .commit_durability = .remote,
        }));
        defer db.close();

        const rows = try execSql(sim3.io(), &db, &diag, arena.allocator(), "SELECT id, name FROM city ORDER BY id");
        try testing.expectEqual(3, rows.len);
        try testing.expectEqualStrings("1|Paris", rows[0]);
        try testing.expectEqualStrings("2|Marseille", rows[1]);
        try testing.expectEqualStrings("3|Nice", rows[2]);
    }
}

test "commit_durability remote survives local wipe without checkpoint; local matches documented loss" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    // 1. Remote mode: committed transactions without a checkpoint survive losing the local dir.
    {
        var sim1: Sim = .init(gpa, 10);
        defer sim1.deinit();
        var service: FakeS3 = .init(gpa, sim1.io(), 201);
        defer service.deinit();

        var rig1: S3ClientRig = undefined;
        try rig1.init(sim1.io(), &service);
        defer rig1.deinit();

        var diag: Diagnostics = .init(gpa);
        defer diag.deinit();
        const opts = dbOptions(.{ .blob_store = rig1.store(), .commit_durability = .remote });
        try Database.create(sim1.io(), gpa, &diag, sim1.files(), opts);

        var db1: Database = undefined;
        try db1.open(sim1.io(), gpa, &diag, sim1.files(), opts);
        _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "CREATE TABLE items (id int, tag text)");
        _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "INSERT INTO items VALUES (1, 'remote-1'), (2, 'remote-2')");
        // Close without checkpointing!
        db1.close();

        var sim2: Sim = .init(gpa, 11);
        defer sim2.deinit();
        service.io = sim2.io();
        var rig2: S3ClientRig = undefined;
        try rig2.init(sim2.io(), &service);
        defer rig2.deinit();

        var db2: Database = undefined;
        try db2.open(sim2.io(), gpa, &diag, sim2.files(), dbOptions(.{
            .blob_store = rig2.store(),
            .commit_durability = .remote,
        }));
        defer db2.close();

        try testing.expect(db2.replayed_count > 0);
        const rows = try execSql(sim2.io(), &db2, &diag, arena.allocator(), "SELECT id, tag FROM items ORDER BY id");
        try testing.expectEqual(2, rows.len);
        try testing.expectEqualStrings("1|remote-1", rows[0]);
        try testing.expectEqualStrings("2|remote-2", rows[1]);
    }

    // 2. Local mode: survives local restart, loses un-uploaded commits on local wipe,
    //    and preserves commits once uploadWalIfDue ships them.
    {
        var sim1: Sim = .init(gpa, 20);
        defer sim1.deinit();
        var service: FakeS3 = .init(gpa, sim1.io(), 202);
        defer service.deinit();

        var rig1: S3ClientRig = undefined;
        try rig1.init(sim1.io(), &service);
        defer rig1.deinit();

        var diag: Diagnostics = .init(gpa);
        defer diag.deinit();
        const local_s3: database_mod.S3Options = .{
            .blob_store = rig1.store(),
            .commit_durability = .local,
            .wal_upload_batch_size = 1 << 20,
            .wal_upload_interval = .fromSeconds(60),
        };
        try Database.create(sim1.io(), gpa, &diag, sim1.files(), dbOptions(local_s3));

        {
            var db1: Database = undefined;
            try db1.open(sim1.io(), gpa, &diag, sim1.files(), dbOptions(local_s3));
            _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "CREATE TABLE items (id int, tag text)");
            try db1.checkpoint(&diag);

            // Commit locally without triggering WAL upload.
            _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "INSERT INTO items VALUES (1, 'local-only-crash-ok')");
            try testing.expectEqual(false, try db1.uploadWalIfDue());
            db1.close();
        }

        // Reopen on the SAME local directory: local WAL recovers row 1 (and open() checkpoints it).
        {
            var db1_reopen: Database = undefined;
            try db1_reopen.open(sim1.io(), gpa, &diag, sim1.files(), dbOptions(local_s3));
            const rows_before = try execSql(sim1.io(), &db1_reopen, &diag, arena.allocator(), "SELECT id, tag FROM items ORDER BY id");
            try testing.expectEqual(1, rows_before.len);
            try testing.expectEqualStrings("1|local-only-crash-ok", rows_before[0]);

            // Row 2 stays local-only (neither uploaded nor checkpointed).
            _ = try execSql(sim1.io(), &db1_reopen, &diag, arena.allocator(), "INSERT INTO items VALUES (2, 'lost-on-wipe')");
            try testing.expectEqual(false, try db1_reopen.uploadWalIfDue());
            db1_reopen.close();
        }

        // Wipe local directory (new empty Sim): row 1 is durable in S3, row 2 is lost as documented.
        var sim2: Sim = .init(gpa, 21);
        defer sim2.deinit();
        service.io = sim2.io();
        var rig2: S3ClientRig = undefined;
        try rig2.init(sim2.io(), &service);
        defer rig2.deinit();
        const local_s3_2: database_mod.S3Options = .{
            .blob_store = rig2.store(),
            .commit_durability = .local,
            .wal_upload_batch_size = 1 << 20,
            .wal_upload_interval = .fromSeconds(60),
        };

        var db2: Database = undefined;
        try db2.open(sim2.io(), gpa, &diag, sim2.files(), dbOptions(local_s3_2));
        {
            const rows = try execSql(sim2.io(), &db2, &diag, arena.allocator(), "SELECT id, tag FROM items ORDER BY id");
            try testing.expectEqual(1, rows.len);
            try testing.expectEqualStrings("1|local-only-crash-ok", rows[0]);

            // Now insert row 3 and let uploadWalIfDue ship it after the batch interval elapses.
            _ = try execSql(sim2.io(), &db2, &diag, arena.allocator(), "INSERT INTO items VALUES (3, 'uploaded-by-batch')");
            sim2.advance(.fromSeconds(61));
            try testing.expectEqual(true, try db2.uploadWalIfDue());
            db2.close();
        }

        // Wipe local again: row 3 was uploaded by background WAL batch and survives!
        var sim3: Sim = .init(gpa, 22);
        defer sim3.deinit();
        service.io = sim3.io();
        var rig3: S3ClientRig = undefined;
        try rig3.init(sim3.io(), &service);
        defer rig3.deinit();

        var db3: Database = undefined;
        try db3.open(sim3.io(), gpa, &diag, sim3.files(), dbOptions(.{
            .blob_store = rig3.store(),
            .commit_durability = .local,
        }));
        defer db3.close();

        const rows = try execSql(sim3.io(), &db3, &diag, arena.allocator(), "SELECT id, tag FROM items ORDER BY id");
        try testing.expectEqual(2, rows.len);
        try testing.expectEqualStrings("1|local-only-crash-ok", rows[0]);
        try testing.expectEqualStrings("3|uploaded-by-batch", rows[1]);
    }
}

test "layered database handles S3 faults during transactions, checkpoints, compaction, and recovery" {
    for (0..3) |seed| {
        var sim1: Sim = .init(gpa, 30 + seed);
        defer sim1.deinit();
        var service: FakeS3 = .init(gpa, sim1.io(), 300 + seed);
        defer service.deinit();

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        {
            var rig1: S3ClientRig = undefined;
            try rig1.init(sim1.io(), &service);
            defer rig1.deinit();

            var diag: Diagnostics = .init(gpa);
            defer diag.deinit();
            const opts = dbOptions(.{
                .blob_store = rig1.store(),
                .commit_durability = .remote,
                .compaction_threshold = 2,
            });
            try Database.create(sim1.io(), gpa, &diag, sim1.files(), opts);

            var db1: Database = undefined;
            try db1.open(sim1.io(), gpa, &diag, sim1.files(), opts);
            defer db1.close();

            // Enable S3 faults (including lost_response, not_sent, throttled, internal_error, slow).
            service.faults = .{
                .not_sent = 60,
                .lost_response = 60,
                .throttled = 80,
                .internal_error = 50,
                .slow = 40,
            };

            _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "CREATE TABLE ledger (k int, v int)");
            try db1.checkpoint(&diag);

            for (1..10) |i| {
                const sql = try std.fmt.allocPrint(arena.allocator(), "INSERT INTO ledger VALUES ({d}, {d})", .{ i, i * 10 });
                _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), sql);
                if (i % 3 == 0) {
                    try db1.checkpoint(&diag);
                    _ = try db1.compactIfNeeded();
                }
            }
            _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "DELETE FROM ledger WHERE k = 4");
            _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "UPDATE ledger SET v = 999 WHERE k = 5");
            _ = try execSql(sim1.io(), &db1, &diag, arena.allocator(), "VACUUM ledger");
        }

        // Recover into an empty directory while faults remain active.
        {
            var sim2: Sim = .init(gpa, 40 + seed);
            defer sim2.deinit();
            service.io = sim2.io();
            var rig2: S3ClientRig = undefined;
            try rig2.init(sim2.io(), &service);
            defer rig2.deinit();

            var diag: Diagnostics = .init(gpa);
            defer diag.deinit();
            var db2: Database = undefined;
            try db2.open(sim2.io(), gpa, &diag, sim2.files(), dbOptions(.{
                .blob_store = rig2.store(),
                .commit_durability = .remote,
            }));
            defer db2.close();

            const rows = try execSql(sim2.io(), &db2, &diag, arena.allocator(), "SELECT k, v FROM ledger ORDER BY k");
            try testing.expectEqual(8, rows.len);
            try testing.expectEqualStrings("1|10", rows[0]);
            try testing.expectEqualStrings("2|20", rows[1]);
            try testing.expectEqualStrings("3|30", rows[2]);
            try testing.expectEqualStrings("5|999", rows[3]);
            try testing.expectEqualStrings("9|90", rows[7]);
        }
    }
}

test "two writers on one S3 bucket fence the old writer and preserve durable commits" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var sim_a: Sim = .init(gpa, 50);
    defer sim_a.deinit();
    var service: FakeS3 = .init(gpa, sim_a.io(), 401);
    defer service.deinit();

    var rig_a: S3ClientRig = undefined;
    try rig_a.init(sim_a.io(), &service);
    defer rig_a.deinit();

    var diag_a: Diagnostics = .init(gpa);
    defer diag_a.deinit();
    const opts_a = dbOptions(.{ .blob_store = rig_a.store(), .commit_durability = .remote });
    try Database.create(sim_a.io(), gpa, &diag_a, sim_a.files(), opts_a);

    var db_a: Database = undefined;
    try db_a.open(sim_a.io(), gpa, &diag_a, sim_a.files(), opts_a);
    defer db_a.close();

    _ = try execSql(sim_a.io(), &db_a, &diag_a, arena.allocator(), "CREATE TABLE events (id int, msg text)");
    _ = try execSql(sim_a.io(), &db_a, &diag_a, arena.allocator(), "INSERT INTO events VALUES (1, 'from-a-checkpointed')");
    try db_a.checkpoint(&diag_a);
    _ = try execSql(sim_a.io(), &db_a, &diag_a, arena.allocator(), "INSERT INTO events VALUES (2, 'from-a-remote-wal')");

    // Writer B opens on an empty directory and takes over the manifest epoch.
    var sim_b: Sim = .init(gpa, 51);
    defer sim_b.deinit();
    service.io = sim_b.io();
    var rig_b: S3ClientRig = undefined;
    try rig_b.init(sim_b.io(), &service);
    defer rig_b.deinit();

    var diag_b: Diagnostics = .init(gpa);
    defer diag_b.deinit();
    var db_b: Database = undefined;
    try db_b.open(sim_b.io(), gpa, &diag_b, sim_b.files(), dbOptions(.{
        .blob_store = rig_b.store(),
        .commit_durability = .remote,
    }));
    defer db_b.close();

    const rows_b = try execSql(sim_b.io(), &db_b, &diag_b, arena.allocator(), "SELECT id, msg FROM events ORDER BY id");
    try testing.expectEqual(2, rows_b.len);
    try testing.expectEqualStrings("1|from-a-checkpointed", rows_b[0]);
    try testing.expectEqualStrings("2|from-a-remote-wal", rows_b[1]);

    // Writer A attempts to commit after takeover -> fenced and marked failed!
    service.io = sim_a.io();
    try testing.expectError(
        error.SqlError,
        execSql(sim_a.io(), &db_a, &diag_a, arena.allocator(), "INSERT INTO events VALUES (99, 'stale-from-a')"),
    );
    try testing.expect(db_a.hasFailed());

    // Writer B continues cleanly and its data is durable.
    service.io = sim_b.io();
    _ = try execSql(sim_b.io(), &db_b, &diag_b, arena.allocator(), "INSERT INTO events VALUES (3, 'from-b')");
    try db_b.checkpoint(&diag_b);

    const rows_b2 = try execSql(sim_b.io(), &db_b, &diag_b, arena.allocator(), "SELECT id, msg FROM events ORDER BY id");
    try testing.expectEqual(3, rows_b2.len);
    try testing.expectEqualStrings("3|from-b", rows_b2[2]);
}

const ServerRig = struct {
    tmp: testing.TmpDir,
    config: Config,
    diag: Diagnostics,
    log_writer: Io.Writer.Discarding,
    logger: Logger,
    files: DirFiles,
    s3_rig: S3ClientRig,
    database: Database,
    maintenance: Maintenance,
    server: Server,
    is_running: bool,
    path_buffer: [std.fs.max_path_bytes]u8,
    path: []const u8,

    fn init(f: *ServerRig, service: *FakeS3, create_new: bool) !void {
        const io = testing.io;
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.config = .init(io, gpa);
        errdefer f.config.deinit();
        f.diag = .init(gpa);
        errdefer f.diag.deinit();
        f.log_writer = .init(&.{});
        f.logger = .{ .io = io, .writer = &f.log_writer.writer };

        const directory = f.path_buffer[0..try f.tmp.dir.realPath(io, &f.path_buffer)];
        try f.config.set(&f.diag, "listen_address", "", .file);
        try f.config.set(&f.diag, "unix_socket_directory", directory, .file);
        const suffix = try std.fmt.bufPrint(f.path_buffer[directory.len..], "/.s.PGSQL.{d}", .{f.config.getInteger("port")});
        f.path = f.path_buffer[0 .. directory.len + suffix.len];
        f.files = .{ .io = io, .dir = f.tmp.dir };

        try f.s3_rig.init(io, service);
        errdefer f.s3_rig.deinit();

        const opts = dbOptions(.{
            .blob_store = f.s3_rig.store(),
            .commit_durability = .remote,
            .compaction_threshold = 2,
        });
        if (create_new) try Database.create(io, gpa, &f.diag, f.files.files(), opts);
        try f.database.open(io, gpa, &f.diag, f.files.files(), opts);
        errdefer f.database.close();

        try f.maintenance.start(io, gpa, &f.database, &f.logger);
        errdefer f.maintenance.stop();

        try f.server.start(&f.diag, .{
            .io = io,
            .gpa = gpa,
            .config = &f.config,
            .logger = &f.logger,
            .dir = f.tmp.dir,
            .database = &f.database,
            .access_rules = access.default_file,
        });
        f.is_running = true;
    }

    fn deinit(f: *ServerRig) void {
        if (f.is_running) {
            f.server.stop();
            f.is_running = false;
        }
        f.maintenance.stop();
        f.database.close();
        f.s3_rig.deinit();
        f.diag.deinit();
        f.config.deinit();
        f.tmp.cleanup();
    }

    fn login(f: *ServerRig, c: *server_test.Client) !void {
        c.init(try (try net.UnixAddress.init(f.path)).connect(testing.io));
        errdefer c.close();
        var len: u32 = 9;
        const params = [_][]const u8{ "user", "ann", "database", "postgres" };
        for (params) |p| len += @intCast(p.len + 1);
        const w = &c.writer.interface;
        try w.writeInt(u32, len, .big);
        try w.writeInt(u32, 3 << 16, .big);
        for (params) |p| {
            try w.writeAll(p);
            try w.writeByte(0);
        }
        try w.writeByte(0);
        try w.flush();
        _ = try c.reply();
    }
};

test "Server over wire protocol backed by FakeS3 recovers on a new empty directory" {
    var service: FakeS3 = .init(gpa, testing.io, 501);
    defer service.deinit();

    // Start first server instance, run SQL over the wire, then shut down.
    {
        var rig: ServerRig = undefined;
        try rig.init(&service, true);
        defer rig.deinit();

        var client: server_test.Client = undefined;
        try rig.login(&client);
        defer client.close();

        try client.expect("CREATE TABLE; I", "CREATE TABLE users (id int, name text)");
        try client.expect("INSERT 0 2; I", "INSERT INTO users VALUES (1, 'Alice'), (2, 'Bob')");
        try client.expect("UPDATE 1; I", "UPDATE users SET name = 'Bobby' WHERE id = 2");
        try client.expect("VACUUM; I", "VACUUM users");
        try client.expect("1 Alice 2 Bobby SELECT 2; I", "SELECT id, name FROM users ORDER BY id");
    }

    // Start a brand-new server instance on an empty temp directory against the same S3 bucket.
    {
        var rig2: ServerRig = undefined;
        try rig2.init(&service, false);
        defer rig2.deinit();

        var client2: server_test.Client = undefined;
        try rig2.login(&client2);
        defer client2.close();

        try client2.expect("1 Alice 2 Bobby SELECT 2; I", "SELECT id, name FROM users ORDER BY id");
    }
}
