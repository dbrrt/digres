//! Compares types and functions with what PostgreSQL gave, see tools/generate_function_matrix.sh.

const std = @import("std");
const testing = std.testing;
const builtins = @import("builtins.zig");
const diag = @import("diag.zig");
const resolve = @import("resolve.zig");
const type_registry = @import("type_registry.zig");
const value = @import("value.zig");
const Value = value.Value;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    diag: diag.Diagnostics,
    rt: value.Runtime,

    fn init(f: *Fixture) void {
        f.arena = .init(testing.allocator);
        f.diag = .init(testing.allocator);
        // Nothing here waits or looks at tables.
        f.rt = .{ .diag = &f.diag, .arena = f.arena.allocator(), .interrupt = undefined, .catalog = undefined };
    }

    fn deinit(f: *Fixture) void {
        f.diag.deinit();
        f.arena.deinit();
    }

    /// The result in the form of the test data.
    fn describe(f: *Fixture, oid: u32, result: diag.Error!Value) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(f.rt.arena);
        const v = result catch {
            const report = f.diag.report.?;
            try out.writer.print("!{s} {s}", .{ report.state.code(), report.message });
            return out.written();
        };
        if (v == .null) return "null";
        try out.writer.writeByte('=');
        try type_registry.typeByOid(oid).?.output(&f.rt, &out.writer, v);
        return out.written();
    }

    fn call(f: *Fixture, function: *const builtins.Function, texts: []const []const u8) !Value {
        var arguments: [4]Value = undefined;
        for (texts, function.arguments, arguments[0..texts.len]) |text, oid, *argument|
            argument.* = try type_registry.typeByOid(oid).?.input(&f.rt, text);
        return type_registry.functionBySource(function.source).?(&f.rt, arguments[0..texts.len]);
    }
};

test "types and functions match PostgreSQL" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var section: u8 = 0;
    var oid: u32 = 0;
    var failures: usize = 0;
    var lines = std.mem.splitScalar(u8, @embedFile("testdata/function_results.txt"), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOfScalar(u8, line, '\t') == null and (line[0] == 'T' or line[0] == 'F')) {
            section = line[0];
            oid = try std.fmt.parseInt(u32, line[2..], 10);
            continue;
        }
        _ = f.arena.reset(.retain_capacity);
        var texts: [5][]const u8 = undefined;
        var count: usize = 0;
        var fields = std.mem.splitScalar(u8, line, '\t');
        while (fields.next()) |field| : (count += 1) texts[count] = field;
        count -= 1;
        const actual = if (section == 'T')
            try f.describe(oid, type_registry.typeByOid(oid).?.input(&f.rt, texts[0]))
        else blk: {
            const function = resolve.functionByOid(oid).?;
            break :blk try f.describe(function.result, f.call(function, texts[0..count]));
        };
        if (std.mem.eql(u8, actual, texts[count])) continue;
        // Only the sign of a comparison matters.
        if (section == 'F' and std.mem.endsWith(u8, resolve.functionByOid(oid).?.source, "cmp") and
            std.mem.startsWith(u8, actual, "=-") == std.mem.startsWith(u8, texts[count], "=-") and
            std.mem.eql(u8, actual, "=0") == std.mem.eql(u8, texts[count], "=0")) continue;
        failures += 1;
        if (failures <= 40) std.debug.print("{c} {d} {s}: got {s}\n", .{ section, oid, line, actual });
    }
    try testing.expectEqual(0, failures);
}

test "every implementation belongs to a built-in function" {
    for (type_registry.functions) |f| {
        for (builtins.functions) |b| {
            if (std.mem.eql(u8, b.source, f[0])) break;
        } else {
            std.debug.print("{s}\n", .{f[0]});
            return error.UnknownSource;
        }
    }
}

test "stored and binary forms" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const cases = [_]struct { u32, []const u8 }{
        .{ 16, "t" },          .{ 21, "-2" },      .{ 23, "-70000" },   .{ 20, "-9223372036854775808" },
        .{ 26, "4294967295" }, .{ 700, "0.1" },    .{ 701, "-1e-300" },
        .{ 25, "é" },
        .{ 18, "\\351" },      .{ 17, "\\x00ff" }, .{ 19, "pg_class" }, .{ 1700, "-12345678.00090" },
        .{ 1700, "Infinity" },
    };
    for (cases) |case| {
        const t = type_registry.typeByOid(case[0]).?;
        const v = try t.input(&f.rt, case[1]);
        var buffer: [8]u8 = undefined;
        const stored = t.storage.encode(v, &buffer).?;
        if (t.storage.len()) |len| try testing.expectEqual(len, stored.len);
        try testing.expectEqual(.eq, t.compare.?(v, t.storage.decode(stored)));
        var out: std.Io.Writer.Allocating = .init(f.rt.arena);
        try t.send(&f.rt, &out.writer, v);
        const received = try t.receive(&f.rt, out.written());
        try testing.expectEqual(.eq, t.compare.?(v, received));
        try testing.expectEqual(t.hash.?(v), t.hash.?(received));
        try testing.expectEqualStrings(case[1], (try f.describe(case[0], received))[1..]);
    }
}
