//! Writes syntax trees as SQL that parses to the same tree: expressions, types, queries, and
//! the statements that change rows. Nothing needs the text of other statements.

const std = @import("std");
const ast = @import("ast.zig");
const keywords = @import("keywords.zig");
const Writer = std.Io.Writer;
const Error = Writer.Error;
const Expr = ast.Expr;
const writeName = keywords.writeName;

/// Whether `statement` can write it.
pub fn isSupported(kind: ast.Statement.Kind) bool {
    return switch (kind) {
        .select, .insert, .update, .delete, .merge => true,
        else => false,
    };
}

/// The kind must be supported.
pub fn statement(w: *Writer, kind: ast.Statement.Kind) Error!void {
    switch (kind) {
        .select => |s| try query(w, s),
        .insert => |s| try insert(w, s),
        .update => |s| try update(w, s),
        .delete => |s| try delete(w, s),
        .merge => |s| try merge(w, s),
        else => unreachable,
    }
}

// Lists and names

fn list(w: *Writer, items: anytype, comptime writeItem: fn (*Writer, std.meta.Elem(@TypeOf(items))) Error!void) Error!void {
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try writeItem(w, item);
    }
}

fn parenthesized(w: *Writer, items: anytype, comptime writeItem: fn (*Writer, std.meta.Elem(@TypeOf(items))) Error!void) Error!void {
    try w.writeByte('(');
    try list(w, items, writeItem);
    try w.writeByte(')');
}

fn columnNames(w: *Writer, names: []const []const u8) Error!void {
    if (names.len == 0) return;
    try w.writeByte(' ');
    try parenthesized(w, names, writeName);
}

pub fn qualifiedName(w: *Writer, name: ast.Name) Error!void {
    for (name.parts, 0..) |part, i| {
        if (i > 0) try w.writeByte('.');
        try writeName(w, part);
    }
}

pub fn string(w: *Writer, text: []const u8) Error!void {
    try w.writeByte('\'');
    for (text) |c| {
        if (c == '\'') try w.writeByte('\'');
        try w.writeByte(c);
    }
    try w.writeByte('\'');
}

fn operatorName(w: *Writer, operator: ast.Operator) Error!void {
    const schema = operator.schema orelse return w.writeAll(operator.name);
    try w.writeAll("OPERATOR(");
    try writeName(w, schema);
    try w.print(".{s})", .{operator.name});
}

// Types

const SqlType = struct {
    internal: []const u8,
    sql: []const u8,
    /// What follows the modifiers.
    suffix: []const u8 = "",
    modifiers: enum { none, optional, required } = .none,
};

/// Types that SQL has its own names for.
const sql_types = [_]SqlType{
    .{ .internal = "bool", .sql = "boolean" },
    .{ .internal = "int2", .sql = "smallint" },
    .{ .internal = "int4", .sql = "integer" },
    .{ .internal = "int8", .sql = "bigint" },
    .{ .internal = "float4", .sql = "real" },
    .{ .internal = "float8", .sql = "double precision" },
    .{ .internal = "json", .sql = "json" },
    .{ .internal = "numeric", .sql = "numeric", .modifiers = .optional },
    .{ .internal = "varchar", .sql = "character varying", .modifiers = .optional },
    .{ .internal = "bpchar", .sql = "character", .modifiers = .required },
    .{ .internal = "varbit", .sql = "bit varying", .modifiers = .optional },
    .{ .internal = "bit", .sql = "bit", .modifiers = .required },
    .{ .internal = "time", .sql = "time", .suffix = " without time zone", .modifiers = .optional },
    .{ .internal = "timetz", .sql = "time", .suffix = " with time zone", .modifiers = .optional },
    .{ .internal = "timestamp", .sql = "timestamp", .suffix = " without time zone", .modifiers = .optional },
    .{ .internal = "timestamptz", .sql = "timestamp", .suffix = " with time zone", .modifiers = .optional },
    // Modifiers of intervals are only written after the internal name.
    .{ .internal = "interval", .sql = "interval" },
};

pub fn typeName(w: *Writer, t: ast.TypeName) Error!void {
    if (t.is_set) try w.writeAll("SETOF ");
    const suffix = if (sqlType(t)) |sql_type| suffix: {
        try w.writeAll(sql_type.sql);
        break :suffix sql_type.suffix;
    } else suffix: {
        try qualifiedName(w, t.name);
        break :suffix "";
    };
    if (t.modifiers.len > 0) try parenthesized(w, t.modifiers, expression);
    try w.writeAll(suffix);
    if (t.of_column) try w.writeAll("%TYPE");
    for (0..t.dimensions) |_| try w.writeAll("[]");
}

fn sqlType(t: ast.TypeName) ?SqlType {
    if (t.of_column or t.name.parts.len != 2 or !std.mem.eql(u8, t.name.parts[0], "pg_catalog")) return null;
    for (sql_types) |sql_type| if (std.mem.eql(u8, sql_type.internal, t.name.parts[1])) {
        const fits = switch (sql_type.modifiers) {
            .none => t.modifiers.len == 0,
            .optional => true,
            .required => t.modifiers.len > 0,
        };
        return if (fits) sql_type else null;
    };
    return null;
}

// Expressions

/// An expression between operators or before a suffix.
fn operand(w: *Writer, e: *const Expr) Error!void {
    const needs_parens = switch (e.node) {
        .integer, .decimal => |digits| digits[0] == '-',
        .null, .boolean, .string, .bit_string, .hex_string, .parameter, .column, .star => false,
        .call, .special, .case, .query, .exists, .array, .array_query, .row, .subscript, .field, .grouping => false,
        else => true,
    };
    if (needs_parens) try w.writeByte('(');
    try expression(w, e.*);
    if (needs_parens) try w.writeByte(')');
}

/// What subscripts and fields can follow without parentheses.
fn base(w: *Writer, e: *const Expr, before_field: bool) Error!void {
    const is_plain = switch (e.node) {
        .parameter, .subscript, .field, .query => true,
        // `a.b` is a column of a table.
        .column => !before_field,
        else => false,
    };
    if (is_plain) return expression(w, e.*);
    try w.writeByte('(');
    try expression(w, e.*);
    try w.writeByte(')');
}

pub fn expression(w: *Writer, e: Expr) Error!void {
    switch (e.node) {
        .null => try w.writeAll("NULL"),
        .boolean => |b| try w.writeAll(if (b) "TRUE" else "FALSE"),
        .integer, .decimal => |digits| try w.writeAll(digits),
        .string => |text| try string(w, text),
        .bit_string => |digits| try w.print("B'{s}'", .{digits}),
        .hex_string => |digits| try w.print("X'{s}'", .{digits}),
        .parameter => |number| try w.print("${d}", .{number}),
        .default => try w.writeAll("DEFAULT"),
        .column => |name| try qualifiedName(w, name),
        .star => |name| {
            try qualifiedName(w, name);
            try w.writeAll(if (name.parts.len > 0) ".*" else "*");
        },
        .unary => |u| {
            try operatorName(w, u.operator);
            try w.writeByte(' ');
            try operand(w, u.operand);
        },
        .binary => |b| {
            try operand(w, b.left);
            try w.writeByte(' ');
            try operatorName(w, b.operator);
            try w.writeByte(' ');
            try operand(w, b.right);
        },
        .logical => |l| for (l.operands, 0..) |*o, i| {
            if (i > 0) try w.writeAll(if (l.operator == .@"and") " AND " else " OR ");
            try operand(w, o);
        },
        .not => |o| {
            try w.writeAll("NOT ");
            try operand(w, o);
        },
        .is => |i| {
            try operand(w, i.operand);
            try w.print(" IS{s} {s}", .{ not(i.negated), switch (i.what) {
                .null => "NULL",
                .true => "TRUE",
                .false => "FALSE",
                .unknown => "UNKNOWN",
            } });
        },
        .is_distinct => |i| {
            try operand(w, i.left);
            try w.print(" IS{s} DISTINCT FROM ", .{not(i.negated)});
            try operand(w, i.right);
        },
        .between => |b| {
            try operand(w, b.operand);
            try w.print("{s} BETWEEN{s} ", .{ not(b.negated), if (b.symmetric) " SYMMETRIC" else "" });
            try operand(w, b.low);
            try w.writeAll(" AND ");
            try operand(w, b.high);
        },
        .in_list => |i| {
            try operand(w, i.operand);
            try w.print("{s} IN ", .{not(i.negated)});
            try parenthesized(w, i.list, expression);
        },
        .in_query => |i| {
            try operand(w, i.operand);
            try w.print("{s} IN ", .{not(i.negated)});
            try subquery(w, i.query);
        },
        .quantified => |q| {
            try operand(w, q.left);
            try w.writeByte(' ');
            try operatorName(w, q.operator);
            try w.writeAll(if (q.all) " ALL " else " ANY ");
            if (q.right.node == .query) return subquery(w, q.right.node.query);
            try w.writeByte('(');
            try expression(w, q.right.*);
            try w.writeByte(')');
        },
        .like => |l| {
            try operand(w, l.operand);
            try w.print("{s} {s} ", .{ not(l.negated), switch (l.kind) {
                .like => "LIKE",
                .ilike => "ILIKE",
                .similar => "SIMILAR TO",
            } });
            try operand(w, l.pattern);
            if (l.escape) |escape| {
                try w.writeAll(" ESCAPE ");
                try operand(w, escape);
            }
        },
        .cast => |c| {
            try operand(w, c.operand);
            try w.writeAll("::");
            try typeName(w, c.type);
        },
        .collate => |c| {
            try operand(w, c.operand);
            try w.writeAll(" COLLATE ");
            try qualifiedName(w, c.name);
        },
        .call => |c| try call(w, c),
        .special => |s| {
            try upper(w, @tagName(s.function));
            if (s.arguments.len > 0) try parenthesized(w, s.arguments, expression);
        },
        .case => |c| {
            try w.writeAll("CASE");
            if (c.operand) |o| {
                try w.writeByte(' ');
                try expression(w, o.*);
            }
            for (c.whens) |when| {
                try w.writeAll(" WHEN ");
                try expression(w, when.condition);
                try w.writeAll(" THEN ");
                try expression(w, when.result);
            }
            if (c.otherwise) |o| {
                try w.writeAll(" ELSE ");
                try expression(w, o.*);
            }
            try w.writeAll(" END");
        },
        .query => |q| try subquery(w, q),
        .exists => |q| {
            try w.writeAll("EXISTS ");
            try subquery(w, q);
        },
        .array => |items| {
            try w.writeAll("ARRAY[");
            try list(w, items, expression);
            try w.writeByte(']');
        },
        .array_query => |q| {
            try w.writeAll("ARRAY");
            try subquery(w, q);
        },
        .row => |fields| {
            try w.writeAll("ROW");
            try parenthesized(w, fields, expression);
        },
        .subscript => |s| {
            try base(w, s.base, false);
            try subscript(w, s.lower, s.upper, s.is_slice);
        },
        .field => |f| {
            try base(w, f.base, true);
            try w.writeByte('.');
            if (f.name) |name| try writeName(w, name) else try w.writeByte('*');
        },
        .grouping => |arguments| {
            try w.writeAll("GROUPING");
            try parenthesized(w, arguments, expression);
        },
        .current_of => |cursor| {
            try w.writeAll("CURRENT OF ");
            try writeName(w, cursor);
        },
    }
}

fn not(negated: bool) []const u8 {
    return if (negated) " NOT" else "";
}

fn upper(w: *Writer, word: []const u8) Error!void {
    for (word) |c| try w.writeByte(std.ascii.toUpper(c));
}

fn subscript(w: *Writer, lower: ?*const Expr, high: ?*const Expr, is_slice: bool) Error!void {
    try w.writeByte('[');
    if (lower) |e| try expression(w, e.*);
    // With spaces, as `a[b::c]` would be a cast.
    if (is_slice) try w.writeAll(" : ");
    if (high) |e| try expression(w, e.*);
    try w.writeByte(']');
}

fn call(w: *Writer, c: ast.Call) Error!void {
    try qualifiedName(w, c.name);
    try w.writeByte('(');
    if (c.star) try w.writeByte('*');
    if (c.distinct) try w.writeAll("DISTINCT ");
    for (c.arguments, 0..) |argument, i| {
        if (i > 0) try w.writeAll(", ");
        if (c.variadic and i == c.arguments.len - 1) try w.writeAll("VARIADIC ");
        if (argument.name) |name| {
            try writeName(w, name);
            try w.writeAll(" => ");
        }
        try expression(w, argument.value);
    }
    if (!c.within_group) try orderBy(w, c.order_by);
    try w.writeByte(')');
    if (c.within_group) {
        try w.writeAll(" WITHIN GROUP (");
        try list(w, @as([]const []const ast.SortItem, &.{c.order_by}), orderByAlone);
        try w.writeByte(')');
    }
    if (c.filter) |filter| {
        try w.writeAll(" FILTER (WHERE ");
        try expression(w, filter.*);
        try w.writeByte(')');
    }
    if (c.over) |over| {
        try w.writeAll(" OVER ");
        if (over.is_reference) try writeName(w, over.base.?) else try window(w, over);
    }
}

fn window(w: *Writer, win: ast.Window) Error!void {
    var separator: []const u8 = "";
    try w.writeByte('(');
    if (win.base) |name| {
        // Words such as "rows" would begin a clause.
        try w.writeByte('"');
        for (name) |c| {
            if (c == '"') try w.writeByte('"');
            try w.writeByte(c);
        }
        try w.writeByte('"');
        separator = " ";
    }
    if (win.partition_by.len > 0) {
        try w.print("{s}PARTITION BY ", .{separator});
        try list(w, win.partition_by, expression);
        separator = " ";
    }
    if (win.order_by.len > 0) {
        try w.writeAll(separator);
        try orderByAlone(w, win.order_by);
        separator = " ";
    }
    if (win.frame) |frame| {
        try w.writeAll(separator);
        try upper(w, @tagName(frame.mode));
        try w.writeAll(if (frame.end == null) " " else " BETWEEN ");
        try frameBound(w, frame.start);
        if (frame.end) |end| {
            try w.writeAll(" AND ");
            try frameBound(w, end);
        }
        try w.writeAll(switch (frame.exclude) {
            .no_others => "",
            .current_row => " EXCLUDE CURRENT ROW",
            .group => " EXCLUDE GROUP",
            .ties => " EXCLUDE TIES",
        });
    }
    try w.writeByte(')');
}

fn frameBound(w: *Writer, bound: ast.Frame.Bound) Error!void {
    switch (bound) {
        .unbounded_preceding => try w.writeAll("UNBOUNDED PRECEDING"),
        .current_row => try w.writeAll("CURRENT ROW"),
        .unbounded_following => try w.writeAll("UNBOUNDED FOLLOWING"),
        .preceding, .following => |offset| {
            // A column could have the name "unbounded".
            const is_number = offset.node == .integer;
            if (!is_number) try w.writeByte('(');
            try expression(w, offset.*);
            if (!is_number) try w.writeByte(')');
            try w.writeAll(if (bound == .preceding) " PRECEDING" else " FOLLOWING");
        },
    }
}

// Queries

fn subquery(w: *Writer, q: *const ast.Select) Error!void {
    try w.writeByte('(');
    try query(w, q);
    try w.writeByte(')');
}

pub fn query(w: *Writer, q: *const ast.Select) Error!void {
    if (q.with) |w_clause| try with(w, w_clause);
    switch (q.body) {
        .select => |*core| try selectCore(w, core),
        .values => |rows| {
            try w.writeAll("VALUES ");
            try list(w, rows, valueRow);
        },
        .set_operation => |s| {
            try subquery(w, s.left);
            try w.writeByte(' ');
            try upper(w, @tagName(s.kind));
            try w.writeAll(if (s.all) " ALL " else " ");
            try subquery(w, s.right);
        },
    }
    try orderBy(w, q.order_by);
    if (q.limit) |limit| {
        try w.writeAll(if (q.with_ties) " FETCH FIRST " else " LIMIT ");
        try operand(w, limit);
        if (q.with_ties) try w.writeAll(" ROWS WITH TIES");
    }
    if (q.offset) |offset| {
        try w.writeAll(" OFFSET ");
        try operand(w, offset);
    }
    for (q.locking) |locking| {
        try w.writeAll(switch (locking.strength) {
            .update => " FOR UPDATE",
            .no_key_update => " FOR NO KEY UPDATE",
            .share => " FOR SHARE",
            .key_share => " FOR KEY SHARE",
        });
        if (locking.of.len > 0) try w.writeAll(" OF ");
        try list(w, locking.of, qualifiedName);
        try w.writeAll(switch (locking.wait) {
            .block => "",
            .nowait => " NOWAIT",
            .skip_locked => " SKIP LOCKED",
        });
    }
}

fn valueRow(w: *Writer, row: []const Expr) Error!void {
    try parenthesized(w, row, expression);
}

fn orderBy(w: *Writer, items: []const ast.SortItem) Error!void {
    if (items.len == 0) return;
    try w.writeByte(' ');
    try orderByAlone(w, items);
}

fn orderByAlone(w: *Writer, items: []const ast.SortItem) Error!void {
    if (items.len == 0) return;
    try w.writeAll("ORDER BY ");
    try list(w, items, sortItem);
}

fn sortItem(w: *Writer, item: ast.SortItem) Error!void {
    try expression(w, item.expr);
    switch (item.direction) {
        .ascending => {},
        .descending => try w.writeAll(" DESC"),
        .using => |operator| {
            try w.writeAll(" USING ");
            try operatorName(w, operator);
        },
    }
    try nullsOrder(w, item.nulls);
}

fn nullsOrder(w: *Writer, nulls: @FieldType(ast.SortItem, "nulls")) Error!void {
    try w.writeAll(switch (nulls) {
        .default => "",
        .first => " NULLS FIRST",
        .last => " NULLS LAST",
    });
}

fn selectCore(w: *Writer, core: *const ast.SelectCore) Error!void {
    try w.writeAll("SELECT");
    switch (core.distinct) {
        .none => {},
        .all => try w.writeAll(" DISTINCT"),
        .on => |keys| {
            try w.writeAll(" DISTINCT ON ");
            try parenthesized(w, keys, expression);
        },
    }
    if (core.targets.len > 0) try w.writeByte(' ');
    try list(w, core.targets, target);
    if (core.into) |into| {
        try w.writeAll(switch (into.persistence) {
            .permanent => " INTO ",
            .temporary => " INTO TEMPORARY ",
            .unlogged => " INTO UNLOGGED ",
        });
        try qualifiedName(w, into.name);
    }
    try fromList(w, " FROM ", core.from);
    try where(w, core.where);
    if (core.group_by.len > 0) {
        try w.writeAll(if (core.group_distinct) " GROUP BY DISTINCT " else " GROUP BY ");
        try list(w, core.group_by, groupItem);
    }
    if (core.having) |having| {
        try w.writeAll(" HAVING ");
        try expression(w, having.*);
    }
    if (core.windows.len > 0) try w.writeAll(" WINDOW ");
    try list(w, core.windows, namedWindow);
}

fn target(w: *Writer, t: ast.Target) Error!void {
    try expression(w, t.expr);
    if (t.alias) |alias| {
        try w.writeAll(" AS ");
        try writeName(w, alias);
    }
}

fn namedWindow(w: *Writer, named: ast.NamedWindow) Error!void {
    try writeName(w, named.name);
    try w.writeAll(" AS ");
    try window(w, named.window);
}

fn where(w: *Writer, condition: ?*const Expr) Error!void {
    const e = condition orelse return;
    try w.writeAll(" WHERE ");
    try expression(w, e.*);
}

fn groupItem(w: *Writer, item: ast.GroupItem) Error!void {
    switch (item) {
        .expr => |e| {
            // ROW(a, b) in parentheses would be a list, and a function named "rollup" a ROLLUP.
            if (e.node == .row) return expression(w, e);
            if (e.node == .column) return expression(w, e);
            try w.writeByte('(');
            try expression(w, e);
            try w.writeByte(')');
        },
        .empty => try w.writeAll("()"),
        .rollup => |members| {
            try w.writeAll("ROLLUP ");
            try parenthesized(w, members, groupMember);
        },
        .cube => |members| {
            try w.writeAll("CUBE ");
            try parenthesized(w, members, groupMember);
        },
        .sets => |items| {
            try w.writeAll("GROUPING SETS ");
            try parenthesized(w, items, groupItem);
        },
        .list => |items| try groupList(w, items),
    }
}

fn groupMember(w: *Writer, items: []const Expr) Error!void {
    if (items.len == 1) try expression(w, items[0]) else try groupList(w, items);
}

fn groupList(w: *Writer, items: []const Expr) Error!void {
    if (items.len > 1) return parenthesized(w, items, expression);
    try w.writeAll("(ROW");
    try parenthesized(w, items, expression);
    try w.writeByte(')');
}

fn with(w: *Writer, clause: ast.With) Error!void {
    try w.writeAll(if (clause.recursive) "WITH RECURSIVE " else "WITH ");
    try list(w, clause.tables, commonTable);
    try w.writeByte(' ');
}

fn commonTable(w: *Writer, table: ast.CommonTable) Error!void {
    try writeName(w, table.name);
    try columnNames(w, table.columns);
    try w.writeAll(" AS ");
    if (table.materialized) |materialized| try w.writeAll(if (materialized) "MATERIALIZED " else "NOT MATERIALIZED ");
    try w.writeByte('(');
    try statement(w, table.statement.kind);
    try w.writeByte(')');
    if (table.search) |search| {
        try w.writeAll(if (search.breadth) " SEARCH BREADTH FIRST BY " else " SEARCH DEPTH FIRST BY ");
        try list(w, search.columns, writeName);
        try w.writeAll(" SET ");
        try writeName(w, search.into);
    }
    if (table.cycle) |cycle| {
        try w.writeAll(" CYCLE ");
        try list(w, cycle.columns, writeName);
        try w.writeAll(" SET ");
        try writeName(w, cycle.mark);
        if (cycle.value) |value| {
            try w.writeAll(" TO ");
            try expression(w, value.*);
            try w.writeAll(" DEFAULT ");
            try expression(w, cycle.default.?.*);
        }
        try w.writeAll(" USING ");
        try writeName(w, cycle.path);
    }
}

// FROM

fn fromList(w: *Writer, comptime before: []const u8, items: []const ast.FromItem) Error!void {
    if (items.len == 0) return;
    try w.writeAll(before);
    try list(w, items, fromItem);
}

fn fromItem(w: *Writer, item: ast.FromItem) Error!void {
    switch (item) {
        .table => |t| try relation(w, t),
        .query => |q| {
            if (q.lateral) try w.writeAll("LATERAL ");
            try subquery(w, q.select);
            try tableAlias(w, q.alias);
        },
        .function => |f| {
            if (f.lateral) try w.writeAll("LATERAL ");
            // Only ROWS FROM has room for functions without parentheses.
            if (f.calls.len == 1 and f.calls[0].node == .call) {
                try expression(w, f.calls[0]);
            } else {
                try w.writeAll("ROWS FROM ");
                try parenthesized(w, f.calls, expression);
            }
            if (f.ordinality) try w.writeAll(" WITH ORDINALITY");
            try tableAlias(w, f.alias);
            if (f.columns.len > 0) {
                try w.writeAll(if (f.alias == null) " AS " else " ");
                try parenthesized(w, f.columns, columnDefinition);
            }
        },
        .join => |j| {
            if (j.alias != null) try w.writeByte('(');
            try fromItem(w, j.left);
            if (j.condition == .natural) try w.writeAll(" NATURAL");
            try w.writeAll(switch (j.kind) {
                .cross => " CROSS JOIN ",
                .inner => " JOIN ",
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .full => " FULL JOIN ",
            });
            const needs_parens = j.right == .join and j.right.join.alias == null;
            if (needs_parens) try w.writeByte('(');
            try fromItem(w, j.right);
            if (needs_parens) try w.writeByte(')');
            switch (j.condition) {
                .none, .natural => {},
                .on => |condition| {
                    try w.writeAll(" ON ");
                    try expression(w, condition);
                },
                .using => |using| {
                    try w.writeAll(" USING");
                    try columnNames(w, using.columns);
                    if (using.alias) |alias| {
                        try w.writeAll(" AS ");
                        try writeName(w, alias);
                    }
                },
            }
            if (j.alias != null) try w.writeByte(')');
            try tableAlias(w, j.alias);
        },
    }
}

fn relation(w: *Writer, t: ast.FromItem.Table) Error!void {
    if (t.only) try w.writeAll("ONLY ");
    try qualifiedName(w, t.name);
    try tableAlias(w, t.alias);
    if (t.sample) |sample| {
        try w.writeAll(" TABLESAMPLE ");
        try qualifiedName(w, sample.method);
        try parenthesized(w, sample.arguments, expression);
        if (sample.seed) |seed| {
            try w.writeAll(" REPEATABLE (");
            try expression(w, seed.*);
            try w.writeByte(')');
        }
    }
}

fn tableAlias(w: *Writer, alias: ?ast.Alias) Error!void {
    const a = alias orelse return;
    try w.writeAll(" AS ");
    try writeName(w, a.name);
    try columnNames(w, a.columns);
}

fn columnDefinition(w: *Writer, column: ast.ColumnDefinition) Error!void {
    try writeName(w, column.name);
    try w.writeByte(' ');
    try typeName(w, column.type.?);
    if (column.collation) |name| {
        try w.writeAll(" COLLATE ");
        try qualifiedName(w, name);
    }
}

// Statements that change rows

fn insert(w: *Writer, s: *const ast.Insert) Error!void {
    if (s.with) |clause| try with(w, clause);
    try w.writeAll("INSERT INTO ");
    try qualifiedName(w, s.table);
    if (s.alias) |alias| {
        try w.writeAll(" AS ");
        try writeName(w, alias);
    }
    try insertColumns(w, s.columns, s.overriding);
    if (s.source) |source| {
        try w.writeByte(' ');
        try query(w, source);
    } else try w.writeAll(" DEFAULT VALUES");
    if (s.on_conflict) |conflict| {
        try w.writeAll(" ON CONFLICT");
        switch (conflict.target) {
            .none => {},
            .constraint => |name| {
                try w.writeAll(" ON CONSTRAINT ");
                try writeName(w, name);
            },
            .index => |index| {
                try w.writeByte(' ');
                try parenthesized(w, index.elements, indexElement);
                try where(w, index.where);
            },
        }
        if (conflict.update) |u| {
            try w.writeAll(" DO UPDATE SET ");
            try list(w, u.sets, assignment);
            try where(w, u.where);
        } else try w.writeAll(" DO NOTHING");
    }
    try returning(w, s.returning);
}

fn insertColumns(w: *Writer, columns: []const ast.ColumnTarget, overriding: @FieldType(ast.Insert, "overriding")) Error!void {
    if (columns.len > 0) {
        try w.writeByte(' ');
        try parenthesized(w, columns, columnTarget);
    }
    try w.writeAll(switch (overriding) {
        .none => "",
        .user => " OVERRIDING USER VALUE",
        .system => " OVERRIDING SYSTEM VALUE",
    });
}

pub fn indexElement(w: *Writer, element: ast.IndexElement) Error!void {
    const is_plain = switch (element.expr.node) {
        .call, .special => true,
        .column => |name| name.parts.len == 1,
        else => false,
    };
    if (!is_plain) try w.writeByte('(');
    try expression(w, element.expr);
    if (!is_plain) try w.writeByte(')');
    if (element.collation) |name| {
        try w.writeAll(" COLLATE ");
        try qualifiedName(w, name);
    }
    if (element.operator_class) |name| {
        try w.writeByte(' ');
        try qualifiedName(w, name);
    }
    if (element.descending) try w.writeAll(" DESC");
    try nullsOrder(w, element.nulls);
}

fn columnTarget(w: *Writer, t: ast.ColumnTarget) Error!void {
    try writeName(w, t.name);
    for (t.path) |step| switch (step) {
        .field => |name| {
            try w.writeByte('.');
            try writeName(w, name);
        },
        .subscript => |s| try subscript(w, s.lower, s.upper, s.is_slice),
    };
}

fn assignment(w: *Writer, a: ast.Assignment) Error!void {
    if (a.is_row) try parenthesized(w, a.targets, columnTarget) else try columnTarget(w, a.targets[0]);
    try w.writeAll(" = ");
    try expression(w, a.value);
}

fn returning(w: *Writer, targets: []const ast.Target) Error!void {
    if (targets.len == 0) return;
    try w.writeAll(" RETURNING ");
    try list(w, targets, target);
}

fn update(w: *Writer, s: *const ast.Update) Error!void {
    if (s.with) |clause| try with(w, clause);
    try w.writeAll("UPDATE ");
    try relation(w, s.table);
    try w.writeAll(" SET ");
    try list(w, s.sets, assignment);
    try fromList(w, " FROM ", s.from);
    try where(w, s.where);
    try returning(w, s.returning);
}

fn delete(w: *Writer, s: *const ast.Delete) Error!void {
    if (s.with) |clause| try with(w, clause);
    try w.writeAll("DELETE FROM ");
    try relation(w, s.table);
    try fromList(w, " USING ", s.using);
    try where(w, s.where);
    try returning(w, s.returning);
}

fn merge(w: *Writer, s: *const ast.Merge) Error!void {
    if (s.with) |clause| try with(w, clause);
    try w.writeAll("MERGE INTO ");
    try relation(w, s.table);
    try w.writeAll(" USING ");
    try fromItem(w, s.source);
    try w.writeAll(" ON ");
    try expression(w, s.condition);
    for (s.whens) |when| {
        try w.writeAll(switch (when.match) {
            .matched => " WHEN MATCHED",
            .not_matched_by_source => " WHEN NOT MATCHED BY SOURCE",
            .not_matched_by_target => " WHEN NOT MATCHED",
        });
        if (when.condition) |condition| {
            try w.writeAll(" AND ");
            try expression(w, condition);
        }
        try w.writeAll(" THEN ");
        switch (when.action) {
            .nothing => try w.writeAll("DO NOTHING"),
            .delete => try w.writeAll("DELETE"),
            .update => |sets| {
                try w.writeAll("UPDATE SET ");
                try list(w, sets, assignment);
            },
            .insert => |i| {
                try w.writeAll("INSERT");
                try insertColumns(w, i.columns, i.overriding);
                if (i.values) |values| {
                    try w.writeAll(" VALUES ");
                    try parenthesized(w, values, expression);
                } else try w.writeAll(" DEFAULT VALUES");
            },
        }
    }
    try returning(w, s.returning);
}
