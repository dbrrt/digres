//! Resolves statements that change something.

const std = @import("std");
const ast = @import("ast.zig");
const bind_query = @import("bind_query.zig");
const Binder = @import("binder.zig").Binder;
const bound = @import("bound.zig");
const Expr = bound.Expr;
const Plan = bound.Plan;
const catalog = @import("catalog.zig");
const Relation = catalog.Relation;
const rows = @import("catalog_rows.zig");
const SqlError = @import("diag.zig").Error;
const LockMode = @import("locks.zig").Mode;
const max_attributes = @import("tuple.zig").max_attributes;
const type_names = @import("type_names.zig");
const types = @import("resolve.zig").types;

/// Names of columns that every table has in PostgreSQL.
const system_columns = [_][]const u8{ "tableoid", "cmax", "xmax", "cmin", "xmin", "ctid" };

// Rows

pub fn insert(b: *Binder, i: *const ast.Insert) SqlError!bound.Insert {
    if (i.with != null) return b.unsupported(i.table.pos, "WITH");
    if (i.on_conflict) |c| return b.unsupported(c.pos, "ON CONFLICT");
    if (i.returning.len > 0) return b.unsupported(i.returning[0].expr.pos, "RETURNING");
    const relation = try changedRelation(b, i.table);
    // Known, for messages, but out of reach.
    _ = try bind_query.scan(b, &.{ .name = i.table, .alias = if (i.alias) |alias| .{ .name = alias } else null }, relation, false);
    b.first_table = 1;
    b.row_width = 0;

    // Places of the columns that get a value.
    var columns: std.ArrayList(usize) = .empty;
    for (i.columns) |target| {
        const index = try findColumn(b, relation, target);
        if (std.mem.indexOfScalar(usize, columns.items, index) != null) {
            return b.failAt(.duplicate_column, target.pos, "column \"{s}\" specified more than once", .{target.name});
        }
        columns.append(b.arena(), index) catch return b.rt.diag.outOfMemory();
    }
    if (i.columns.len == 0) for (relation.columns, 0..) |column, index| {
        if (!column.attisdropped) columns.append(b.arena(), index) catch return b.rt.diag.outOfMemory();
    };

    const source = i.source orelse {
        const row = try b.dupe(Expr, try emptyRow(b, relation));
        return .{ .relation = relation, .plan = try b.create(Plan{
            .width = @intCast(row.len),
            .node = .{ .values = try b.dupe([]const Expr, &.{row}) },
        }) };
    };
    const is_plain = source.body == .values and source.with == null and source.order_by.len == 0 and
        source.limit == null and source.offset == null and source.locking.len == 0;
    if (is_plain) {
        const lists = source.body.values;
        try bind_query.checkLengths(b, lists);
        const all = try b.rt.alloc([]const Expr, lists.len);
        for (lists, all) |list, *result| {
            b.place = .values;
            const exprs = try b.rt.alloc(Expr, list.len);
            for (list, exprs) |*e, *expr| expr.* = if (e.node == .default) nullAt(e.pos) else try b.expr(e);
            result.* = try assigned(b, relation, i, columns.items, exprs);
        }
        return .{ .relation = relation, .plan = try b.create(Plan{
            .width = @intCast(relation.columns.len),
            .node = .{ .values = all },
        }) };
    }

    const query = try bind_query.select(b, source, true);
    const exprs = try b.rt.alloc(Expr, query.outputs.len);
    for (query.outputs, exprs, 0..) |output, *expr, index| expr.* = .{
        .type_id = output.type_id,
        .modifier = output.modifier,
        .pos = output.pos,
        .node = if (output.constant) |constant| .{ .constant = constant } else .{ .column = .{ .index = @intCast(index), .name = output.name } },
    };
    return .{ .relation = relation, .plan = try b.create(Plan{
        .width = @intCast(relation.columns.len),
        .node = .{ .project = .{ .input = query.plan, .exprs = try assigned(b, relation, i, columns.items, exprs) } },
    }) };
}

/// A row for the table from values for some of its columns.
fn assigned(b: *Binder, relation: *const Relation, i: *const ast.Insert, columns: []const usize, exprs: []const Expr) SqlError![]const Expr {
    if (exprs.len > columns.len) {
        return b.failAt(.syntax_error, exprs[columns.len].pos, "INSERT has more expressions than target columns", .{});
    }
    if (i.columns.len > exprs.len) {
        return b.failAt(.syntax_error, i.columns[exprs.len].pos, "INSERT has more target columns than expressions", .{});
    }
    const row = try emptyRow(b, relation);
    for (exprs, columns[0..exprs.len]) |expr, index| row[index] = try assign(b, &relation.columns[index], expr);
    return row;
}

pub fn update(b: *Binder, u: *const ast.Update) SqlError!bound.Update {
    if (u.with != null) return b.unsupported(u.table.name.pos, "WITH");
    if (u.from.len > 0) return b.unsupported(u.table.name.pos, "UPDATE with FROM");
    if (u.returning.len > 0) return b.unsupported(u.returning[0].expr.pos, "RETURNING");
    const relation = try changedRelation(b, u.table.name);
    var plan = try bind_query.scan(b, &u.table, relation, true);

    const width = relation.columns.len;
    const row = try b.rt.alloc(Expr, width + 1);
    const is_set = try b.rt.alloc(bool, width);
    @memset(is_set, false);
    for (row, 0..) |*expr, index| expr.* = .{
        .type_id = if (index < width) relation.columns[index].atttypid else types.int8,
        .pos = 0,
        .node = .{ .column = .{ .index = @intCast(index), .name = "" } },
    };
    var repeated: ?[]const u8 = null;
    b.place = .update;
    for (u.sets) |*set| {
        const sources = if (!set.is_row) (&set.value)[0..1] else if (set.value.node == .row) set.value.node.row else return b.unsupported(set.value.pos, "a subquery in SET");
        if (sources.len != set.targets.len) {
            return b.failAt(.syntax_error, set.value.pos, "number of columns does not match number of values", .{});
        }
        for (set.targets, sources) |target, *source| {
            const expr = if (source.node == .default) nullAt(source.pos) else try b.expr(source);
            const index = try findColumn(b, relation, target);
            row[index] = try assign(b, &relation.columns[index], expr);
            if (is_set[index] and repeated == null) repeated = target.name;
            is_set[index] = true;
        }
    }
    if (u.where) |where| plan = try bind_query.filter(b, plan, where);
    // PostgreSQL finds this after all other errors.
    if (repeated) |name| return b.rt.diag.fail(.syntax_error, "multiple assignments to same column \"{s}\"", .{name});
    return .{ .relation = relation, .plan = try b.create(Plan{
        .width = @intCast(row.len),
        .node = .{ .project = .{ .input = try b.create(plan), .exprs = row } },
    }) };
}

pub fn delete(b: *Binder, d: *const ast.Delete) SqlError!bound.Delete {
    if (d.with != null) return b.unsupported(d.table.name.pos, "WITH");
    if (d.using.len > 0) return b.unsupported(d.table.name.pos, "DELETE with USING");
    if (d.returning.len > 0) return b.unsupported(d.returning[0].expr.pos, "RETURNING");
    const relation = try changedRelation(b, d.table.name);
    var plan = try bind_query.scan(b, &d.table, relation, true);
    if (d.where) |where| plan = try bind_query.filter(b, plan, where);
    return .{ .relation = relation, .plan = try b.create(Plan{
        .width = 1,
        .node = .{ .project = .{ .input = try b.create(plan), .exprs = try b.dupe(Expr, &.{.{
            .type_id = types.int8,
            .pos = 0,
            .node = .{ .column = .{ .index = @intCast(relation.columns.len), .name = "" } },
        }}) } },
    }) };
}

fn changedRelation(b: *Binder, name: ast.Name) SqlError!*Relation {
    const relation = try bind_query.findRelation(b, name, .row_exclusive, true);
    if (relation.isCatalog()) return deniedCatalog(b, relation);
    return relation;
}

fn deniedCatalog(b: *Binder, relation: *const Relation) SqlError {
    return b.rt.diag.fail(.insufficient_privilege, "permission denied: \"{s}\" is a system catalog", .{relation.class.relname});
}

fn findColumn(b: *Binder, relation: *const Relation, target: ast.ColumnTarget) SqlError!usize {
    if (target.path.len > 0) return b.unsupported(target.pos, "an assignment to a part of a column");
    for (relation.columns, 0..) |column, i| {
        if (!column.attisdropped and std.mem.eql(u8, column.attname, target.name)) return i;
    }
    return b.failAt(.undefined_column, target.pos, "column \"{s}\" of relation \"{s}\" does not exist", .{ target.name, relation.class.relname });
}

fn assign(b: *Binder, column: *const rows.Attribute, expr: Expr) SqlError!Expr {
    if (try b.coerce(expr, column.atttypid, column.atttypmod, .assignment)) |converted| return converted;
    const err = b.failAt(.datatype_mismatch, expr.pos, "column \"{s}\" is of type {s} but expression is of type {s}", .{
        column.attname, try b.typeName(column.atttypid), try b.typeName(expr.type_id),
    });
    b.rt.diag.setHint("You will need to rewrite or cast the expression.", .{});
    return err;
}

fn nullAt(pos: u32) Expr {
    return .{ .type_id = types.unknown, .pos = pos, .node = .{ .constant = .null } };
}

fn emptyRow(b: *Binder, relation: *const Relation) SqlError![]Expr {
    const row = try b.rt.alloc(Expr, relation.columns.len);
    for (row, relation.columns) |*expr, column| {
        expr.* = nullAt(0);
        expr.type_id = column.atttypid;
    }
    return row;
}

// Tables

pub fn createTable(b: *Binder, c: *const ast.CreateTable) SqlError!bound.CreateTable {
    const pos = c.name.pos;
    if (c.persistence != .permanent) return b.unsupported(pos, "a temporary or unlogged table");
    if (c.constraints.len > 0) return b.unsupported(c.constraints[0].pos, "a constraint");
    if (c.likes.len > 0) return b.unsupported(c.likes[0].name.pos, "LIKE");
    if (c.inherits.len > 0) return b.unsupported(c.inherits[0].pos, "INHERITS");
    if (c.partition_of != null or c.partition_by != null) return b.unsupported(pos, "a partitioned table");
    if (c.options.len > 0) return b.unsupported(c.options[0].pos, "a storage parameter");

    const name = c.name.last();
    const namespace = try schemaOf(b, c.name) orelse if (b.search_path.len > 0)
        b.search_path[0]
    else
        return b.failAt(.invalid_schema_name, pos, "no schema has been selected to create in", .{});
    if (namespace == rows.catalog_namespace) {
        const err = b.rt.diag.fail(.insufficient_privilege, "permission denied to create \"pg_catalog.{s}\"", .{name});
        b.rt.diag.setDetail("System catalog modifications are currently disallowed.", .{});
        return err;
    }
    // Also keeps a type from getting the name.
    try b.rt.catalog.tx.lockName(b.rt.diag, namespace, name);
    if (b.rt.catalog.findRelation(namespace, name) != null) {
        if (c.if_not_exists) return .{ .exists = name };
        return b.rt.diag.fail(.duplicate_table, "relation \"{s}\" already exists", .{name});
    }
    if (b.rt.catalog.findType(namespace, name) != null) {
        const err = b.rt.diag.fail(.duplicate_object, "type \"{s}\" already exists", .{name});
        b.rt.diag.setHint("A relation has an associated type of the same name, so you must use a name that doesn't conflict with any existing type.", .{});
        return err;
    }
    if (c.columns.len > max_attributes) return b.rt.diag.fail(.too_many_columns, "tables can have at most {d} columns", .{max_attributes});

    const columns = try b.rt.alloc(catalog.NewColumn, c.columns.len);
    for (c.columns, columns, 0..) |*definition, *column, i| {
        var is_not_null: ?bool = null;
        for (definition.constraints) |constraint| {
            const wanted = switch (constraint.kind) {
                .null => false,
                .not_null => true,
                else => return b.unsupported(constraint.pos, "a constraint"),
            };
            if (is_not_null orelse wanted != wanted) {
                return b.failAt(.syntax_error, constraint.pos, "conflicting NULL/NOT NULL declarations for column \"{s}\" of table \"{s}\"", .{ definition.name, name });
            }
            is_not_null = wanted;
        }
        if (definition.collation) |collation| return b.unsupported(collation.pos, "a collation");
        for (c.columns[0..i]) |other| if (std.mem.eql(u8, other.name, definition.name)) {
            return b.rt.diag.fail(.duplicate_column, "column \"{s}\" specified more than once", .{definition.name});
        };
        for (system_columns) |system| if (std.mem.eql(u8, system, definition.name)) {
            return b.rt.diag.fail(.duplicate_column, "column name \"{s}\" conflicts with a system column name", .{system});
        };
        const type_name = &definition.type.?;
        const resolved = try type_names.resolve(b, type_name);
        if (b.rt.catalog.typeOf(resolved.oid).?.typtype == 'p') {
            return b.rt.diag.fail(.invalid_table_definition, "column \"{s}\" has pseudo-type {s}", .{ definition.name, try b.typeName(resolved.oid) });
        }
        _ = try b.typeCode(resolved.oid, type_name.name.pos);
        column.* = .{ .name = definition.name, .type_id = resolved.oid, .type_modifier = resolved.modifier, .is_not_null = is_not_null orelse false };
    }
    return .{ .new = .{ .namespace = namespace, .name = name, .columns = columns } };
}

/// Null if the name has no schema.
fn schemaOf(b: *Binder, name: ast.Name) SqlError!?catalog.Oid {
    if (name.parts.len == 1) return null;
    try bind_query.checkDatabase(b, name);
    const schema = name.parts[name.parts.len - 2];
    return b.rt.catalog.findNamespace(schema) orelse
        b.failAt(.invalid_schema_name, name.pos, "schema \"{s}\" does not exist", .{schema});
}

pub fn dropTable(b: *Binder, d: *const ast.Drop) SqlError!bound.DropTable {
    if (d.kind != .table) return b.unsupported(d.objects[0].name.pos, "this kind of object");
    var relations: std.ArrayList(*Relation) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    for (d.objects) |object| {
        const name = object.name;
        if (openTable(b, name, .access_exclusive, true) catch |err| {
            const report = b.rt.diag.report.?;
            if (!d.if_exists or report.state != .invalid_schema_name) return err;
            const message = std.fmt.allocPrint(b.arena(), "{s}, skipping", .{report.message}) catch return b.rt.diag.outOfMemory();
            skipped.append(b.arena(), message) catch return b.rt.diag.outOfMemory();
            continue;
        }) |relation| {
            if (relation.isCatalog()) return deniedCatalog(b, relation);
            if (std.mem.indexOfScalar(*Relation, relations.items, relation) != null) continue;
            relations.append(b.arena(), relation) catch return b.rt.diag.outOfMemory();
        } else {
            if (!d.if_exists) return b.rt.diag.fail(.undefined_table, "table \"{s}\" does not exist", .{name.last()});
            const message = std.fmt.allocPrint(b.arena(), "table \"{s}\" does not exist, skipping", .{name.last()}) catch return b.rt.diag.outOfMemory();
            skipped.append(b.arena(), message) catch return b.rt.diag.outOfMemory();
        }
    }
    b.rt.diag.clear();
    return .{ .relations = relations.items, .skipped = skipped.items };
}

/// For statements whose errors don't tell where the name is.
fn openTable(b: *Binder, name: ast.Name, mode: LockMode, waits: bool) SqlError!?*Relation {
    const c = b.rt.catalog;
    if (name.parts.len == 1) return bind_query.findRelation(b, name, mode, waits) catch |err| {
        const report = &b.rt.diag.report.?;
        if (report.state == .undefined_table) return null;
        report.position = null;
        return err;
    };
    try bind_query.checkDatabase(b, name);
    const schema = name.parts[name.parts.len - 2];
    const namespace = c.findNamespace(schema) orelse return b.rt.diag.fail(.invalid_schema_name, "schema \"{s}\" does not exist", .{schema});
    return c.tx.openRelation(b.rt.diag, namespace, name.last(), mode, waits);
}

fn requireTable(b: *Binder, name: ast.Name, mode: LockMode, waits: bool) SqlError!*Relation {
    return try openTable(b, name, mode, waits) orelse
        b.rt.diag.fail(.undefined_table, "relation \"{s}\" does not exist", .{try b.joined(name.parts)});
}

/// Locks them right away.
pub fn lockTables(b: *Binder, l: *const ast.LockTable) SqlError!void {
    var buffer: [32]u8 = undefined;
    const mode_name = buffer[0..l.mode.len];
    _ = std.mem.replace(u8, l.mode, " ", "_", mode_name);
    const mode = std.meta.stringToEnum(LockMode, mode_name).?;
    for (l.tables) |table| _ = try requireTable(b, table.name, mode, !l.nowait);
}

/// The tables that VACUUM has to work on.
pub fn vacuumed(b: *Binder, v: *const ast.Vacuum) SqlError![]const catalog.TableName {
    if (v.analyze_only) return b.rt.diag.fail(.feature_not_supported, "ANALYZE is not supported yet", .{});
    for (v.options) |option| {
        const known = [_][]const u8{ "full", "freeze", "verbose", "analyze" };
        for (known) |name| {
            if (std.mem.eql(u8, name, option.name)) break;
        } else return b.failAt(.syntax_error, option.pos, "unrecognized VACUUM option \"{s}\"", .{option.name});
        // Ids of transactions never run out, so there is nothing to freeze.
        if (!std.mem.eql(u8, option.name, "freeze")) return b.unsupported(option.pos, "this option of VACUUM");
    }
    if (v.tables.len == 0) return b.rt.catalog.allTables(b.arena()) catch b.rt.diag.outOfMemory();
    const names = try b.rt.alloc(catalog.TableName, v.tables.len);
    for (v.tables, names) |table, *name| {
        if (table.columns.len > 0) {
            return b.rt.diag.fail(.feature_not_supported, "ANALYZE option must be specified when a column list is provided", .{});
        }
        const class = (try requireTable(b, table.name, .access_share, true)).class;
        name.* = .{ .namespace = class.relnamespace, .name = class.relname };
    }
    return names;
}
