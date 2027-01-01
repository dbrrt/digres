//! Compares what statements do with what they do in PostgreSQL, from
//! `tools/generate_query_results.sh`.

const std = @import("std");
const testing = std.testing;
const catalog = @import("catalog.zig");
const Column = @import("protocol.zig").Column;
const Interrupt = @import("interrupt.zig").Interrupt;
const parser = @import("parser.zig");
const Report = @import("diag.zig").Report;
const statement = @import("statement.zig");

/// Writes rows as `psql -At` does.
const Client = struct {
    out: *std.Io.Writer,

    pub fn rowDescription(_: Client, _: []const Column) !void {}

    pub fn dataRow(client: Client, values: []const ?[]const u8) !void {
        for (values, 0..) |v, i| {
            if (i > 0) try client.out.writeByte('|');
            try client.out.writeAll(v orelse "null");
        }
        try client.out.writeByte('\n');
    }

    pub fn report(client: Client, r: Report) !void {
        if (r.severity == .err) try client.out.print("! {s} {s}", .{ r.state.code(), r.message }) else try client.out.print("{s}: {s}", .{ r.severity.text(), r.message });
        if (r.detail) |detail| try client.out.print(" | {s}", .{detail});
        try client.out.writeByte('\n');
    }
};

const Fixture = struct {
    database: catalog.Fixture,
    interrupt: Interrupt,
    arena: std.heap.ArenaAllocator,
    gpa: std.mem.Allocator,

    fn init(f: *Fixture) !void {
        try f.database.init();
        f.interrupt = .{ .io = testing.io };
        f.arena = .init(testing.allocator);
        f.gpa = testing.allocator;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.database.deinit();
    }

    /// The result is valid until the next call.
    fn run(f: *Fixture, source: []const u8) ![]const u8 {
        _ = f.arena.reset(.retain_capacity);
        const arena = f.arena.allocator();
        f.database.diag.clear();
        var out: std.Io.Writer.Allocating = .init(arena);
        const client: Client = .{ .out = &out.writer };
        var c: statement.Context = .{
            .gpa = f.gpa,
            .rt = .{ .diag = &f.database.diag, .arena = arena, .interrupt = &f.interrupt, .catalog = &f.database.tx.catalog, .user = "postgres", .database = "postgres" },
            .tx = &f.database.tx,
            .search_path = "\"$user\", public",
        };
        if (f.execute(&c, client, source)) |tag| {
            if (!std.mem.startsWith(u8, tag, "SELECT")) try out.writer.print("{s}\n", .{tag});
        } else |err| {
            f.database.tx.rollback();
            if (err != error.SqlError) return err;
            try client.report(f.database.diag.report.?);
        }
        return out.written();
    }

    fn execute(_: *Fixture, c: *statement.Context, client: Client, source: []const u8) ![]const u8 {
        const statements = try parser.parse(c.rt.diag, c.rt.arena, source);
        const tag = try statement.run(c, client, statements[0].kind, source);
        try c.tx.commit(c.rt.diag);
        return tag;
    }
};

test "statements do what they do in PostgreSQL" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var blocks = std.mem.splitSequence(u8, @embedFile("testdata/queries.txt"), "@ ");
    _ = blocks.next();
    var failures: usize = 0;
    while (blocks.next()) |block| {
        const end = std.mem.indexOfScalar(u8, block, '\n').?;
        const expected = block[end + 1 ..];
        const actual = try f.run(block[0..end]);
        if (std.mem.eql(u8, expected, actual)) continue;
        failures += 1;
        std.debug.print("{s}\n expected:\n{s} found:\n{s}", .{ block[0..end], expected, actual });
    }
    try testing.expectEqual(0, failures);
}

test "all system catalogs can be read" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    inline for (@import("catalog_rows.zig").all) |Row| {
        // Damaged rows would be an error.
        const result = try f.run("select count(*) from pg_catalog." ++ Row.table.name);
        try testing.expect(result[0] != '!');
    }
    try testing.expectEqualStrings("pg_class\n", try f.run("select relname from pg_class where oid = 1259"));
}

test "repeated updates with VACUUM don't make a table grow" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.database.tx.catalog;
    _ = try f.run("create table grows (a int, b text)");
    _ = try f.run("insert into grows values (0, 'some text'), (1, 'some text')");
    for (0..8) |_| _ = try f.run("insert into grows select a + 1, b from grows");
    const store = f.database.memory.store();
    const heap = c.findRelation(2200, "grows").?.heap.relation;
    var largest: u32 = 0;
    for (0..30) |i| {
        try testing.expectEqualStrings("UPDATE 512\n", try f.run("update grows set a = a + 1"));
        try testing.expectEqualStrings("VACUUM\n", try f.run("vacuum grows"));
        const blocks = try store.blockCount(heap);
        if (i < 3) largest = @max(largest, blocks) else try testing.expect(blocks <= largest);
    }
    _ = try f.run("delete from grows where a < 1000000");
    try testing.expect(try store.blockCount(heap) > 0);
    _ = try f.run("vacuum");
    try testing.expectEqual(0, try store.blockCount(heap));
}
