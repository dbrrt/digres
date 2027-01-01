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
    lock: std.Io.RwLock,
    interrupt: Interrupt,
    arena: std.heap.ArenaAllocator,
    gpa: std.mem.Allocator,

    fn init(f: *Fixture) !void {
        try f.database.init();
        f.lock = .init;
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
            .io = testing.io,
            .gpa = f.gpa,
            .rt = .{ .diag = &f.database.diag, .arena = arena, .interrupt = &f.interrupt, .catalog = &f.database.catalog, .user = "postgres", .database = "postgres" },
            .catalog = &f.database.catalog,
            .lock = &f.lock,
            .search_path = "\"$user\", public",
        };
        if (f.execute(&c, client, source)) |tag| {
            if (!std.mem.startsWith(u8, tag, "SELECT")) try out.writer.print("{s}\n", .{tag});
        } else |err| {
            if (err != error.SqlError) return err;
            try client.report(f.database.diag.report.?);
        }
        return out.written();
    }

    fn execute(_: *Fixture, c: *statement.Context, client: Client, source: []const u8) ![]const u8 {
        const statements = try parser.parse(c.rt.diag, c.rt.arena, source);
        return statement.run(c, client, statements[0].kind, source);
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
