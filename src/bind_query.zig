//! Resolves SELECT and VALUES. The parts are looked at in the order of PostgreSQL, so that of
//! several errors the same one is reported.

const std = @import("std");
const ast = @import("ast.zig");
const Binder = @import("binder.zig").Binder;
const characterPosition = @import("lexer.zig").characterPosition;
const Table = @import("binder.zig").Table;
const bound = @import("bound.zig");
const Expr = bound.Expr;
const Plan = bound.Plan;
const LockMode = @import("locks.zig").Mode;
const rows = @import("catalog_rows.zig");
const Relation = @import("catalog.zig").Relation;
const SqlError = @import("diag.zig").Error;
const types = @import("resolve.zig").types;
const value = @import("value.zig");

const Target = struct { expr: Expr, name: []const u8 };

/// Constants without a type become text, unless `keeps_unknown`.
pub fn select(b: *Binder, s: *const ast.Select, keeps_unknown: bool) SqlError!bound.Query {
    if (s.with != null) return b.unsupported(s.pos, "WITH");
    if (s.with_ties) return b.unsupported(s.pos, "WITH TIES");

    var targets: std.ArrayList(Target) = .empty;
    var source: Plan = undefined;
    b.locking = s.locking;
    var core: ast.SelectCore = .{};
    switch (s.body) {
        .select => |c| {
            core = c;
            if (c.into != null) return b.unsupported(s.pos, "SELECT INTO");
            if (c.windows.len > 0) return b.unsupported(c.windows[0].pos, "WINDOW");
            if (c.distinct == .on) return b.unsupported(s.pos, "DISTINCT ON");
            if (c.group_distinct) return b.unsupported(s.pos, "GROUP BY DISTINCT");
            source = try fromList(b, c.from);
            b.place = .targets;
            for (c.targets) |*target| try bindTarget(b, &targets, target);
        },
        .values => |lists| {
            if (s.locking.len > 0) {
                return b.rt.diag.fail(.feature_not_supported, "{s} cannot be applied to VALUES", .{lockingName(&s.locking[0])});
            }
            source = try values(b, lists);
            try expand(b, &targets, &b.tables.items[b.first_table], s.pos);
        },
        .set_operation => return b.unsupported(s.pos, "UNION, INTERSECT or EXCEPT"),
    }
    const is_distinct = core.distinct == .all;
    if (!keeps_unknown or is_distinct or s.order_by.len > 0) {
        for (targets.items) |*target| target.expr = try b.withoutUnknown(target.expr);
    }
    const count = targets.items.len;
    const outputs = try b.rt.alloc(bound.Output, count);
    for (targets.items, outputs) |target, *output| {
        const origin: Expr.Column = if (target.expr.node == .column) target.expr.node.column else .{ .index = 0, .name = "" };
        output.* = .{
            .name = target.name,
            .type_id = target.expr.type_id,
            .modifier = target.expr.modifier,
            .table_id = origin.table_id,
            .attribute = origin.attribute,
            .pos = target.expr.pos,
            .constant = if (target.expr.node == .constant) target.expr.node.constant else null,
        };
    }

    if (core.where) |where| source = try filter(b, source, where);
    var plan = try b.create(source);

    b.place = .having;
    var having: ?Expr = if (core.having) |having| try b.condition(having, "HAVING") else null;

    const sort_keys = try b.rt.alloc(bound.SortKey, s.order_by.len);
    b.place = .order_by;
    for (s.order_by, sort_keys) |*item, *key| {
        const index = try listed(b, targets.items[0..count], &item.expr, "ORDER BY") orelse at: {
            const expr = try b.withoutUnknown(try b.expr(&item.expr));
            for (targets.items, 0..) |*target, i| if (target.expr.eql(&expr)) break :at i;
            if (is_distinct) return b.failAt(.invalid_column_reference, expr.pos, "for SELECT DISTINCT, ORDER BY expressions must appear in select list", .{});
            targets.append(b.arena(), .{ .expr = expr, .name = "" }) catch return b.rt.diag.outOfMemory();
            break :at targets.items.len - 1;
        };
        const is_descending = switch (item.direction) {
            .ascending => false,
            .descending => true,
            .using => |operator| return b.unsupported(operator.pos, "ORDER BY with USING"),
        };
        key.* = .{
            .index = @intCast(index),
            .compare = (try b.comparison(targets.items[index].expr.type_id, item.expr.pos, .ordering)).compare.?,
            .is_descending = is_descending,
            .nulls_first = switch (item.nulls) {
                .default => is_descending,
                .first => true,
                .last => false,
            },
        };
    }

    var keys: std.ArrayList(Expr) = .empty;
    for (core.group_by) |*item| switch (item.*) {
        .expr => |*e| try groupKey(b, &keys, targets.items[0..count], e),
        .list => |list| for (list) |*e| try groupKey(b, &keys, targets.items[0..count], e),
        .empty, .rollup, .cube, .sets => return b.unsupported(s.pos, "grouping sets"),
    };
    for (s.locking) |*clause| {
        const reason: ?[]const u8 = if (is_distinct)
            "DISTINCT clause"
        else if (core.group_by.len > 0)
            "GROUP BY clause"
        else if (having != null)
            "HAVING clause"
        else if (b.aggregates.items.len > 0)
            "aggregate functions"
        else
            null;
        if (reason) |what| return b.rt.diag.fail(.feature_not_supported, "{s} is not allowed with {s}", .{ lockingName(clause), what });
        try checkLocked(b, clause);
    }
    // The ids of locked rows come after what the client gets.
    for (b.locked.items) |*table| {
        targets.append(b.arena(), .{ .name = "", .expr = .{
            .type_id = types.int8,
            .pos = 0,
            .node = .{ .column = .{ .index = table.index, .name = "" } },
        } }) catch return b.rt.diag.outOfMemory();
        table.index = @intCast(targets.items.len - 1);
    }
    if (keys.items.len > 0 or b.aggregates.items.len > 0 or having != null) {
        const key_types = try b.rt.alloc(*const value.Type, keys.items.len);
        for (keys.items, key_types) |key, *t| t.* = try b.comparison(key.type_id, key.pos, .equality);
        plan = try over(b, keys.items.len + b.aggregates.items.len, .{ .aggregate = .{
            .input = plan,
            .keys = keys.items,
            .key_types = key_types,
            .aggregates = b.aggregates.items,
            .is_single = keys.items.len == 0,
        } });
        const grouped: Grouped = .{ .b = b, .keys = keys.items };
        for (targets.items) |*target| target.expr = try grouped.expr(target.expr);
        if (having) |*condition| {
            condition.* = try grouped.expr(condition.*);
            plan = try over(b, plan.width, .{ .filter = .{ .input = plan, .condition = try b.create(condition.*) } });
        }
    }

    const exprs = try b.rt.alloc(Expr, targets.items.len);
    for (targets.items, exprs) |target, *expr| expr.* = target.expr;
    plan = try over(b, exprs.len, .{ .project = .{ .input = plan, .exprs = exprs } });
    if (is_distinct) {
        const column_types = try b.rt.alloc(*const value.Type, count);
        for (exprs, column_types) |expr, *t| t.* = try b.comparison(expr.type_id, expr.pos, .equality);
        plan = try over(b, plan.width, .{ .distinct = .{ .input = plan, .types = column_types } });
    }
    if (sort_keys.len > 0) {
        plan = try over(b, plan.width, .{ .sort = .{ .input = plan, .keys = sort_keys } });
    }
    if (b.locked.items.len > 0) {
        plan = try over(b, plan.width, .{ .lock = .{ .input = plan, .tables = b.locked.items } });
    }
    const offset = if (s.offset) |e| try rowCount(b, e, .offset) else null;
    const limit = if (s.limit) |e| try rowCount(b, e, .limit) else null;
    if (offset != null or limit != null) {
        plan = try over(b, plan.width, .{ .limit = .{ .input = plan, .limit = limit, .offset = offset } });
    }
    return .{ .plan = plan, .outputs = outputs, .locks_rows = b.locked.items.len > 0 };
}

fn over(b: *Binder, width: usize, node: Plan.Node) SqlError!*const Plan {
    return b.create(Plan{ .width = @intCast(width), .node = node });
}

pub fn filter(b: *Binder, input: Plan, where: *const ast.Expr) SqlError!Plan {
    b.place = .where;
    const condition = try b.condition(where, "WHERE");
    return .{ .width = input.width, .node = .{ .filter = .{ .input = try b.create(input), .condition = try b.create(condition) } } };
}

fn rowCount(b: *Binder, e: *const ast.Expr, place: @FieldType(Binder, "place")) SqlError!*const Expr {
    b.place = place;
    const expr = try b.expr(e);
    const count = try b.coerce(expr, types.int8, -1, .assignment) orelse
        return b.failAt(.datatype_mismatch, expr.pos, "argument of {s} must be type bigint, not type {s}", .{ place.name(), try b.typeName(expr.type_id) });
    _ = try (Constant{ .b = b, .name = place.name() }).expr(count);
    return b.create(count);
}

// FROM

fn fromList(b: *Binder, items: []const ast.FromItem) SqlError!Plan {
    if (items.len == 0) return .{ .width = 0, .node = .{ .values = &.{&.{}} } };
    var plan = try fromItem(b, &items[0]);
    for (items[1..]) |*item| plan = try join(b, plan, try fromItem(b, item), null);
    return plan;
}

fn fromItem(b: *Binder, item: *const ast.FromItem) SqlError!Plan {
    switch (item.*) {
        .table => |*table| {
            if (table.sample != null) return b.unsupported(table.name.pos, "TABLESAMPLE");
            const clause = lockingOf(b, table) orelse
                return scan(b, table, try findRelation(b, table.name, .access_share, true), false);
            const relation = try findRelation(b, table.name, .row_share, true);
            const plan = try scan(b, table, relation, true);
            b.locked.append(b.arena(), .{
                .relation = relation,
                .table = plan.node.scan.table,
                .index = b.row_width - 1,
                .mode = switch (clause.strength) {
                    .update => .for_update,
                    .no_key_update => .for_no_key_update,
                    .share => .for_share,
                    .key_share => .for_key_share,
                },
                .wait = clause.wait,
            }) catch return b.rt.diag.outOfMemory();
            return plan;
        },
        .query => |query| return b.unsupported(query.pos, "a subquery in FROM"),
        .function => |function| return b.unsupported(function.pos, "a function in FROM"),
        .join => |j| {
            const first_table = b.tables.items.len;
            const row_start = b.row_width;
            const left = try fromItem(b, &j.left);
            const right = try fromItem(b, &j.right);
            switch (j.kind) {
                .cross, .inner => {},
                .left, .right, .full => return b.unsupported(j.pos, "an outer join"),
            }
            if (j.alias != null) return b.unsupported(j.pos, "an alias for a join");
            const on = switch (j.condition) {
                .none => return join(b, left, right, null),
                .natural => return b.unsupported(j.pos, "NATURAL JOIN"),
                .using => return b.unsupported(j.pos, "JOIN with USING"),
                .on => |*on| on,
            };
            const outer = .{ b.first_table, b.row_start };
            defer b.first_table, b.row_start = outer;
            b.first_table = first_table;
            b.row_start = row_start;
            b.place = .join;
            return join(b, left, right, try b.create(try b.condition(on, "JOIN/ON")));
        },
    }
}

fn join(b: *Binder, left: Plan, right: Plan, condition: ?*const Expr) SqlError!Plan {
    return .{ .width = left.width + right.width, .node = .{ .join = .{
        .left = try b.create(left),
        .right = try b.create(right),
        .condition = condition,
    } } };
}

// Locking

pub fn lockingName(clause: *const ast.Locking) []const u8 {
    return switch (clause.strength) {
        .update => "FOR UPDATE",
        .no_key_update => "FOR NO KEY UPDATE",
        .share => "FOR SHARE",
        .key_share => "FOR KEY SHARE",
    };
}

/// What all clauses together say about a table.
fn lockingOf(b: *const Binder, table: *const ast.FromItem.Table) ?ast.Locking {
    const name = if (table.alias) |alias| alias.name else table.name.last();
    var result: ?ast.Locking = null;
    for (b.locking) |clause| {
        if (clause.of.len > 0) for (clause.of) |of| {
            if (std.mem.eql(u8, of.last(), name)) break;
        } else continue;
        const so_far = result orelse clause;
        result = clause;
        // The stronger ones come first, and waiting is the weakest policy.
        result.?.strength = @enumFromInt(@min(@intFromEnum(so_far.strength), @intFromEnum(clause.strength)));
        result.?.wait = @enumFromInt(@max(@intFromEnum(so_far.wait), @intFromEnum(clause.wait)));
    }
    return result;
}

fn checkLocked(b: *Binder, clause: *const ast.Locking) SqlError!void {
    for (clause.of) |of| {
        if (of.parts.len > 1) return b.failAt(.syntax_error, of.pos, "{s} must specify unqualified relation names", .{lockingName(clause)});
        for (b.tables.items[b.first_table..]) |table| {
            if (std.mem.eql(u8, table.name, of.last())) break;
        } else return b.failAt(.undefined_table, of.pos, "relation \"{s}\" in {s} clause not found in FROM clause", .{ of.last(), lockingName(clause) });
    }
}

/// Finds a table and locks it.
pub fn findRelation(b: *Binder, name: ast.Name, mode: LockMode, waits: bool) SqlError!*Relation {
    return openRelation(b, name, mode, waits) catch |err| {
        // Errors of the lock also point to the name.
        const report = &b.rt.diag.report.?;
        if (report.position == null and report.state != .query_canceled) report.position = characterPosition(b.source, name.pos);
        return err;
    };
}

fn openRelation(b: *Binder, name: ast.Name, mode: LockMode, waits: bool) SqlError!*Relation {
    const catalog = b.rt.catalog;
    const tx = catalog.tx;
    const diag = b.rt.diag;
    const parts = name.parts;
    if (parts.len == 1) {
        if (try tx.openRelation(diag, rows.catalog_namespace, parts[0], mode, waits)) |relation| return relation;
        for (b.search_path) |namespace| if (try tx.openRelation(diag, namespace, parts[0], mode, waits)) |relation| return relation;
    } else {
        try checkDatabase(b, name);
        if (catalog.findNamespace(parts[parts.len - 2])) |namespace| {
            if (try tx.openRelation(diag, namespace, name.last(), mode, waits)) |relation| return relation;
        }
    }
    const shown = parts[if (parts.len == 3) 1 else 0..];
    return b.failAt(.undefined_table, name.pos, "relation \"{s}\" does not exist", .{try b.joined(shown)});
}

/// `database.schema.table` can only name the current database.
pub fn checkDatabase(b: *Binder, name: ast.Name) SqlError!void {
    if (name.parts.len < 3) return;
    const shown = try b.joined(name.parts);
    if (name.parts.len > 3) return b.failAt(.syntax_error, name.pos, "improper qualified name (too many dotted names): {s}", .{shown});
    if (!std.mem.eql(u8, name.parts[0], b.rt.database)) {
        return b.failAt(.feature_not_supported, name.pos, "cross-database references are not implemented: \"{s}\"", .{shown});
    }
}

/// Makes a table known to the query.
pub fn scan(b: *Binder, table: *const ast.FromItem.Table, relation: *const Relation, has_id: bool) SqlError!Plan {
    const alias: ast.Alias = table.alias orelse .{ .name = relation.class.relname };
    for (b.tables.items[b.first_table..]) |other| {
        if (!std.mem.eql(u8, other.name, alias.name)) continue;
        if (table.alias == null and !other.is_aliased and other.relation != relation) continue;
        return b.rt.diag.fail(.duplicate_alias, "table name \"{s}\" specified more than once", .{alias.name});
    }
    var columns: std.ArrayList(Table.Column) = .empty;
    for (relation.columns, 0..) |column, i| {
        if (column.attisdropped) continue;
        columns.append(b.arena(), .{
            .name = if (columns.items.len < alias.columns.len) alias.columns[columns.items.len] else column.attname,
            .type_id = column.atttypid,
            .modifier = column.atttypmod,
            .index = @intCast(b.row_width + i),
            .attribute = @intCast(column.attnum),
        }) catch return b.rt.diag.outOfMemory();
    }
    if (alias.columns.len > columns.items.len) {
        return b.rt.diag.fail(.invalid_column_reference, "table \"{s}\" has {d} columns available but {d} columns specified", .{ alias.name, columns.items.len, alias.columns.len });
    }
    b.tables.append(b.arena(), .{
        .name = alias.name,
        .is_aliased = table.alias != null,
        .relation = relation,
        .columns = columns.items,
    }) catch return b.rt.diag.outOfMemory();
    const width: u32 = @intCast(relation.columns.len + @intFromBool(has_id));
    b.row_width += width;
    return .{ .width = width, .node = .{ .scan = .{
        .relation = relation,
        .has_id = has_id,
        .table = @intCast(b.tables.items.len - 1),
    } } };
}

/// Makes the lists known as a table with the columns `column1`, `column2`, and so on.
fn values(b: *Binder, lists: []const []const ast.Expr) SqlError!Plan {
    const all = try valueLists(b, lists);
    const width = all[0].len;
    const columns = try b.rt.alloc(Table.Column, width);
    const cells = try b.rt.alloc(Expr, all.len);
    for (columns, 0..) |*column, i| {
        for (all, cells) |list, *cell| cell.* = list[i];
        try b.unify(cells, "VALUES");
        for (all, cells) |list, cell| list[i] = cell;
        column.* = .{
            .name = std.fmt.allocPrint(b.arena(), "column{d}", .{i + 1}) catch return b.rt.diag.outOfMemory(),
            .type_id = cells[0].type_id,
            .modifier = cells[0].modifier,
            .index = @intCast(i),
            .attribute = 0,
        };
    }
    b.tables.append(b.arena(), .{ .name = "*VALUES*", .is_aliased = false, .relation = null, .columns = columns }) catch
        return b.rt.diag.outOfMemory();
    b.row_width += @intCast(width);
    return .{ .width = @intCast(width), .node = .{ .values = @ptrCast(all) } };
}

/// `DEFAULT` is an error here.
fn valueLists(b: *Binder, lists: []const []const ast.Expr) SqlError![]const []Expr {
    try checkLengths(b, lists);
    b.place = .values;
    const all = try b.rt.alloc([]Expr, lists.len);
    for (lists, all) |list, *result| {
        result.* = try b.rt.alloc(Expr, list.len);
        for (list, result.*) |*e, *expr| expr.* = try b.expr(e);
    }
    return all;
}

pub fn checkLengths(b: *Binder, lists: []const []const ast.Expr) SqlError!void {
    for (lists) |list| if (list.len != lists[0].len) {
        return b.failAt(.syntax_error, list[0].pos, "VALUES lists must all be the same length", .{});
    };
}

// Targets

fn bindTarget(b: *Binder, targets: *std.ArrayList(Target), target: *const ast.Target) SqlError!void {
    if (target.expr.node == .star) {
        const name = target.expr.node.star;
        if (name.parts.len > 0) return expand(b, targets, try b.findTable(name), target.expr.pos);
        if (b.tables.items.len == b.first_table) return b.failAt(.syntax_error, target.expr.pos, "SELECT * with no tables specified is not valid", .{});
        for (b.tables.items[b.first_table..]) |*table| try expand(b, targets, table, target.expr.pos);
        return;
    }
    targets.append(b.arena(), .{
        .expr = try b.expr(&target.expr),
        .name = target.alias orelse impliedName(&target.expr).text,
    }) catch return b.rt.diag.outOfMemory();
}

fn expand(b: *Binder, targets: *std.ArrayList(Target), table: *const Table, pos: u32) SqlError!void {
    for (table.columns) |*column| {
        targets.append(b.arena(), .{ .expr = try b.columnExpr(table, column, pos), .name = column.name }) catch
            return b.rt.diag.outOfMemory();
    }
}

/// The name of a target without an alias. A cast gives its type as a name if there is no better one.
fn impliedName(e: *const ast.Expr) struct { text: []const u8, is_weak: bool = false } {
    return switch (e.node) {
        .column => |name| .{ .text = name.last() },
        .call => |call| .{ .text = call.name.last() },
        .special => |special| .{ .text = @tagName(special.function) },
        .collate => |collate| impliedName(collate.operand),
        .cast => |cast| {
            const inner = impliedName(cast.operand);
            return if (inner.is_weak) .{ .text = cast.type.name.last(), .is_weak = true } else inner;
        },
        .case => |case| {
            if (case.otherwise) |otherwise| {
                const inner = impliedName(otherwise);
                if (!inner.is_weak) return inner;
            }
            return .{ .text = "case", .is_weak = true };
        },
        else => .{ .text = "?column?", .is_weak = true },
    };
}

/// The target that an item of ORDER BY or GROUP BY names or numbers, if it does.
fn listed(b: *Binder, targets: []const Target, e: *const ast.Expr, clause: []const u8) SqlError!?usize {
    switch (e.node) {
        .column => |name| {
            if (name.parts.len > 1) return null;
            var found: ?usize = null;
            for (targets, 0..) |*target, i| {
                if (!std.mem.eql(u8, target.name, name.parts[0])) continue;
                if (found) |other| {
                    if (!targets[other].expr.eql(&target.expr)) return b.failAt(.ambiguous_column, e.pos, "{s} \"{s}\" is ambiguous", .{ clause, target.name });
                } else found = i;
            }
            return found;
        },
        .integer => |digits| if (std.fmt.parseInt(i32, digits, 10)) |number| {
            if (number >= 1 and number <= targets.len) return @intCast(number - 1);
            return b.failAt(.invalid_column_reference, e.pos, "{s} position {d} is not in select list", .{ clause, number });
        } else |_| {},
        .null, .boolean, .decimal, .string, .bit_string, .hex_string => {},
        else => return null,
    }
    return b.failAt(.syntax_error, e.pos, "non-integer constant in {s}", .{clause});
}

// Grouping

fn groupKey(b: *Binder, keys: *std.ArrayList(Expr), targets: []const Target, e: *const ast.Expr) SqlError!void {
    b.place = .group_by;
    // Columns of tables come before names of targets, other than in ORDER BY.
    const is_column = e.node == .column and e.node.column.parts.len == 1 and try b.findColumn(e.node.column.parts[0], e.pos) != null;
    const index = if (is_column) null else try listed(b, targets, e, "GROUP BY");
    const key = if (index) |i| targets[i].expr else try b.withoutUnknown(try b.expr(e));
    _ = try (WithoutAggregates{ .b = b }).expr(key);
    for (keys.items) |*other| if (other.eql(&key)) return;
    keys.append(b.arena(), key) catch return b.rt.diag.outOfMemory();
}

const WithoutAggregates = struct {
    b: *Binder,

    pub fn expr(w: WithoutAggregates, e: Expr) SqlError!Expr {
        if (e.node == .aggregate) return w.b.failAt(.grouping_error, e.pos, "aggregate functions are not allowed in GROUP BY", .{});
        return mapChildren(w.b, w, e);
    }
};

/// Makes an expression use the row of keys and aggregates instead of rows of the tables.
const Grouped = struct {
    b: *Binder,
    keys: []const Expr,

    pub fn expr(g: Grouped, e: Expr) SqlError!Expr {
        for (g.keys, 0..) |*key, i| if (key.eql(&e)) return fromRow(e, i);
        return switch (e.node) {
            .aggregate => |index| fromRow(e, g.keys.len + index),
            .column => |column| g.b.failAt(.grouping_error, e.pos, "column \"{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{column.name}),
            else => mapChildren(g.b, g, e),
        };
    }

    fn fromRow(e: Expr, index: usize) Expr {
        return .{ .type_id = e.type_id, .modifier = e.modifier, .pos = e.pos, .node = .{ .column = .{ .index = @intCast(index), .name = "" } } };
    }
};

/// Allows no columns.
const Constant = struct {
    b: *Binder,
    name: []const u8,

    pub fn expr(c: Constant, e: Expr) SqlError!Expr {
        if (e.node == .column) return c.b.failAt(.invalid_column_reference, e.pos, "argument of {s} must not contain variables", .{c.name});
        return mapChildren(c.b, c, e);
    }
};

/// A copy of an expression with `mapper.expr` applied to each operand.
fn mapChildren(b: *Binder, mapper: anytype, e: Expr) SqlError!Expr {
    var result = e;
    result.node = try mapAny(b, mapper, Expr.Node, e.node);
    return result;
}

fn mapAny(b: *Binder, mapper: anytype, comptime T: type, x: T) SqlError!T {
    if (T == Expr) return mapper.expr(x);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var result = x;
            inline for (info.fields) |field| @field(result, field.name) = try mapAny(b, mapper, field.type, @field(x, field.name));
            return result;
        },
        .@"union" => switch (x) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try mapAny(b, mapper, @TypeOf(payload), payload)),
        },
        .pointer => |info| {
            if (info.child != Expr and info.child != Expr.When) return x;
            if (info.size == .one) return b.create(try mapAny(b, mapper, info.child, x.*));
            const copy = try b.rt.alloc(info.child, x.len);
            for (x, copy) |item, *result| result.* = try mapAny(b, mapper, info.child, item);
            return copy;
        },
        else => return x,
    }
}
