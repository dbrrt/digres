//! Runs the statements that work with tables, and SELECT without them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const ast = @import("ast.zig");
const bind_query = @import("bind_query.zig");
const bind_statement = @import("bind_statement.zig");
const Binder = @import("binder.zig").Binder;
const bound = @import("bound.zig");
const changes = @import("changes.zig");
const Column = @import("protocol.zig").Column;
const Executor = @import("executor.zig").Executor;
const registry = @import("type_registry.zig");
const SqlError = @import("diag.zig").Error;
const Transaction = @import("transaction.zig").Transaction;
const type_names = @import("type_names.zig");
const vacuum = @import("vacuum.zig");
const value = @import("value.zig");

pub const Error = SqlError || Io.Writer.Error;

/// What a statement needs from its session.
pub const Context = struct {
    /// Where the memory limit of a query applies.
    gpa: Allocator,
    /// `arena` lasts as long as the statement.
    rt: value.Runtime,
    tx: *Transaction,
    /// As in the setting.
    search_path: []const u8,
    is_read_only: bool = false,
};

/// Returns the command tag, allocated in the arena. `client` has the functions `rowDescription`,
/// `dataRow` and `report` of `protocol.Backend`. After an error, the transaction or its last
/// savepoint has to be rolled back.
pub fn run(c: *Context, client: anytype, kind: ast.Statement.Kind, source: []const u8) Error![]const u8 {
    try c.tx.startStatement(c.rt.diag);
    const result = try execute(c, client, kind, source);
    c.tx.endStatement();
    return result;
}

fn requireWritable(c: *const Context, what: []const u8) SqlError!void {
    if (!c.is_read_only) return;
    return c.rt.diag.fail(.read_only_sql_transaction, "cannot execute {s} in a read-only transaction", .{what});
}

fn execute(c: *Context, client: anytype, kind: ast.Statement.Kind, source: []const u8) Error![]const u8 {
    switch (kind) {
        .insert => try requireWritable(c, "INSERT"),
        .update => try requireWritable(c, "UPDATE"),
        .delete => try requireWritable(c, "DELETE"),
        .create_table => try requireWritable(c, "CREATE TABLE"),
        .drop => try requireWritable(c, "DROP TABLE"),
        else => {},
    }
    const arena = c.rt.arena;
    const diag = c.rt.diag;
    const catalog = &c.tx.catalog;
    const search_path = type_names.searchPath(arena, catalog, c.search_path, c.rt.user) catch return diag.outOfMemory();
    c.rt.schema = if (search_path.len > 0) catalog.namespaceName(search_path[0]) else null;
    var b: Binder = .{ .rt = &c.rt, .source = source, .search_path = search_path };
    switch (kind) {
        .select => |select| {
            const query = try bind_query.select(&b, select, false);
            const columns = try describe(c, query.outputs);
            if (query.locks_rows) try requireWritable(c, switch (select.locking[0].strength) {
                .update => "SELECT FOR UPDATE",
                .no_key_update => "SELECT FOR NO KEY UPDATE",
                .share => "SELECT FOR SHARE",
                .key_share => "SELECT FOR KEY SHARE",
            });
            try c.tx.refreshSnapshot(diag);
            try client.rowDescription(columns);
            return tag(c, "SELECT {d}", try sendRows(c, client, &query));
        },
        .insert => |insert| {
            const statement = try bind_statement.insert(&b, insert);
            try c.tx.refreshSnapshot(diag);
            return tag(c, "INSERT 0 {d}", try changes.insert(c.gpa, &c.rt, &statement));
        },
        .update => |update| {
            const statement = try bind_statement.update(&b, update);
            try c.tx.refreshSnapshot(diag);
            return tag(c, "UPDATE {d}", try changes.update(c.gpa, &c.rt, &statement));
        },
        .delete => |delete| {
            const statement = try bind_statement.delete(&b, delete);
            try c.tx.refreshSnapshot(diag);
            return tag(c, "DELETE {d}", try changes.delete(c.gpa, &c.rt, &statement));
        },
        .create_table => |create| {
            switch (try bind_statement.createTable(&b, create)) {
                .new => |new| _ = try catalog.createTable(diag, new),
                .exists => |name| try client.report(.{
                    .severity = .notice,
                    .state = .duplicate_table,
                    .message = std.fmt.allocPrint(arena, "relation \"{s}\" already exists, skipping", .{name}) catch return diag.outOfMemory(),
                }),
            }
            return "CREATE TABLE";
        },
        .drop => |drop| {
            const dropped = try bind_statement.dropTable(&b, drop);
            for (dropped.skipped) |message| try client.report(.{ .severity = .notice, .state = .successful_completion, .message = message });
            for (dropped.relations) |relation| try catalog.dropTable(diag, relation);
            return "DROP TABLE";
        },
        .lock => |lock| {
            try bind_statement.lockTables(&b, &lock);
            return "LOCK TABLE";
        },
        .vacuum => |v| {
            try vacuum.run(&c.rt, try bind_statement.vacuumed(&b, v));
            return "VACUUM";
        },
        else => unreachable,
    }
}

fn tag(c: *Context, comptime format: []const u8, count: u64) SqlError![]const u8 {
    return std.fmt.allocPrint(c.rt.arena, format, .{count}) catch c.rt.diag.outOfMemory();
}

fn describe(c: *Context, outputs: []const bound.Output) SqlError![]const Column {
    const columns = try c.rt.alloc(Column, outputs.len);
    for (outputs, columns) |output, *column| {
        if (registry.typeByOid(output.type_id) == null) {
            const name = type_names.format(c.rt.arena, &c.tx.catalog, output.type_id) catch return c.rt.diag.outOfMemory();
            return c.rt.diag.fail(.feature_not_supported, "output of type {s} is not supported yet", .{name});
        }
        column.* = .{
            .name = output.name,
            .table_id = output.table_id,
            .attribute = output.attribute,
            .type_id = output.type_id,
            .type_len = c.tx.catalog.typeOf(output.type_id).?.typlen,
            .type_modifier = output.modifier,
        };
    }
    return columns;
}

fn sendRows(c: *Context, client: anytype, query: *const bound.Query) Error!u64 {
    const diag = c.rt.diag;
    const types = try c.rt.alloc(*const value.Type, query.outputs.len);
    for (query.outputs, types) |output, *t| t.* = registry.typeByOid(output.type_id).?;
    const texts = try c.rt.alloc(?[]const u8, types.len);
    const ends = try c.rt.alloc(usize, types.len);

    var executor: Executor = undefined;
    try executor.init(c.gpa, &c.rt, query.plan);
    defer executor.deinit();
    var buffer: Io.Writer.Allocating = .init(c.gpa);
    defer buffer.deinit();
    // For what output functions allocate.
    var scratch: ArenaAllocator = .init(c.gpa);
    defer scratch.deinit();

    var count: u64 = 0;
    while (try executor.next()) |row| : (count += 1) {
        buffer.clearRetainingCapacity();
        const outer = c.rt.arena;
        c.rt.arena = scratch.allocator();
        defer {
            c.rt.arena = outer;
            _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        }
        for (types, row[0..types.len], ends) |t, v, *end| {
            if (v != .null) t.output(&c.rt, &buffer.writer, v) catch return diag.outOfMemory();
            end.* = buffer.written().len;
        }
        var start: usize = 0;
        for (row[0..types.len], ends, texts) |v, end, *text| {
            text.* = if (v == .null) null else buffer.written()[start..end];
            start = end;
        }
        try client.dataRow(texts);
    }
    return count;
}
