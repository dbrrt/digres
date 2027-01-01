//! Runs INSERT, UPDATE and DELETE.
//!
//! All new rows are computed and checked before the first one is written. So a statement does not
//! see its own changes, and one that fails in an expression or a check changes nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const bound = @import("bound.zig");
const catalog = @import("catalog.zig");
const Executor = @import("executor.zig").Executor;
const Layout = @import("executor.zig").Layout;
const max_item_len = @import("page.zig").max_item_len;
const registry = @import("type_registry.zig");
const SqlError = @import("diag.zig").Error;
const tuple = @import("tuple.zig");
const TupleId = tuple.TupleId;
const value = @import("value.zig");
const Value = value.Value;

/// Returns the number of new rows.
pub fn insert(gpa: Allocator, rt: *value.Runtime, statement: *const bound.Insert) SqlError!u64 {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = try newRows(&arena, rt, statement.relation, statement.plan);
    for (all) |row| {
        try rt.interrupt.check(rt.diag);
        _ = statement.relation.heap.insert(row.bytes) catch |err| return catalog.storageFailure(rt.diag, err);
    }
    return all.len;
}

/// Returns the number of changed rows.
pub fn update(gpa: Allocator, rt: *value.Runtime, statement: *const bound.Update) SqlError!u64 {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = try newRows(&arena, rt, statement.relation, statement.plan);
    for (all) |row| {
        try rt.interrupt.check(rt.diag);
        _ = statement.relation.heap.update(row.id.?, row.bytes) catch |err| return catalog.storageFailure(rt.diag, err);
    }
    return all.len;
}

/// Returns the number of deleted rows.
pub fn delete(gpa: Allocator, rt: *value.Runtime, statement: *const bound.Delete) SqlError!u64 {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ids: std.ArrayList(TupleId) = .empty;
    var executor: Executor = undefined;
    try executor.init(arena.child_allocator, rt, statement.plan);
    defer executor.deinit();
    while (try executor.next()) |row| {
        ids.append(arena.allocator(), .fromInt(row[0].int)) catch return rt.diag.outOfMemory();
    }
    for (ids.items) |id| {
        try rt.interrupt.check(rt.diag);
        _ = statement.relation.heap.delete(id) catch |err| return catalog.storageFailure(rt.diag, err);
    }
    return ids.items.len;
}

const NewRow = struct {
    /// Of the row that it replaces.
    id: ?TupleId,
    bytes: []const u8,
};

/// The rows of `plan` as they are stored. An id may follow the columns.
fn newRows(arena: *ArenaAllocator, rt: *value.Runtime, relation: *const catalog.Relation, plan: *const bound.Plan) SqlError![]const NewRow {
    const a = arena.allocator();
    const count = relation.columns.len;
    const layout = Layout.of(a, rt.catalog, relation) catch return rt.diag.outOfMemory();
    const buffers = a.alloc([8]u8, count) catch return rt.diag.outOfMemory();
    const stored = a.alloc(?[]const u8, count) catch return rt.diag.outOfMemory();

    var all: std.ArrayList(NewRow) = .empty;
    var executor: Executor = undefined;
    try executor.init(arena.child_allocator, rt, plan);
    defer executor.deinit();
    while (try executor.next()) |row| {
        try checkNulls(arena.child_allocator, rt, relation, row[0..count]);
        for (layout.storages, row[0..count], buffers, stored) |storage, v, *buffer, *bytes| bytes.* = storage.encode(v, buffer);
        const len = tuple.encodedLen(layout.attributes, stored);
        if (len > max_item_len) return catalog.storageFailure(rt.diag, error.TupleTooLong);
        const buffer = a.alloc(u8, len) catch return rt.diag.outOfMemory();
        all.append(a, .{
            .id = if (row.len > count) .fromInt(row[count].int) else null,
            .bytes = tuple.encode(buffer, .{ .xmin = catalog.bootstrap_xid, .attribute_count = 0 }, layout.attributes, stored),
        }) catch return rt.diag.outOfMemory();
    }
    return all.items;
}

fn checkNulls(gpa: Allocator, rt: *value.Runtime, relation: *const catalog.Relation, row: []const Value) SqlError!void {
    for (relation.columns, row) |column, v| {
        if (v != .null or !column.attnotnull or column.attisdropped) continue;
        const err = rt.diag.fail(.not_null_violation, "null value in column \"{s}\" of relation \"{s}\" violates not-null constraint", .{ column.attname, relation.class.relname });
        var arena: ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (describe(&arena, rt, relation, row)) |text| {
            rt.diag.setDetail("Failing row contains ({s}).", .{text});
        } else |_| {}
        return err;
    }
}

/// The values of a row for an error, each cut to 64 bytes.
fn describe(arena: *ArenaAllocator, rt: *value.Runtime, relation: *const catalog.Relation, row: []const Value) std.Io.Writer.Error![]const u8 {
    const outer = rt.arena;
    rt.arena = arena.allocator();
    defer rt.arena = outer;
    var all: std.Io.Writer.Allocating = .init(arena.allocator());
    var one: std.Io.Writer.Allocating = .init(arena.allocator());
    var separator: []const u8 = "";
    for (relation.columns, row) |column, v| {
        if (column.attisdropped) continue;
        try all.writer.writeAll(separator);
        separator = ", ";
        if (v == .null) {
            try all.writer.writeAll("null");
            continue;
        }
        one.clearRetainingCapacity();
        try registry.typeByOid(column.atttypid).?.output(rt, &one.writer, v);
        const text = one.written();
        if (text.len <= 64) {
            try all.writer.writeAll(text);
            continue;
        }
        var end: usize = 64;
        // Not within a character.
        while (text[end] & 0xC0 == 0x80) end -= 1;
        try all.writer.print("{s}...", .{text[0..end]});
    }
    return all.written();
}
