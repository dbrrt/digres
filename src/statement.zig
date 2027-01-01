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
const Catalog = @import("catalog.zig").Catalog;
const changes = @import("changes.zig");
const Column = @import("protocol.zig").Column;
const Executor = @import("executor.zig").Executor;
const Lsn = @import("page.zig").Lsn;
const registry = @import("type_registry.zig");
const SqlError = @import("diag.zig").Error;
const storageFailure = @import("catalog.zig").storageFailure;
const type_names = @import("type_names.zig");
const value = @import("value.zig");

pub const Error = SqlError || Io.Writer.Error;

/// What a statement needs from its session.
pub const Context = struct {
    io: Io,
    /// Where the memory limit of a query applies.
    gpa: Allocator,
    /// `arena` lasts as long as the statement.
    rt: value.Runtime,
    catalog: *Catalog,
    /// Statements that change tables or the catalog run alone.
    lock: *Io.RwLock,
    /// As in the setting.
    search_path: []const u8,
    is_read_only: bool = false,
};

/// Returns the command tag, allocated in the arena. `client` has the functions `rowDescription`,
/// `dataRow` and `report` of `protocol.Backend`.
pub fn run(c: *Context, client: anytype, kind: ast.Statement.Kind, source: []const u8) Error![]const u8 {
    var end: Lsn = 0;
    const result = try execute(c, client, kind, source, &end);
    // Without the lock, so that others can join this flush. Reads wait too: what they saw may not
    // be durable yet.
    if (c.catalog.pool.wal) |wal| wal.flush(end) catch |err| return storageFailure(c.rt.diag, err);
    return result;
}

/// Sets `end` to the end of the log that the result depends on.
fn execute(c: *Context, client: anytype, kind: ast.Statement.Kind, source: []const u8, end: *Lsn) Error![]const u8 {
    const is_change = kind != .select;
    if (is_change and c.is_read_only) {
        return c.rt.diag.fail(.read_only_sql_transaction, "cannot execute {s} in a read-only transaction", .{switch (kind) {
            .insert => "INSERT",
            .update => "UPDATE",
            .delete => "DELETE",
            .create_table => "CREATE TABLE",
            .drop => "DROP TABLE",
            else => unreachable,
        }});
    }
    while (!if (is_change) c.lock.tryLock(c.io) else c.lock.tryLockShared(c.io)) {
        try c.rt.interrupt.sleep(c.rt.diag, .fromMilliseconds(1));
    }
    var is_locked = true;
    defer if (is_locked) {
        if (c.catalog.pool.wal) |wal| end.* = wal.end();
        if (is_change) c.lock.unlock(c.io) else c.lock.unlockShared(c.io);
    };

    const arena = c.rt.arena;
    const diag = c.rt.diag;
    const search_path = type_names.searchPath(arena, c.catalog, c.search_path, c.rt.user) catch return diag.outOfMemory();
    c.rt.schema = if (search_path.len > 0) c.catalog.namespaceName(search_path[0]) else null;
    var b: Binder = .{ .rt = &c.rt, .source = source, .search_path = search_path };
    switch (kind) {
        .select => |select| {
            const query = try bind_query.select(&b, select, false);
            const columns = try describe(c, query.outputs);
            // Something like `pg_sleep` need not keep others waiting.
            if (!query.has_scans) {
                c.lock.unlockShared(c.io);
                is_locked = false;
            }
            try client.rowDescription(columns);
            return tag(c, "SELECT {d}", try sendRows(c, client, &query));
        },
        .insert => |insert| return tag(c, "INSERT 0 {d}", try changes.insert(c.gpa, &c.rt, &try bind_statement.insert(&b, insert))),
        .update => |update| return tag(c, "UPDATE {d}", try changes.update(c.gpa, &c.rt, &try bind_statement.update(&b, update))),
        .delete => |delete| return tag(c, "DELETE {d}", try changes.delete(c.gpa, &c.rt, &try bind_statement.delete(&b, delete))),
        .create_table => |create| {
            switch (try bind_statement.createTable(&b, create)) {
                .new => |new| _ = try c.catalog.createTable(diag, new),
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
            for (dropped.relations) |relation| try c.catalog.dropTable(diag, relation);
            return "DROP TABLE";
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
            const name = type_names.format(c.rt.arena, c.catalog, output.type_id) catch return c.rt.diag.outOfMemory();
            return c.rt.diag.fail(.feature_not_supported, "output of type {s} is not supported yet", .{name});
        }
        column.* = .{
            .name = output.name,
            .table_id = output.table_id,
            .attribute = output.attribute,
            .type_id = output.type_id,
            .type_len = c.catalog.typeOf(output.type_id).?.typlen,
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
