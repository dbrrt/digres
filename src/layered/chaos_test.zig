//! Deterministic multi-seed S3 chaos soak test: exercises random SQL workloads, multi-layer
//! checkpoints, tiered compaction, multi-branch GC, client-side AES-256-GCM encryption + key
//! rotation, S3 transport/service faults, local power crashes, total local disk wipes, and
//! split-brain writer takeovers, verifying that NO acknowledged remote commit is ever lost (wave 100).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const branch_mod = @import("branch.zig");
const compact_mod = @import("compact.zig");
const Column = @import("../protocol.zig").Column;
const database_mod = @import("../database.zig");
const Database = database_mod.Database;
const Diagnostics = @import("../diag.zig").Diagnostics;
const encryption = @import("encryption.zig");
const EncryptedBlobStore = encryption.EncryptedBlobStore;
const KeyRing = encryption.KeyRing;
const Interrupt = @import("../interrupt.zig").Interrupt;
const metrics_mod = @import("metrics.zig");
const MeteredBlobStore = metrics_mod.MeteredBlobStore;
const MeteredTransport = metrics_mod.MeteredTransport;
const StorageMetrics = metrics_mod.StorageMetrics;
const Page = @import("../page.zig").Page;
const page_size = @import("../page.zig").size;
const parser = @import("../parser.zig");
const Report = @import("../diag.zig").Report;
const s3_client_mod = @import("../s3/client.zig");
const s3_credentials = @import("../s3/credentials.zig");
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const s3_store = @import("../s3/store.zig");
const Sim = @import("../sim.zig").Sim;
const statement = @import("../statement.zig");
const Transaction = @import("../transaction.zig").Transaction;
const wal_mod = @import("../wal.zig");

const gpa = testing.allocator;
const first_seed = @import("build_options").seed;
const configured_crashes = @import("build_options").crashes;

const table_count = 3;
const static_source: s3_credentials.Source = .{
    .static = .{ .access_key = "key", .secret_key = "secret" },
};

const Client = struct {
    arena: Allocator,
    rows: *std.ArrayList([2][]const u8),

    pub fn rowDescription(_: Client, _: []const Column) !void {}

    pub fn dataRow(client: Client, values: []const ?[]const u8) !void {
        const row = client.rows.addOne(client.arena) catch return error.WriteFailed;
        for (values, row) |v, *copy| copy.* = client.arena.dupe(u8, v.?) catch return error.WriteFailed;
    }

    pub fn report(_: Client, _: Report) !void {}
};

const Version = struct { number: u32, len: u16 };
const Rows = std.AutoArrayHashMapUnmanaged(u32, Version);
const Tables = [table_count]?Rows;

const Change = struct {
    steps: []const Step,
    after: Tables,

    const Step = union(enum) {
        statement: []const u8,
        savepoint,
        rollback,
    };
};

const ChaosMachine = struct {
    seed: u64,
    prng: std.Random.DefaultPrng,

    /// Dedicated simulated clock/RNG for the S3 service so wiping `node_sim` never invalidates S3 `Io`.
    s3_sim: Sim,
    service: FakeS3,
    metrics: StorageMetrics,
    metered_transport: MeteredTransport,
    endpoint_arena: ArenaAllocator,
    provider: s3_credentials.Provider,
    s3_client: s3_client_mod.Client,
    raw_s3_store: BlobStore,

    encrypted_mode: bool,
    keyring: KeyRing,
    encrypted_store: EncryptedBlobStore,
    metered_store: MeteredBlobStore,
    active_key_id: u32 = 1,

    node_sim: Sim,
    next_node_seed: u64,
    database: Database,
    is_running: bool = false,
    diag: Diagnostics,
    interrupt: Interrupt,
    tx: Transaction,
    arena: ArenaAllocator,

    tables: Tables = @splat(null),
    next_id: u32 = 0,
    next_version: u32 = 0,
    has_snap_branch: bool = false,

    acknowledged_commits: u64 = 0,
    wipes_performed: u64 = 0,
    takeovers_performed: u64 = 0,
    compactions_performed: u64 = 0,

    /// Initializes the chaos rig in place (`self` must not move after `init`).
    fn init(m: *ChaosMachine, seed: u64) !void {
        const encrypted_mode = (seed % 2 == 1);
        m.* = .{
            .seed = seed,
            .prng = .init(seed ^ 0x9e3779b97f4a7c15),
            .s3_sim = .init(gpa, seed *% 13 + 1),
            .service = undefined,
            .metrics = .{},
            .metered_transport = undefined,
            .endpoint_arena = .init(gpa),
            .provider = undefined,
            .s3_client = undefined,
            .raw_s3_store = undefined,
            .encrypted_mode = encrypted_mode,
            .keyring = undefined,
            .encrypted_store = undefined,
            .metered_store = undefined,
            .node_sim = .init(gpa, seed *% 13 + 2),
            .next_node_seed = seed *% 13 + 100,
            .database = undefined,
            .diag = .init(gpa),
            .interrupt = undefined,
            .tx = undefined,
            .arena = .init(gpa),
        };
        errdefer {
            m.arena.deinit();
            m.diag.deinit();
            m.node_sim.deinit();
            m.endpoint_arena.deinit();
            m.s3_sim.deinit();
        }

        const s3_io = m.s3_sim.io();
        m.service = .init(gpa, s3_io, seed *% 13 + 3);
        errdefer m.service.deinit();

        if (encrypted_mode) {
            m.service.require_sse = true;
        }

        m.metered_transport = .init(m.service.transport(), &m.metrics);
        const transport = m.metered_transport.transport();
        m.provider = .init(gpa, s3_io, transport, &.{static_source});
        errdefer m.provider.deinit();

        m.s3_client = .{
            .io = s3_io,
            .gpa = gpa,
            .transport = transport,
            .endpoint = try .init(m.endpoint_arena.allocator(), .{
                .bucket = FakeS3.bucket,
                .prefix = "chaos/",
                .url = "https://" ++ FakeS3.host,
            }),
            .credentials = &m.provider,
            .options = .{
                // Keep retry deadline bounded so permanent fault storms fail cleanly and test recovery.
                .attempt_timeout = .fromSeconds(2),
                .deadline = .fromSeconds(8),
                .first_delay = .fromMilliseconds(20),
                .max_delay = .fromMilliseconds(250),
                .sse = if (encrypted_mode) .aes256 else .none,
            },
        };
        m.raw_s3_store = s3_store.store(&m.s3_client);

        var initial_key: encryption.Key = undefined;
        m.prng.random().bytes(&initial_key);
        m.keyring = try .init(gpa, s3_io, 1, initial_key);
        errdefer m.keyring.deinit();

        m.encrypted_store = .init(gpa, s3_io, m.raw_s3_store, &m.keyring);
        const base_store = if (encrypted_mode) m.encrypted_store.store() else m.raw_s3_store;
        m.metered_store = .init(base_store, &m.metrics);

        m.interrupt = .{ .io = m.node_sim.io() };
        try Database.create(m.node_sim.io(), gpa, &m.diag, m.node_sim.files(), m.dbOptions());
    }

    fn deinit(m: *ChaosMachine) void {
        if (m.is_running) m.stop();
        for (&m.tables) |*table| if (table.*) |*rows| rows.deinit(gpa);
        m.keyring.deinit();
        m.provider.deinit();
        m.service.deinit();
        m.endpoint_arena.deinit();
        m.arena.deinit();
        m.diag.deinit();
        m.node_sim.deinit();
        m.s3_sim.deinit();
    }

    fn blobStore(m: *ChaosMachine) BlobStore {
        return m.metered_store.store();
    }

    fn dbOptions(m: *ChaosMachine) database_mod.Options {
        return .{
            .cache_size = 12 * page_size,
            .segment_blocks = 3,
            .wal = .{
                .segment_size = 32_768,
                .buffer_size = 2 * wal_mod.max_record_len,
            },
            .max_wal_size = 256_000,
            .s3 = .{
                .blob_store = m.blobStore(),
                .commit_durability = .remote,
                .disk_cache_size = 12 * page_size,
                .compaction_threshold = 3,
                .compaction_size_ratio = 2,
                .read_ahead_pages = 8,
                .metrics = &m.metrics,
            },
        };
    }

    fn start(m: *ChaosMachine) !void {
        m.diag.clear();
        m.interrupt = .{ .io = m.node_sim.io() };
        try m.database.open(m.node_sim.io(), gpa, &m.diag, m.node_sim.files(), m.dbOptions());
        m.tx.init(gpa, &m.database.catalog, &m.database.transactions, &m.database.locks, &m.interrupt, 1);
        m.is_running = true;
    }

    fn stop(m: *ChaosMachine) void {
        m.tx.deinit();
        m.database.close();
        m.is_running = false;
    }

    fn clearAllFaults(m: *ChaosMachine) void {
        m.service.faults = .{};
        m.node_sim.faults = .{};
        m.node_sim.crash_after = null;
    }

    fn run(m: *ChaosMachine, steps: []const Change.Step) ![]const [2][]const u8 {
        m.diag.clear();
        errdefer m.tx.rollback();
        const arena = m.arena.allocator();
        var rows: std.ArrayList([2][]const u8) = .empty;
        for (steps) |step| switch (step) {
            .savepoint => try m.tx.savepoint(&m.diag),
            .rollback => {
                m.tx.rollbackLevel(m.tx.level());
                m.tx.releaseTo(m.tx.level() - 1);
            },
            .statement => |source| {
                var c: statement.Context = .{
                    .gpa = gpa,
                    .rt = .{
                        .diag = &m.diag,
                        .arena = arena,
                        .interrupt = &m.interrupt,
                        .catalog = &m.tx.catalog,
                        .user = "postgres",
                        .database = "postgres",
                    },
                    .tx = &m.tx,
                    .search_path = "public",
                };
                const statements = try parser.parse(&m.diag, arena, source);
                _ = try statement.run(&c, Client{ .arena = arena, .rows = &rows }, statements[0].kind, source);
            },
        };
        try m.tx.commit(&m.diag);
        return rows.items;
    }

    fn version(m: *ChaosMachine) Version {
        const random = m.prng.random();
        m.next_version += 1;
        return .{
            .number = m.next_version,
            .len = random.uintLessThan(u16, if (random.uintLessThan(u8, 8) == 0) 1400 else 80),
        };
    }

    fn text(arena: Allocator, v: Version) ![]const u8 {
        const bytes = try arena.alloc(u8, v.len);
        @memset(bytes, @intCast('a' + v.number % 26));
        return std.fmt.allocPrint(arena, "{d}:{s}", .{ v.number, bytes });
    }

    fn choose(m: *ChaosMachine) !Change {
        const random = m.prng.random();
        const arena = m.arena.allocator();
        var steps: std.ArrayList(Change.Step) = .empty;
        var tables = m.tables;

        if (random.uintLessThan(u8, 16) == 0) {
            const index = random.uintLessThan(usize, table_count);
            const source = if (tables[index] == null) "vacuum" else try std.fmt.allocPrint(arena, "vacuum t{d}", .{index});
            try steps.append(arena, .{ .statement = source });
            return .{ .steps = steps.items, .after = tables };
        }

        var saved: std.ArrayList(Tables) = .empty;
        const step_count = if (random.uintLessThan(u8, 4) == 0) random.intRangeAtMost(usize, 2, 5) else 1;
        for (0..step_count) |i| {
            if (i > 0) switch (random.uintLessThan(u8, 6)) {
                0, 1 => {
                    try steps.append(arena, .savepoint);
                    try saved.append(arena, tables);
                },
                2 => if (saved.pop()) |before| {
                    try steps.append(arena, .rollback);
                    tables = before;
                },
                else => {},
            };
            try steps.append(arena, .{ .statement = try m.chooseStatement(&tables) });
        }
        return .{ .steps = steps.items, .after = tables };
    }

    fn chooseStatement(m: *ChaosMachine, tables: *Tables) ![]const u8 {
        const random = m.prng.random();
        const arena = m.arena.allocator();
        const index = random.uintLessThan(usize, table_count);
        const old = tables[index] orelse {
            tables[index] = .empty;
            return std.fmt.allocPrint(arena, "create table t{d} (id int, v text)", .{index});
        };
        if (random.uintLessThan(u8, 32) == 0) {
            tables[index] = null;
            return std.fmt.allocPrint(arena, "drop table t{d}", .{index});
        }

        var rows = try old.clone(arena);
        var source: std.Io.Writer.Allocating = .init(arena);
        const out = &source.writer;
        if (rows.count() == 0 or (rows.count() < 60 and random.boolean())) {
            try out.print("insert into t{d} values ", .{index});
            const batch = random.intRangeAtMost(usize, 1, if (random.uintLessThan(u8, 4) == 0) 8 else 2);
            for (0..batch) |i| {
                const v = m.version();
                try rows.put(arena, m.next_id, v);
                try out.print("{s}({d}, '{s}')", .{ if (i > 0) ", " else "", m.next_id, try text(arena, v) });
                m.next_id += 1;
            }
        } else {
            const first = rows.keys()[random.uintLessThan(usize, rows.count())];
            const last = first + random.uintLessThan(u32, if (random.uintLessThan(u8, 4) == 0) 12 else 1);
            const new: ?Version = if (random.uintLessThan(u8, 3) > 0) m.version() else null;
            if (new) |v| {
                try out.print("update t{d} set v = '{s}'", .{ index, try text(arena, v) });
            } else {
                try out.print("delete from t{d}", .{index});
            }
            try out.print(" where id between {d} and {d}", .{ first, last });
            var i: usize = rows.count();
            while (i > 0) {
                i -= 1;
                const id = rows.keys()[i];
                if (id < first or id > last) continue;
                if (new) |v| rows.values()[i] = v else rows.swapRemoveAt(i);
            }
        }
        tables[index] = rows;
        return source.written();
    }

    fn keep(m: *ChaosMachine, tables: *const Tables) !void {
        for (&m.tables, tables) |*old, new| {
            const copy: ?Rows = if (new) |rows| try rows.clone(gpa) else null;
            if (old.*) |*rows| rows.deinit(gpa);
            old.* = copy;
        }
    }

    /// Runs randomized SQL transactions, checkpoints, layer compactions, and branch forks under
    /// S3 + disk faults. Returns the single unacknowledged in-flight transaction if a crash or
    /// fatal storage error interrupted it.
    fn work(m: *ChaosMachine, can_fail: bool, max_ops: usize) !?Change {
        const random = m.prng.random();
        for (0..max_ops) |_| {
            _ = m.arena.reset(.{ .retain_with_limit = 1 << 20 });

            // Interleave checkpoints, tiered compaction + GC, and copy-on-write branch churn.
            if (m.database.isCheckpointDue() or random.uintLessThan(u8, 5) == 0) {
                m.diag.clear();
                m.database.checkpoint(&m.diag) catch |err| {
                    if (!can_fail and !m.node_sim.crashed) return err;
                };
                if (m.node_sim.crashed or m.database.hasFailed()) return null;
            }

            if (random.uintLessThan(u8, 6) == 0) {
                if (m.database.compactIfNeeded()) |res| {
                    if (res.compacted) m.compactions_performed += 1;
                } else |err| {
                    if (!can_fail and !m.node_sim.crashed) return err;
                }
                if (m.node_sim.crashed or m.database.hasFailed()) return null;
            }

            if (random.uintLessThan(u8, 12) == 0) {
                if (!m.has_snap_branch) {
                    if (branch_mod.createBranch(gpa, m.s3_sim.io(), m.blobStore(), "chaos-snap", .{})) |info| {
                        var owned = info;
                        owned.deinit(gpa);
                        m.has_snap_branch = true;
                    } else |err| {
                        if (!can_fail) return err;
                    }
                } else {
                    if (branch_mod.deleteBranch(gpa, m.blobStore(), "chaos-snap")) |_| {
                        m.has_snap_branch = false;
                    } else |err| {
                        if (!can_fail) return err;
                    }
                }
            }

            const change = try m.choose();
            if (m.run(change.steps)) |_| {
                try m.keep(&change.after);
                m.acknowledged_commits += 1;
                continue;
            } else |err| {
                if (!can_fail and !m.node_sim.crashed) return err;
            }

            if (m.node_sim.crashed or m.database.hasFailed()) return change;

            // The transaction rolled back cleanly without damaging the WAL or fencing the writer;
            // pause faults momentarily and assert in-memory + storage state matches `m.tables`.
            const saved_s3_faults = m.service.faults;
            const saved_sim_faults = m.node_sim.faults;
            const saved_crash_after = m.node_sim.crash_after;
            m.clearAllFaults();
            try m.check(null);
            m.service.faults = saved_s3_faults;
            m.node_sim.faults = saved_sim_faults;
            m.node_sim.crash_after = saved_crash_after;
        }
        return null;
    }

    /// Simulates one of three disaster recoveries:
    /// 0: Local power crash (`Sim.crash()` losing unsynced sectors/names) + recovery under optional faults
    /// 1: Complete machine loss (`node_sim` destroyed & replaced by an empty directory — S3-only recovery!)
    /// 2: Split-brain writer takeover (a new node takes over S3 while the old writer is still open,
    ///    proving the old writer is fenced and cannot overwrite S3)
    fn disasterAndRecover(m: *ChaosMachine, can_fail: bool) !void {
        const random = m.prng.random();
        const mode: u8 = if (!m.node_sim.crashed and !m.database.hasFailed() and random.uintLessThan(u8, 4) == 0)
            2
        else if (random.boolean())
            1
        else
            0;

        switch (mode) {
            2 => {
                // Split-brain takeover: new writer opens on a fresh node while `m.database` is STILL open!
                m.clearAllFaults();
                const new_seed = m.next_node_seed;
                m.next_node_seed += 1;
                var takeover_sim: Sim = .init(gpa, new_seed);
                errdefer takeover_sim.deinit();

                {
                    var takeover_diag: Diagnostics = .init(gpa);
                    defer takeover_diag.deinit();
                    var takeover_db: Database = undefined;
                    try takeover_db.open(takeover_sim.io(), gpa, &takeover_diag, takeover_sim.files(), m.dbOptions());
                    defer takeover_db.close();

                    // Old writer must now be fenced by S3's higher epoch!
                    try testing.expectError(error.SqlError, m.database.checkpoint(&m.diag));
                    try testing.expect(m.database.hasFailed());
                }

                m.stop();
                m.node_sim.deinit();
                m.node_sim = takeover_sim;
                try m.start();
                m.takeovers_performed += 1;
            },
            1 => {
                // Complete machine/disk wipe: every single durable byte must come from S3!
                m.stop();
                m.clearAllFaults();
                m.node_sim.deinit();
                const new_seed = m.next_node_seed;
                m.next_node_seed += 1;
                m.node_sim = .init(gpa, new_seed);

                // Periodically rotate client-side envelope encryption KEKs while offline between nodes!
                if (m.encrypted_mode and random.uintLessThan(u8, 3) == 0) {
                    m.active_key_id += 1;
                    var next_kek: encryption.Key = undefined;
                    random.bytes(&next_kek);
                    try m.keyring.addKey(m.active_key_id, next_kek);
                    try m.keyring.setActiveKey(m.active_key_id);
                    _ = try m.encrypted_store.rotateKeys(.{
                        .mode = if (random.boolean()) .rewrap_dek else .reencrypt_payload,
                    });
                }

                try m.start();
                m.wipes_performed += 1;
            },
            else => {
                // Sudden local power loss, optionally experiencing transient S3/disk faults during recovery.
                m.stop();
                var attempts: usize = 0;
                while (true) : (attempts += 1) {
                    if (random.uintLessThan(u8, 3) == 0) m.node_sim.kill() else try m.node_sim.crash();
                    m.clearAllFaults();
                    const inject_recovery_faults = can_fail and attempts < 2 and random.boolean();
                    if (inject_recovery_faults) {
                        m.service.faults = .{ .not_sent = 30, .throttled = 40, .lost_response = 20 };
                        m.node_sim.faults = .{ .sync = 15, .write = 10, .read = 5 };
                    }
                    m.start() catch |err| {
                        if (!inject_recovery_faults and !m.node_sim.crashed) return err;
                        continue;
                    };
                    break;
                }
                m.clearAllFaults();
                if (m.node_sim.crashed) return m.disasterAndRecover(can_fail);
            },
        }
    }

    /// Verifies that every acknowledged remote commit is present, and any single unacknowledged
    /// in-flight transaction (`open`) is present either atomically as a whole or not at all.
    fn check(m: *ChaosMachine, open: ?Change) !void {
        const arena = m.arena.allocator();
        var found: [table_count]?[]const [2][]const u8 = undefined;
        for (&found, 0..) |*rows, index| {
            const source = try std.fmt.allocPrint(arena, "select id, v from t{d}", .{index});
            rows.* = m.run(&.{.{ .statement = source }}) catch |err| none: {
                if (err != error.SqlError or m.diag.report.?.state != .undefined_table) return err;
                break :none null;
            };
        }
        compare(arena, &m.tables, &found) catch |err| {
            const change = open orelse return err;
            try compare(arena, &change.after, &found);
            try m.keep(&change.after);
        };
        try m.checkCatalog();
    }

    fn compare(arena: Allocator, expected: *const Tables, found: *const [table_count]?[]const [2][]const u8) !void {
        for (expected, found) |table, rows| {
            if (table == null and rows == null) continue;
            if (table == null) return error.TableCameBack;
            if (rows == null) return error.TableLost;
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            for (rows.?) |row| {
                const id = try std.fmt.parseInt(u32, row[0], 10);
                const v = table.?.get(id) orelse return error.UnknownRow;
                if (!std.mem.eql(u8, row[1], try text(arena, v))) return error.WrongVersion;
                if ((try seen.getOrPut(arena, id)).found_existing) return error.RowTwice;
            }
            if (seen.count() != table.?.count()) return error.RowLost;
        }
    }

    fn checkCatalog(m: *ChaosMachine) !void {
        var row_types: usize = 0;
        var types = m.database.catalog.types.valueIterator();
        while (types.next()) |t| {
            if (t.*.oid >= @import("../catalog_rows.zig").first_user_oid) row_types += 1;
        }
        var expected: usize = 0;
        for (m.tables) |table| {
            if (table != null) expected += 2;
        }
        if (row_types != expected) return error.LeftoverTypes;
    }

    fn checkPagesAndGc(m: *ChaosMachine) !void {
        try m.database.checkpoint(&m.diag);
        const store = m.database.store.store();
        var relations = m.database.catalog.relations.valueIterator();
        while (relations.next()) |relation| {
            const id = relation.*.heap.relation;
            for (0..try store.blockCount(id)) |block| {
                var page: Page = undefined;
                try store.read(.{ .relation = id, .block = @intCast(block) }, &page);
            }
        }
        // Run multi-root GC and verify all pages remain readable afterward.
        _ = try compact_mod.collectGarbageWithOptions(
            gpa,
            m.blobStore(),
            &m.database.store.layered.manifest,
            m.database.store.layered.manifest.peekNextSeq(),
            .{},
        );
        var relations_after = m.database.catalog.relations.valueIterator();
        while (relations_after.next()) |relation| {
            const id = relation.*.heap.relation;
            for (0..try store.blockCount(id)) |block| {
                var page: Page = undefined;
                try store.read(.{ .relation = id, .block = @intCast(block) }, &page);
            }
        }
    }
};

fn runSeedSoak(m: *ChaosMachine, rounds: usize) !void {
    try m.start();
    for (0..rounds) |round| {
        errdefer std.debug.print("chaos seed {d} round {d}\n", .{ m.seed, round });
        const random = m.prng.random();

        // Rotate through clean rounds and diverse S3 + disk fault profiles.
        const fault_profile = random.uintLessThan(u8, 6);
        const can_fail = fault_profile != 0;
        m.service.faults = switch (fault_profile) {
            0 => .{},
            1 => .{ .not_sent = 40, .lost_request = 30, .throttled = 50, .slow = 30 },
            2 => .{ .lost_response = 45, .internal_error = 40 },
            3 => .{ .late_request = 30, .lost_response = 30, .throttled = 30 },
            4 => .{ .not_sent = 25, .lost_request = 25, .lost_response = 25, .throttled = 35, .internal_error = 25, .slow = 25 },
            else => .{ .throttled = 70, .internal_error = 30 },
        };

        if (can_fail and random.boolean()) {
            m.node_sim.faults = switch (random.uintLessThan(u8, 3)) {
                0 => .{ .sync = 10, .write = 5 },
                1 => .{ .read = 8 },
                else => .{},
            };
        } else {
            m.node_sim.faults = .{};
        }

        if (random.uintLessThan(u8, 3) == 0) {
            m.node_sim.crash_after = 1 + random.uintLessThan(u64, 250);
        } else {
            m.node_sim.crash_after = null;
        }

        const max_ops = random.intRangeAtMost(usize, 5, 14);
        const open = try m.work(can_fail, max_ops);
        try m.disasterAndRecover(can_fail);
        try m.check(open);
        if (random.uintLessThan(u8, 4) == 0) try m.checkPagesAndGc();
    }

    // Final cold-wipe verification: wipe local disk completely one final time and confirm every
    // committed row, page checksum, encrypted object, and metric counter holds!
    m.stop();
    m.clearAllFaults();
    m.node_sim.deinit();
    m.node_sim = .init(gpa, m.next_node_seed);
    m.next_node_seed += 1;
    try m.start();
    try m.check(null);
    try m.checkPagesAndGc();

    // If encrypted mode was active, verify zero plaintext leaked into the raw S3 bucket!
    if (m.encrypted_mode) {
        var it = m.service.objects.iterator();
        while (it.next()) |entry| {
            const raw_bytes = entry.value_ptr.bytes;
            try testing.expect(raw_bytes.len >= encryption.header_len);
            try testing.expectEqualSlices(u8, encryption.magic, raw_bytes[0..8]);
            try testing.expectEqualStrings("AES256", entry.value_ptr.sse.algorithm);
        }
    }

    const snap = m.metrics.snapshot();
    try testing.expect(snap.http_requests >= m.service.request_count);
    try testing.expect(snap.put_requests > 0);
    try testing.expect(snap.bytes_uploaded > 0);
}

test "wave 100: S3 chaos soak under crashes and faults loses no remote commit" {
    const target_crashes: usize = if (builtin.mode == .Debug and configured_crashes == 100)
        16
    else
        configured_crashes;
    const rounds_per_seed: usize = if (builtin.mode == .Debug and configured_crashes == 100)
        4
    else
        @max(1, @min(target_crashes, 20));
    const seed_count: usize = std.math.divCeil(usize, target_crashes, rounds_per_seed) catch unreachable;

    var total_commits: u64 = 0;
    var total_wipes: u64 = 0;
    var total_takeovers: u64 = 0;

    for (first_seed..first_seed + seed_count) |seed| {
        var machine: ChaosMachine = undefined;
        try machine.init(seed);
        defer machine.deinit();
        errdefer |err| {
            std.debug.print("S3 chaos failure on seed {d}: {t}", .{ seed, err });
            if (machine.diag.report) |r| std.debug.print(": {s}", .{r.message});
            std.debug.print("\n", .{});
        }
        try runSeedSoak(&machine, rounds_per_seed);
        total_commits += machine.acknowledged_commits;
        total_wipes += machine.wipes_performed;
        total_takeovers += machine.takeovers_performed;
    }

    if (target_crashes >= 16) {
        try testing.expect(total_commits >= target_crashes * 2);
        try testing.expect(total_wipes > 0);
        try testing.expect(total_takeovers > 0);
    }
}
