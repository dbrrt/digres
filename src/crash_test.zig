//! Runs statements on a simulated machine that fails in every way it can, and checks after each
//! restart that every acknowledged statement is there, and nothing that was never asked for.
//!
//! `zig build soak` does the same for much longer.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Column = @import("protocol.zig").Column;
const database_mod = @import("database.zig");
const Database = database_mod.Database;
const Diagnostics = @import("diag.zig").Diagnostics;
const Interrupt = @import("interrupt.zig").Interrupt;
const Page = @import("page.zig").Page;
const parser = @import("parser.zig");
const Report = @import("diag.zig").Report;
const Sim = @import("sim.zig").Sim;
const statement = @import("statement.zig");

const gpa = testing.allocator;
const first_seed = @import("build_options").seed;
const crash_count = @import("build_options").crashes;
/// More would only make the simulated disk slow: it never forgets a file.
const crashes_per_database = 50;
const table_count = 3;

const options: database_mod.Options = .{
    .cache_size = 12 * @import("page.zig").size,
    .segment_blocks = 3,
    .wal = .{ .segment_size = 50_000, .buffer_size = 2 * @import("wal.zig").max_record_len },
    .max_wal_size = 400_000,
};

/// Collects the rows of a query.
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

/// The value of a row, which is different for every statement.
const Version = struct { number: u32, len: u16 };
const Rows = std.AutoArrayHashMapUnmanaged(u32, Version);

/// What a statement does to one table. Null means that there is no such table.
const Change = struct {
    table: usize,
    source: []const u8,
    after: ?Rows,
};

const Machine = struct {
    sim: Sim,
    database: Database,
    is_running: bool = false,
    diag: Diagnostics,
    interrupt: Interrupt,
    /// Freed after every statement.
    arena: ArenaAllocator,
    tables: [table_count]?Rows = @splat(null),
    next_id: u32 = 0,
    next_version: u32 = 0,
    /// One of this many statements drops a table.
    drop_interval: u8 = 40,
    /// There is a checkpoint after about this many statements, even if none is due.
    checkpoint_interval: u8 = 60,

    fn init(m: *Machine, seed: u64) !void {
        m.* = .{
            .sim = .init(gpa, seed),
            .database = undefined,
            .diag = .init(gpa),
            .interrupt = undefined,
            .arena = .init(gpa),
        };
        m.interrupt = .{ .io = m.sim.io() };
        errdefer m.deinit();
        try Database.create(m.sim.io(), gpa, &m.diag, m.sim.files(), options);
    }

    fn deinit(m: *Machine) void {
        if (m.is_running) m.database.close();
        for (&m.tables) |*table| if (table.*) |*rows| rows.deinit(gpa);
        m.arena.deinit();
        m.diag.deinit();
        m.sim.deinit();
    }

    fn start(m: *Machine) !void {
        m.diag.clear();
        try m.database.open(m.sim.io(), gpa, &m.diag, m.sim.files(), options);
        m.is_running = true;
    }

    fn run(m: *Machine, source: []const u8) ![]const [2][]const u8 {
        m.diag.clear();
        const arena = m.arena.allocator();
        var rows: std.ArrayList([2][]const u8) = .empty;
        var c: statement.Context = .{
            .io = m.sim.io(),
            .gpa = gpa,
            .rt = .{ .diag = &m.diag, .arena = arena, .interrupt = &m.interrupt, .catalog = &m.database.catalog, .user = "postgres", .database = "postgres" },
            .catalog = &m.database.catalog,
            .lock = &m.database.lock,
            .search_path = "public",
        };
        const statements = try parser.parse(&m.diag, arena, source);
        _ = try statement.run(&c, Client{ .arena = arena, .rows = &rows }, statements[0].kind, source);
        return rows.items;
    }

    fn version(m: *Machine) Version {
        const random = m.sim.random();
        m.next_version += 1;
        return .{ .number = m.next_version, .len = random.uintLessThan(u16, if (random.uintLessThan(u8, 8) == 0) 3000 else 100) };
    }

    fn text(arena: Allocator, v: Version) ![]const u8 {
        const bytes = try arena.alloc(u8, v.len);
        @memset(bytes, @intCast('a' + v.number % 26));
        return std.fmt.allocPrint(arena, "{d}:{s}", .{ v.number, bytes });
    }

    /// Makes up a statement.
    fn choose(m: *Machine) !Change {
        const random = m.sim.random();
        const arena = m.arena.allocator();
        const index = random.uintLessThan(usize, table_count);
        const old = m.tables[index] orelse
            return .{ .table = index, .source = try std.fmt.allocPrint(arena, "create table t{d} (id int, v text)", .{index}), .after = .empty };
        if (random.uintLessThan(u8, m.drop_interval) == 0)
            return .{ .table = index, .source = try std.fmt.allocPrint(arena, "drop table t{d}", .{index}), .after = null };

        var rows = try old.clone(arena);
        var source: std.Io.Writer.Allocating = .init(arena);
        const out = &source.writer;
        if (rows.count() == 0 or (rows.count() < 80 and random.boolean())) {
            try out.print("insert into t{d} values ", .{index});
            for (0..random.intRangeAtMost(usize, 1, if (random.uintLessThan(u8, 4) == 0) 12 else 1)) |i| {
                const v = m.version();
                try rows.put(arena, m.next_id, v);
                try out.print("{s}({d}, '{s}')", .{ if (i > 0) ", " else "", m.next_id, try text(arena, v) });
                m.next_id += 1;
            }
        } else {
            const first = rows.keys()[random.uintLessThan(usize, rows.count())];
            const last = first + random.uintLessThan(u32, if (random.uintLessThan(u8, 4) == 0) 20 else 1);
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
        return .{ .table = index, .source = source.written(), .after = rows };
    }

    fn keep(m: *Machine, index: usize, rows: ?Rows) !void {
        const copy: ?Rows = if (rows) |r| try r.clone(gpa) else null;
        if (m.tables[index]) |*old| old.deinit(gpa);
        m.tables[index] = copy;
    }

    /// Runs statements until the machine or the database fails, or by chance. Returns the
    /// statement that was not acknowledged.
    fn work(m: *Machine, can_fail: bool) !?Change {
        while (true) {
            _ = m.arena.reset(.{ .retain_with_limit = 1 << 20 });
            const random = m.sim.random();
            switch (random.uintLessThan(u16, 300)) {
                0 => return null,
                1...20 => if (m.database.pool.writeAhead(5)) |_| {} else |err| {
                    if (!can_fail and !m.sim.crashed) return err;
                },
                else => {},
            }
            if (m.database.isCheckpointDue() or random.uintLessThan(u8, m.checkpoint_interval) == 0) {
                m.diag.clear();
                m.database.checkpoint(&m.diag) catch |err| {
                    if (!can_fail and !m.sim.crashed) return err;
                };
            }
            const change = try m.choose();
            if (m.run(change.source)) |_| {
                try m.keep(change.table, change.after);
                continue;
            } else |err| if (!can_fail and !m.sim.crashed) return err;
            if (m.sim.crashed or m.database.hasFailed()) return change;

            // The server goes on after such an error, and has to be right about what it did.
            const faults = m.sim.faults;
            m.sim.faults = .{};
            const crash_after = m.sim.crash_after;
            m.sim.crash_after = null;
            try m.check(change);
            m.sim.faults = faults;
            m.sim.crash_after = crash_after;
        }
    }

    /// Compares all tables with what they should hold. `open` may have been done in part.
    fn check(m: *Machine, open: ?Change) !void {
        for (0..table_count) |index| {
            const arena = m.arena.allocator();
            const before = m.tables[index];
            const after = if (open != null and open.?.table == index) open.?.after else before;
            const found = m.run(try std.fmt.allocPrint(arena, "select id, v from t{d}", .{index})) catch |err| {
                if (err != error.SqlError or m.diag.report.?.state != .undefined_table) return err;
                if (before != null and after != null) return error.TableLost;
                try m.keep(index, null);
                continue;
            };
            if (before == null and after == null) return error.TableCameBack;

            var rows: Rows = .empty;
            var has_duplicates = false;
            for (found) |row| {
                const id = try std.fmt.parseInt(u32, row[0], 10);
                const v = for ([_]?Rows{ before, after }) |side| {
                    const v = (side orelse continue).get(id) orelse continue;
                    if (std.mem.eql(u8, row[1], try text(arena, v))) break v;
                } else return error.UnknownRow;
                const entry = try rows.getOrPut(arena, id);
                if (entry.found_existing) {
                    // An update writes the new row before it removes the old one.
                    if (entry.value_ptr.number == v.number) return error.RowTwice;
                    has_duplicates = true;
                }
                entry.value_ptr.* = v;
            }
            if (before != null and after != null) for (before.?.keys()) |id| {
                if (after.?.contains(id) and !rows.contains(id)) return error.RowLost;
            };
            // Half a dropped table is not a dropped table.
            if (after == null and rows.count() != before.?.count()) return error.RowLost;
            if (has_duplicates) {
                _ = try m.run(try std.fmt.allocPrint(arena, "delete from t{d}", .{index}));
                rows = .empty;
            }
            try m.keep(index, rows);
        }
        try m.checkCatalog();
    }

    /// Loading has checked already that every column has a table.
    fn checkCatalog(m: *Machine) !void {
        var row_types: usize = 0;
        var types = m.database.catalog.types.valueIterator();
        while (types.next()) |t| {
            if (t.*.oid >= @import("catalog_rows.zig").first_user_oid) row_types += 1;
        }
        var expected: usize = 0;
        for (m.tables) |table| {
            if (table != null) expected += 2;
        }
        if (row_types != expected) return error.LeftoverTypes;
    }

    /// Reads every page from the disk.
    fn checkPages(m: *Machine) !void {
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
    }

    /// Ends the server in some way and starts it again, which may take several attempts.
    fn restart(m: *Machine, can_fail: bool) !void {
        const random = m.sim.random();
        if (!m.sim.crashed and !m.database.hasFailed() and random.uintLessThan(u8, 4) == 0) {
            m.database.checkpoint(&m.diag) catch |err| if (!can_fail and !m.sim.crashed) return err;
        }
        m.database.close();
        m.is_running = false;
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            if (random.uintLessThan(u8, 3) == 0) m.sim.kill() else try m.sim.crash();
            m.sim.faults = .{};
            if (attempts < 4 and random.boolean()) {
                m.sim.crash_after = random.uintLessThan(u64, 60);
                if (can_fail) m.sim.faults = .{ .sync = 20, .write = 10, .read = 2 };
            }
            const has_faults = m.sim.faults.sync > 0;
            m.start() catch |err| {
                if (!has_faults and !m.sim.crashed) return err;
                continue;
            };
            break;
        }
        m.sim.faults = .{};
        m.sim.crash_after = null;
        // The machine may have stopped just after the start.
        if (m.sim.crashed) return m.restart(can_fail);
    }
};

fn soak(m: *Machine, rounds: usize) !void {
    try m.start();
    for (0..rounds) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const random = m.sim.random();
        const can_fail = random.uintLessThan(u8, 3) == 0;
        if (can_fail) m.sim.faults = switch (random.uintLessThan(u8, 5)) {
            0 => .{ .sync = random.intRangeAtMost(u16, 1, 10), .write = random.uintAtMost(u16, 5), .read = 2 },
            1 => .{ .capacity = m.sim.used + random.uintLessThan(u64, 300_000) },
            2 => .{ .write = 10 },
            3 => .{ .read = 5 },
            else => .{ .sync = 50, .write = 2, .below = "base" },
        };
        m.drop_interval = random.intRangeAtMost(u8, 3, 60);
        m.checkpoint_interval = random.intRangeAtMost(u8, 3, 100);
        m.sim.crash_after = random.uintLessThan(u64, 1 + random.uintLessThan(u64, if (random.boolean()) 1500 else 200));
        const open = try m.work(can_fail);
        try m.restart(can_fail);
        try m.check(open);
        if (random.uintLessThan(u8, 10) == 0) try m.checkPages();
    }
}

test "crashes and faults lose nothing that was acknowledged" {
    const count = std.math.divCeil(usize, crash_count, crashes_per_database) catch unreachable;
    for (first_seed..first_seed + count) |seed| {
        var m: Machine = undefined;
        try m.init(seed);
        defer m.deinit();
        errdefer |err| {
            std.debug.print("seed {d}: {t}", .{ seed, err });
            if (m.diag.report) |r| std.debug.print(": {s}", .{r.message});
            std.debug.print("\n", .{});
        }
        try soak(&m, @min(crash_count, crashes_per_database));
    }
}

test "the log stays small" {
    var m: Machine = undefined;
    try m.init(1);
    defer m.deinit();
    try m.start();
    const files = m.sim.files();
    var checkpoints: usize = 0;
    for (0..3000) |_| {
        _ = m.arena.reset(.retain_capacity);
        if (m.database.isCheckpointDue()) {
            try m.database.checkpoint(&m.diag);
            checkpoints += 1;
        }
        const change = try m.choose();
        _ = try m.run(change.source);
        try m.keep(change.table, change.after);

        const names = try files.list(gpa, "wal");
        defer @import("files.zig").Files.freeList(gpa, names);
        try testing.expect(names.len * options.wal.segment_size <= options.max_wal_size + options.wal.segment_size);
        // This is what a restart has to read.
        try testing.expect(m.database.wal.sizeSinceCheckpoint() < options.max_wal_size);
    }
    try testing.expect(checkpoints > 5);
}
