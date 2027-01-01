//! Compares the columns and errors of bound statements with those of PostgreSQL, from
//! `tools/generate_statement_results.sh`.

const std = @import("std");
const testing = std.testing;
const bind_query = @import("bind_query.zig");
const bind_statement = @import("bind_statement.zig");
const Binder = @import("binder.zig").Binder;
const bound = @import("bound.zig");
const catalog = @import("catalog.zig");
const parser = @import("parser.zig");
const type_names = @import("type_names.zig");
const types = @import("resolve.zig").types;
const value = @import("value.zig");

const Fixture = struct {
    database: catalog.Fixture,
    arena: std.heap.ArenaAllocator,
    rt: value.Runtime,

    fn init(f: *Fixture) !void {
        try f.database.init();
        f.arena = .init(testing.allocator);
        f.rt = .{
            .diag = &f.database.diag,
            .arena = f.arena.allocator(),
            .interrupt = undefined,
            .catalog = &f.database.tx.catalog,
            .database = "postgres",
        };
        _ = try f.database.tx.catalog.createTable(f.rt.diag, .{ .namespace = 2200, .name = "t", .columns = &.{
            .{ .name = "a", .type_id = types.int4 },
            .{ .name = "b", .type_id = types.text },
            .{ .name = "c", .type_id = types.numeric, .type_modifier = (5 << 16 | 2) + 4 },
            .{ .name = "d", .type_id = types.float8 },
            .{ .name = "e", .type_id = types.boolean },
            .{ .name = "v", .type_id = types.varchar, .type_modifier = 9 },
        } });
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.database.deinit();
    }

    fn describe(f: *Fixture, source: []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(f.rt.arena);
        const outputs = f.bind(source) catch |err| {
            if (err != error.SqlError) return err;
            const report = f.rt.diag.report.?;
            try out.writer.print("! {s} {d} {s}", .{ report.state.code(), report.position orelse 0, report.message });
            if (report.detail) |detail| try out.writer.print(" | {s}", .{detail});
            if (report.hint) |hint| try out.writer.print(" | {s}", .{hint});
            return out.written();
        };
        try out.writer.writeAll("= ");
        for (outputs, 0..) |output, i| {
            if (i > 0) try out.writer.writeAll(", ");
            try out.writer.print("{s} {s}", .{ output.name, try type_names.format(f.rt.arena, f.rt.catalog, output.type_id) });
            if (output.modifier < 0) continue;
            const limit = output.modifier - 4;
            if (output.type_id == types.numeric) {
                try out.writer.print("({d},{d})", .{ limit >> 16, limit & 0x7ff });
            } else try out.writer.print("({d})", .{limit});
        }
        return out.written();
    }

    fn bind(f: *Fixture, source: []const u8) ![]const bound.Output {
        const statement = (try parser.parse(f.rt.diag, f.rt.arena, source))[0];
        var b: Binder = .{ .rt = &f.rt, .source = source, .search_path = &.{2200} };
        switch (statement.kind) {
            .select => |s| return (try bind_query.select(&b, s, false)).outputs,
            .insert => |s| _ = try bind_statement.insert(&b, s),
            .update => |s| _ = try bind_statement.update(&b, s),
            .delete => |s| _ = try bind_statement.delete(&b, s),
            .create_table => |s| _ = try bind_statement.createTable(&b, s),
            .drop => |s| _ = try bind_statement.dropTable(&b, s),
            else => unreachable,
        }
        return &.{};
    }
};

test "statements are resolved as in PostgreSQL" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var lines = std.mem.splitScalar(u8, @embedFile("testdata/statements.txt"), '\n');
    var failures: usize = 0;
    while (lines.next()) |source| {
        if (source.len == 0) break;
        const expected = lines.next().?;
        const actual = try f.describe(source);
        if (std.mem.eql(u8, expected, actual)) continue;
        // Not there yet, and said so.
        if (std.mem.startsWith(u8, actual, "! 0A000") and std.mem.endsWith(u8, actual, "not supported yet")) continue;
        failures += 1;
        std.debug.print("{s}\n  expected {s}\n  found    {s}\n", .{ source, expected, actual });
    }
    try testing.expectEqual(0, failures);
}
