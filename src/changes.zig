//! Runs INSERT, UPDATE and DELETE.
//!
//! All new rows are computed and checked before the first one is written. Rows that another
//! transaction changed meanwhile are computed again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const bound = @import("bound.zig");
const catalog = @import("catalog.zig");
const conflicts = @import("row_conflicts.zig");
const Executor = @import("executor.zig").Executor;
const Layout = @import("executor.zig").Layout;
const max_item_len = @import("page.zig").max_item_len;
const registry = @import("type_registry.zig");
const Replacement = @import("executor.zig").Replacement;
const SqlError = @import("diag.zig").Error;
const tuple = @import("tuple.zig");
const TupleId = tuple.TupleId;
const value = @import("value.zig");
const Value = value.Value;

/// Returns the number of new rows.
pub fn insert(gpa: Allocator, rt: *value.Runtime, statement: *const bound.Insert) SqlError!u64 {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const encoder: Encoder = try .init(&arena, rt, statement.relation);
    const all = try newRows(&encoder, statement.plan);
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
    const encoder: Encoder = try .init(&arena, rt, statement.relation);
    const all = try newRows(&encoder, statement.plan);
    var count: u64 = 0;
    for (all) |row| count += @intFromBool(try updateRow(&encoder, statement, row.id.?, row.bytes));
    return count;
}

/// Returns false if the row is gone, or does not fit the condition any more.
fn updateRow(encoder: *const Encoder, statement: *const bound.Update, first: TupleId, first_bytes: []const u8) SqlError!bool {
    const rt = encoder.rt;
    const tx = rt.catalog.tx;
    const relation = statement.relation;
    const xid = try tx.xid(rt.diag);
    var id = first;
    var bytes = first_bytes;
    while (true) {
        const newest = try conflicts.settle(rt, relation, id) orelse return false;
        if (!std.meta.eql(newest, id)) {
            var again: Again = undefined;
            const row = try again.run(encoder.arena.child_allocator, rt, relation, statement.plan, newest) orelse return false;
            defer again.deinit();
            bytes = try encoder.encode(row[0..relation.columns.len]);
            id = newest;
        }
        // Nobody sees the new version before the old one is marked.
        const new = relation.heap.insert(bytes) catch |err| return catalog.storageFailure(rt.diag, err);
        const obstacle = relation.heap.mark(tx, xid, id, new, .for_no_key_update) catch |err| return catalog.storageFailure(rt.diag, err);
        if (obstacle == null) {
            tx.locks.copyRowLocks(relation.heap.relation.id, id, new) catch return rt.diag.outOfMemory();
            return true;
        }
        _ = relation.heap.delete(new) catch |err| return catalog.storageFailure(rt.diag, err);
        if (obstacle.? == .locked) _ = try conflicts.lockRow(rt, relation, id, .for_no_key_update, .block);
    }
}

/// Returns the number of deleted rows.
pub fn delete(gpa: Allocator, rt: *value.Runtime, statement: *const bound.Delete) SqlError!u64 {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ids: std.ArrayList(TupleId) = .empty;
    {
        var executor: Executor = undefined;
        try executor.init(gpa, rt, statement.plan);
        defer executor.deinit();
        while (try executor.next()) |row| {
            ids.append(arena.allocator(), .fromInt(row[0].int)) catch return rt.diag.outOfMemory();
        }
    }
    var count: u64 = 0;
    for (ids.items) |id| count += @intFromBool(try deleteRow(gpa, rt, statement, id));
    return count;
}

/// Returns false if the row is gone, or does not fit the condition any more.
fn deleteRow(gpa: Allocator, rt: *value.Runtime, statement: *const bound.Delete, first: TupleId) SqlError!bool {
    const tx = rt.catalog.tx;
    const relation = statement.relation;
    const xid = try tx.xid(rt.diag);
    var id = first;
    while (true) {
        const newest = try conflicts.settle(rt, relation, id) orelse return false;
        if (!std.meta.eql(newest, id)) {
            var again: Again = undefined;
            _ = try again.run(gpa, rt, relation, statement.plan, newest) orelse return false;
            again.deinit();
            id = newest;
        }
        const obstacle = relation.heap.mark(tx, xid, id, null, .for_update) catch |err| return catalog.storageFailure(rt.diag, err);
        if (obstacle == null) return true;
        if (obstacle.? == .locked) _ = try conflicts.lockRow(rt, relation, id, .for_update, .block);
    }
}

/// Runs a plan for the newest version of a row only.
const Again = struct {
    copy: [max_item_len]u8,
    replacement: [1]Replacement,
    executor: Executor,

    /// The row is valid until `deinit`, which is only needed if there is one.
    fn run(again: *Again, gpa: Allocator, rt: *value.Runtime, relation: *const catalog.Relation, plan: *const bound.Plan, id: TupleId) SqlError!?[]const Value {
        again.replacement = .{.{ .table = 0, .id = id, .bytes = try conflicts.fetch(rt, relation, id, &again.copy) }};
        try again.executor.init(gpa, rt, plan);
        errdefer again.executor.deinit();
        again.executor.replacements = &again.replacement;
        if (try again.executor.next()) |row| return row;
        again.executor.deinit();
        return null;
    }

    fn deinit(again: *Again) void {
        again.executor.deinit();
    }
};

const NewRow = struct {
    /// Of the row that it replaces.
    id: ?TupleId,
    bytes: []const u8,
};

/// Checks rows and puts them into the form in which they are stored.
const Encoder = struct {
    arena: *ArenaAllocator,
    rt: *value.Runtime,
    relation: *const catalog.Relation,
    layout: Layout,
    buffers: [][8]u8,
    stored: []?[]const u8,

    fn init(arena: *ArenaAllocator, rt: *value.Runtime, relation: *const catalog.Relation) SqlError!Encoder {
        const a = arena.allocator();
        const count = relation.columns.len;
        return .{
            .arena = arena,
            .rt = rt,
            .relation = relation,
            .layout = Layout.of(a, rt.catalog, relation) catch return rt.diag.outOfMemory(),
            .buffers = a.alloc([8]u8, count) catch return rt.diag.outOfMemory(),
            .stored = a.alloc(?[]const u8, count) catch return rt.diag.outOfMemory(),
        };
    }

    /// The result is in the arena.
    fn encode(e: *const Encoder, row: []const Value) SqlError![]const u8 {
        const tx = e.rt.catalog.tx;
        try checkNulls(e.arena.child_allocator, e.rt, e.relation, row);
        for (e.layout.storages, row, e.buffers, e.stored) |storage, v, *buffer, *bytes| bytes.* = storage.encode(v, buffer);
        const len = tuple.encodedLen(e.layout.attributes, e.stored);
        if (len > max_item_len) return catalog.storageFailure(e.rt.diag, error.TupleTooLong);
        const buffer = e.arena.allocator().alloc(u8, len) catch return e.rt.diag.outOfMemory();
        const header: tuple.Header = .{ .xmin = try tx.xid(e.rt.diag), .cmin = tx.command, .attribute_count = 0 };
        return tuple.encode(buffer, header, e.layout.attributes, e.stored);
    }
};

/// The rows of `plan` as they are stored. An id may follow the columns.
fn newRows(encoder: *const Encoder, plan: *const bound.Plan) SqlError![]const NewRow {
    const rt = encoder.rt;
    const count = encoder.relation.columns.len;
    var all: std.ArrayList(NewRow) = .empty;
    var executor: Executor = undefined;
    try executor.init(encoder.arena.child_allocator, rt, plan);
    defer executor.deinit();
    while (try executor.next()) |row| {
        all.append(encoder.arena.allocator(), .{
            .id = if (row.len > count) .fromInt(row[count].int) else null,
            .bytes = try encoder.encode(row[0..count]),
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
