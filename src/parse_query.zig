//! The grammar of queries: SELECT, VALUES, TABLE, WITH, and set operations.

const std = @import("std");
const ast = @import("ast.zig");
const parse_dml = @import("parse_dml.zig");
const parse_expr = @import("parse_expr.zig");
const parser_file = @import("parser.zig");
const Parser = parser_file.Parser;
const Error = parser_file.Error;
const Token = @import("lexer.zig").Token;
const Expr = ast.Expr;
const Select = ast.Select;

/// True for a parenthesis too, which may begin a query.
pub fn startsQuery(p: *Parser) Error!bool {
    return startsQueryAt(p, 0);
}

pub fn startsQueryAt(p: *Parser, n: usize) Error!bool {
    const token = try p.peekAt(n);
    if (token.kind == .left_paren) return true;
    if (token.isKeyword("values")) return (try p.peekAt(n + 1)).kind == .left_paren;
    return token.isKeyword("select") or token.isKeyword("with") or token.isKeyword("table");
}

/// A query, or WITH before a statement that changes rows.
pub fn queryStatement(p: *Parser) Error!ast.Statement.Kind {
    if (!try p.isWord("with")) return .{ .select = try query(p) };
    const pos = try p.position();
    const clause = try with(p);
    if (try parse_dml.statement(p, clause)) |s| return s;
    return .{ .select = try queryAfterWith(p, pos, clause) };
}

pub fn query(p: *Parser) Error!*const Select {
    try p.checkStack();
    const pos = try p.position();
    return queryAfterWith(p, pos, if (try p.isWord("with")) try with(p) else null);
}

fn queryAfterWith(p: *Parser, pos: u32, clause: ?ast.With) Error!*const Select {
    const body = try setOperations(p, try operand(p), 1);
    return finish(p, pos, body, clause);
}

/// Whether a query in parentheses goes on after them.
pub fn continuesQuery(p: *Parser) Error!bool {
    const Next = enum { @"union", intersect, except, order, limit, offset, fetch, @"for" };
    const token = try p.peek();
    return token.kind == .keyword and std.meta.stringToEnum(Next, token.text) != null;
}

pub fn continueQuery(p: *Parser, first: *const Select) Error!*const Select {
    return finish(p, first.pos, try setOperations(p, first, 1), null);
}

const SetKind = @FieldType(ast.SetOperation, "kind");

fn setOperations(p: *Parser, first: *const Select, min: u8) Error!*const Select {
    var left = first;
    while (true) {
        const token = try p.peek();
        if (token.kind != .keyword) return left;
        const kind = std.meta.stringToEnum(SetKind, token.text) orelse return left;
        const level: u8 = if (kind == .intersect) 2 else 1;
        if (level < min) return left;
        _ = try p.take();
        const all = try p.acceptWord("all");
        if (!all) _ = try p.acceptWord("distinct");
        const right = try setOperations(p, try operand(p), level + 1);
        left = try create(p, .{
            .pos = left.pos,
            .body = .{ .set_operation = .{ .kind = kind, .all = all, .left = left, .right = right } },
        });
    }
}

fn create(p: *Parser, select: Select) Error!*const Select {
    var s = select;
    s.height = try p.heightAbove(.{ s.with, s.body, s.order_by, s.limit, s.offset });
    return p.create(Select, s);
}

fn operand(p: *Parser) Error!*const Select {
    const token = try p.peek();
    if (token.kind == .left_paren) {
        _ = try p.take();
        const inner = try query(p);
        try p.expect(.right_paren);
        return inner;
    }
    const pos = token.start;
    if (try p.acceptWord("values")) {
        return create(p, .{ .pos = pos, .body = .{ .values = try p.list([]const Expr, valueRow) } });
    }
    if (try p.acceptWord("table")) {
        const table = try relation(p, .none);
        const star = try p.expr(pos, .{ .star = .{ .pos = pos, .parts = &.{} } });
        return create(p, .{ .pos = pos, .body = .{ .select = .{
            .targets = try p.dupe(ast.Target, &.{.{ .expr = star }}),
            .from = try p.dupe(ast.FromItem, &.{.{ .table = table }}),
        } } });
    }
    try p.expectWord("select");
    return create(p, .{ .pos = pos, .body = .{ .select = try selectCore(p) } });
}

fn valueRow(p: *Parser) Error![]const Expr {
    return p.parenthesized(Expr, parse_expr.expression);
}

fn selectCore(p: *Parser) Error!ast.SelectCore {
    var core: ast.SelectCore = .{};
    if (try p.acceptWord("distinct")) {
        core.distinct = if (try p.acceptWord("on"))
            .{ .on = try p.parenthesized(Expr, parse_expr.expression) }
        else
            .all;
    } else _ = try p.acceptWord("all");

    if (!try endsTargets(p)) core.targets = try p.list(ast.Target, target);
    if (try p.acceptWord("into")) {
        const kind = try persistence(p);
        _ = try p.acceptWord("table");
        core.into = .{ .name = try p.qualifiedName(), .persistence = kind };
    }
    if (try p.acceptWord("from")) core.from = try p.list(ast.FromItem, fromItem);
    core.where = try where(p);
    if (try p.acceptWords(&.{ "group", "by" })) {
        core.group_distinct = try p.acceptWord("distinct");
        if (!core.group_distinct) _ = try p.acceptWord("all");
        core.group_by = try p.list(ast.GroupItem, groupItem);
    }
    if (try p.acceptWord("having")) core.having = try parse_expr.expressionPointer(p);
    if (try p.acceptWord("window")) core.windows = try p.list(ast.NamedWindow, namedWindow);
    return core;
}

pub fn persistence(p: *Parser) Error!ast.Persistence {
    if (try p.acceptWord("unlogged")) return .unlogged;
    if (try p.isWord("local") or try p.isWord("global")) {
        if (try p.isWordAt(1, "temp") or try p.isWordAt(1, "temporary")) _ = try p.take();
    }
    return if (try p.acceptWord("temp") or try p.acceptWord("temporary")) .temporary else .permanent;
}

/// `SELECT FROM t` has no targets.
fn endsTargets(p: *Parser) Error!bool {
    const End = enum { into, from, where, group, having, window, @"union", intersect, except, order, limit, offset, fetch, @"for", returning };
    const token = try p.peek();
    return switch (token.kind) {
        .eof, .semicolon, .right_paren => true,
        .keyword => std.meta.stringToEnum(End, token.text) != null,
        else => false,
    };
}

pub fn target(p: *Parser) Error!ast.Target {
    const e = try parse_expr.expression(p);
    if (try p.acceptWord("as")) return .{ .expr = e, .alias = try p.label() };
    return .{ .expr = e, .alias = if (isBareLabel(try p.peek())) try p.label() else null };
}

/// Whether the word can name a column without AS.
fn isBareLabel(token: Token) bool {
    const NeedsAs = enum {
        array,
        as,
        char,
        character,
        create,
        day,
        except,
        fetch,
        filter,
        @"for",
        from,
        grant,
        group,
        having,
        hour,
        intersect,
        into,
        isnull,
        limit,
        minute,
        month,
        notnull,
        offset,
        on,
        order,
        over,
        overlaps,
        precision,
        returning,
        second,
        to,
        @"union",
        varying,
        where,
        window,
        with,
        within,
        without,
        year,
    };
    if (token.kind == .name) return true;
    return token.kind == .keyword and std.meta.stringToEnum(NeedsAs, token.text) == null;
}

pub fn where(p: *Parser) Error!?*const Expr {
    return if (try p.acceptWord("where")) try parse_expr.expressionPointer(p) else null;
}

pub fn returning(p: *Parser) Error![]const ast.Target {
    return if (try p.acceptWord("returning")) p.list(ast.Target, target) else &.{};
}

fn groupItem(p: *Parser) Error!ast.GroupItem {
    try p.checkStack();
    const first = try p.peek();
    const second = try p.peekAt(1);
    if (first.kind == .left_paren and second.kind == .right_paren) {
        _ = try p.take();
        _ = try p.take();
        return .empty;
    }
    if (second.kind == .left_paren) {
        if (try p.acceptWord("rollup")) return .{ .rollup = try p.parenthesized([]const Expr, groupMember) };
        if (try p.acceptWord("cube")) return .{ .cube = try p.parenthesized([]const Expr, groupMember) };
    }
    if (try p.acceptWords(&.{ "grouping", "sets" })) return .{ .sets = try p.parenthesized(ast.GroupItem, groupItem) };
    const e = try parse_expr.expression(p);
    return if (first.kind == .left_paren and e.node == .row) .{ .list = e.node.row } else .{ .expr = e };
}

fn groupMember(p: *Parser) Error![]const Expr {
    const has_paren = try p.is(.left_paren);
    const e = try parse_expr.expression(p);
    return if (has_paren and e.node == .row) e.node.row else p.dupe(Expr, &.{e});
}

/// Adds what may follow the body of a query. As in PostgreSQL, this may also come after
/// parentheses, `(SELECT 1) LIMIT 1`, but each clause only once.
fn finish(p: *Parser, pos: u32, body: *const Select, clause: ?ast.With) Error!*const Select {
    var s = body.*;
    var changed = false;
    s.pos = pos;
    if (clause) |w| {
        if (s.with != null) return p.failAt(.syntax_error, pos, "multiple WITH clauses not allowed", .{});
        s.with = w;
        changed = true;
    }
    if (try p.isWord("order")) {
        const at = try p.position();
        if (s.order_by.len > 0) return p.failAt(.syntax_error, at, "multiple ORDER BY clauses not allowed", .{});
        s.order_by = try orderBy(p);
        changed = true;
    }
    var locking: std.ArrayList(ast.Locking) = .empty;
    while (true) : (changed = true) {
        const at = try p.position();
        if (try p.acceptWord("limit")) {
            if (s.limit != null) return p.failAt(.syntax_error, at, "multiple LIMIT clauses not allowed", .{});
            s.limit = if (try p.acceptWord("all"))
                try p.create(Expr, try p.expr(at, .null))
            else
                try parse_expr.expressionPointer(p);
        } else if (try p.acceptWord("offset")) {
            if (s.offset != null) return p.failAt(.syntax_error, at, "multiple OFFSET clauses not allowed", .{});
            s.offset = try parse_expr.expressionPointer(p);
            if (!try p.acceptWord("row")) _ = try p.acceptWord("rows");
        } else if (try p.acceptWord("fetch")) {
            if (s.limit != null) return p.failAt(.syntax_error, at, "multiple LIMIT clauses not allowed", .{});
            if (!try p.acceptWord("first")) try p.expectWord("next");
            s.limit = if (try p.isWord("row") or try p.isWord("rows"))
                try p.create(Expr, try p.expr(at, .{ .integer = "1" }))
            else
                try parse_expr.expressionPointer(p);
            if (!try p.acceptWord("row")) try p.expectWord("rows");
            if (!try p.acceptWord("only")) {
                try p.expectWords(&.{ "with", "ties" });
                s.with_ties = true;
                if (s.order_by.len == 0) return p.failAt(.syntax_error, at, "WITH TIES cannot be specified without ORDER BY clause", .{});
            }
        } else if (try p.acceptWord("for")) {
            try p.append(ast.Locking, &locking, try lockingClause(p, at));
        } else break;
    }
    if (locking.items.len > 0) {
        s.locking = std.mem.concat(p.arena, ast.Locking, &.{ s.locking, locking.items }) catch return p.diag.outOfMemory();
    }
    return if (changed) create(p, s) else body;
}

fn lockingClause(p: *Parser, pos: u32) Error!ast.Locking {
    const strength: @FieldType(ast.Locking, "strength") = if (try p.acceptWord("update"))
        .update
    else if (try p.acceptWords(&.{ "no", "key", "update" }))
        .no_key_update
    else if (try p.acceptWord("share"))
        .share
    else strength: {
        try p.expectWords(&.{ "key", "share" });
        break :strength .key_share;
    };
    return .{
        .pos = pos,
        .strength = strength,
        .of = if (try p.acceptWord("of")) try p.list(ast.Name, Parser.qualifiedName) else &.{},
        .wait = if (try p.acceptWord("nowait")) .nowait else if (try p.acceptWords(&.{ "skip", "locked" })) .skip_locked else .block,
    };
}

pub fn orderBy(p: *Parser) Error![]const ast.SortItem {
    if (!try p.acceptWord("order")) return &.{};
    try p.expectWord("by");
    return p.list(ast.SortItem, sortItem);
}

fn sortItem(p: *Parser) Error!ast.SortItem {
    var item: ast.SortItem = .{ .expr = try parse_expr.expression(p) };
    if (try p.acceptWord("desc")) {
        item.direction = .descending;
    } else if (try p.acceptWord("using")) {
        item.direction = .{ .using = try parse_expr.anyOperator(p) };
    } else _ = try p.acceptWord("asc");
    item.nulls = try nullsOrder(p);
    return item;
}

pub fn nullsOrder(p: *Parser) Error!@FieldType(ast.SortItem, "nulls") {
    if (try p.acceptWords(&.{ "nulls", "first" })) return .first;
    return if (try p.acceptWords(&.{ "nulls", "last" })) .last else .default;
}

// Windows

fn namedWindow(p: *Parser) Error!ast.NamedWindow {
    const pos = try p.position();
    const name = try p.columnId();
    try p.expectWord("as");
    return .{ .pos = pos, .name = name, .window = try window(p) };
}

/// A window in parentheses.
pub fn window(p: *Parser) Error!ast.Window {
    try p.expect(.left_paren);
    var w: ast.Window = .{};
    const first = try p.peek();
    const Clause = enum { partition, range, rows, groups };
    const is_clause = first.kind == .keyword and std.meta.stringToEnum(Clause, first.text) != null;
    if (!is_clause and Parser.isColumnId(first)) w.base = try p.columnId();
    if (try p.acceptWord("partition")) {
        try p.expectWord("by");
        w.partition_by = try parse_expr.expressions(p);
    }
    w.order_by = try orderBy(p);
    w.frame = try frame(p);
    try p.expect(.right_paren);
    return w;
}

fn frame(p: *Parser) Error!?ast.Frame {
    const mode = try p.acceptOneOf(@FieldType(ast.Frame, "mode")) orelse return null;
    const pos = try p.position();
    var f: ast.Frame = .{ .mode = mode, .start = undefined };
    if (try p.acceptWord("between")) {
        f.start = try frameBound(p);
        try p.expectWord("and");
        f.end = try frameBound(p);
    } else f.start = try frameBound(p);

    const end = f.end orelse .current_row;
    const message: ?[]const u8 = if (f.start == .unbounded_following)
        "frame start cannot be UNBOUNDED FOLLOWING"
    else if (end == .unbounded_preceding)
        "frame end cannot be UNBOUNDED PRECEDING"
    else if (f.start == .following and end == .current_row)
        if (f.end == null) "frame starting from following row cannot end with current row" else "frame starting from following row cannot have preceding rows"
    else if (f.start == .current_row and end == .preceding)
        "frame starting from current row cannot have preceding rows"
    else if (f.start == .following and end == .preceding)
        "frame starting from following row cannot have preceding rows"
    else
        null;
    if (message) |m| return p.failAt(.windowing_error, pos, "{s}", .{m});

    if (try p.acceptWord("exclude")) {
        f.exclude = if (try p.acceptWords(&.{ "current", "row" }))
            .current_row
        else if (try p.acceptWord("group"))
            .group
        else if (try p.acceptWord("ties"))
            .ties
        else exclude: {
            try p.expectWords(&.{ "no", "others" });
            break :exclude .no_others;
        };
    }
    return f;
}

fn frameBound(p: *Parser) Error!ast.Frame.Bound {
    if (try p.acceptWords(&.{ "unbounded", "preceding" })) return .unbounded_preceding;
    if (try p.acceptWords(&.{ "unbounded", "following" })) return .unbounded_following;
    if (try p.acceptWords(&.{ "current", "row" })) return .current_row;
    const offset = try parse_expr.expressionPointer(p);
    if (try p.acceptWord("preceding")) return .{ .preceding = offset };
    try p.expectWord("following");
    return .{ .following = offset };
}

// WITH

fn with(p: *Parser) Error!ast.With {
    try p.expectWord("with");
    // "recursive" may also name the first table.
    const recursive = try p.isWord("recursive") and try p.columnIdFollows(1);
    if (recursive) _ = try p.take();
    return .{ .recursive = recursive, .tables = try p.list(ast.CommonTable, commonTable) };
}

fn commonTable(p: *Parser) Error!ast.CommonTable {
    const pos = try p.position();
    const name = try p.columnId();
    const columns = try p.optionalColumns();
    try p.expectWord("as");
    const materialized: ?bool = if (try p.acceptWord("materialized"))
        true
    else if (try p.acceptWords(&.{ "not", "materialized" }))
        false
    else
        null;
    try p.expect(.left_paren);
    const start = try p.position();
    const s = try parser_file.statement(p);
    switch (s.kind) {
        .select, .insert, .update, .delete, .merge => {},
        else => return p.failAt(.syntax_error, start, "WITH requires a query or a statement that changes rows", .{}),
    }
    try p.expect(.right_paren);
    var table: ast.CommonTable = .{
        .pos = pos,
        .name = name,
        .columns = columns,
        .materialized = materialized,
        .statement = try p.create(ast.Statement, s),
    };
    if (try p.acceptWord("search")) {
        const breadth = try p.acceptWord("breadth");
        if (!breadth) try p.expectWord("depth");
        try p.expectWords(&.{ "first", "by" });
        const by = try p.list([]const u8, Parser.columnId);
        try p.expectWord("set");
        table.search = .{ .breadth = breadth, .columns = by, .into = try p.columnId() };
    }
    if (try p.acceptWord("cycle")) {
        const by = try p.list([]const u8, Parser.columnId);
        try p.expectWord("set");
        const mark = try p.columnId();
        var value: ?*const Expr = null;
        var default: ?*const Expr = null;
        if (try p.acceptWord("to")) {
            value = try parse_expr.expressionPointer(p);
            try p.expectWord("default");
            default = try parse_expr.expressionPointer(p);
        }
        try p.expectWord("using");
        table.cycle = .{ .columns = by, .mark = mark, .value = value, .default = default, .path = try p.columnId() };
    }
    return table;
}

// FROM

pub fn fromItem(p: *Parser) Error!ast.FromItem {
    try p.checkStack();
    return joins(p, try tablePrimary(p));
}

fn joins(p: *Parser, first: ast.FromItem) Error!ast.FromItem {
    var left = first;
    while (try join(p, left)) |longer| left = longer;
    return left;
}

/// Extends `left` by the join that follows, if there is one.
fn join(p: *Parser, left: ast.FromItem) Error!?ast.FromItem {
    const pos = try p.position();
    if (try p.acceptWord("cross")) {
        try p.expectWord("join");
        return try createJoin(p, .{ .pos = pos, .kind = .cross, .left = left, .right = try tablePrimary(p), .condition = .none });
    }
    const natural = try p.acceptWord("natural");
    const Side = enum { left, right, full };
    const Kind = @FieldType(ast.Join, "kind");
    var kind: Kind = .inner;
    if (try p.acceptOneOf(Side)) |side| {
        kind = switch (side) {
            .left => .left,
            .right => .right,
            .full => .full,
        };
        _ = try p.acceptWord("outer");
        try p.expectWord("join");
    } else if (try p.acceptWord("inner") or natural) {
        try p.expectWord("join");
    } else if (!try p.acceptWord("join")) return null;

    var right = try tablePrimary(p);
    if (natural) return try createJoin(p, .{ .pos = pos, .kind = kind, .left = left, .right = right, .condition = .natural });
    // In `a JOIN b JOIN c ON x ON y`, the inner join comes first.
    try p.checkStack();
    while (!try p.isWord("on") and !try p.isWord("using")) right = try join(p, right) orelse return p.unexpected();
    if (try p.acceptWord("on")) {
        const condition = try parse_expr.expression(p);
        return try createJoin(p, .{ .pos = pos, .kind = kind, .left = left, .right = right, .condition = .{ .on = condition } });
    }
    _ = try p.take();
    const columns = try p.parenthesized([]const u8, Parser.columnId);
    const name = if (try p.acceptWord("as")) try p.columnId() else null;
    return try createJoin(p, .{
        .pos = pos,
        .kind = kind,
        .left = left,
        .right = right,
        .condition = .{ .using = .{ .columns = columns, .alias = name } },
    });
}

fn createJoin(p: *Parser, j: ast.Join) Error!ast.FromItem {
    var full = j;
    full.height = try p.heightAbove(.{ j.left, j.right, j.condition });
    return .{ .join = try p.create(ast.Join, full) };
}

const ParenContent = union(enum) { query: *const Select, item: ast.FromItem };

/// Parentheses in FROM hold a query or a join; which one may only show later, as in
/// `((SELECT 1) UNION SELECT 2)` and `((SELECT 1) a CROSS JOIN b)`.
fn parens(p: *Parser) Error!ParenContent {
    try p.checkStack();
    const pos = try p.position();
    try p.expect(.left_paren);
    const content: ParenContent = content: {
        if (!try p.is(.left_paren)) {
            if (try startsQuery(p)) break :content .{ .query = try query(p) };
            break :content .{ .item = try fromItem(p) };
        }
        switch (try parens(p)) {
            .query => |q| {
                if (try p.is(.right_paren)) break :content .{ .query = q };
                if (try continuesQuery(p)) break :content .{ .query = try continueQuery(p, q) };
                const first: ast.FromItem = .{ .query = .{ .pos = pos, .lateral = false, .select = q, .alias = try alias(p) } };
                break :content .{ .item = try joins(p, first) };
            },
            .item => |item| break :content .{ .item = try joins(p, try aliasJoin(p, item)) },
        }
    };
    if (content == .item and content.item != .join) return p.unexpected();
    try p.expect(.right_paren);
    return content;
}

fn aliasJoin(p: *Parser, item: ast.FromItem) Error!ast.FromItem {
    const a = try alias(p) orelse return item;
    var j = item.join.*;
    j.alias = a;
    return .{ .join = try p.create(ast.Join, j) };
}

fn tablePrimary(p: *Parser) Error!ast.FromItem {
    const first = try p.peek();
    const pos = first.start;
    if (first.kind == .left_paren) switch (try parens(p)) {
        .query => |q| return .{ .query = .{ .pos = pos, .lateral = false, .select = q, .alias = try alias(p) } },
        .item => |item| return aliasJoin(p, item),
    };
    const lateral = try p.acceptWord("lateral");
    if (lateral and try p.is(.left_paren)) {
        _ = try p.take();
        const q = try query(p);
        try p.expect(.right_paren);
        return .{ .query = .{ .pos = pos, .lateral = true, .select = q, .alias = try alias(p) } };
    }
    if (try p.areWords(&.{ "rows", "from" }) and (try p.peekAt(2)).kind == .left_paren) {
        _ = try p.take();
        _ = try p.take();
        const calls = try p.parenthesized(Expr, functionCall);
        return functionTable(p, pos, lateral, calls);
    }
    if (lateral or (try p.peekAt(1)).kind == .left_paren and !first.isKeyword("only")) {
        return functionTable(p, pos, lateral, try p.dupe(Expr, &.{try functionCall(p)}));
    }

    if (first.isKeyword("only")) return .{ .table = try sampled(p, try relation(p, .any)) };
    const name = try p.qualifiedName();
    if (try p.is(.left_paren)) {
        return functionTable(p, pos, lateral, try p.dupe(Expr, &.{try parse_expr.call(p, name)}));
    }
    _ = try p.acceptOperator("*");
    return .{ .table = try sampled(p, .{ .name = name, .alias = try alias(p) }) };
}

fn functionCall(p: *Parser) Error!Expr {
    const pos = try p.position();
    const e = try parse_expr.primary(p);
    switch (e.node) {
        .call, .special => return e,
        else => return p.failAt(.syntax_error, pos, "syntax error: a function call is required", .{}),
    }
}

fn functionTable(p: *Parser, pos: u32, lateral: bool, calls: []const Expr) Error!ast.FromItem {
    const ordinality = try p.acceptWords(&.{ "with", "ordinality" });
    var name: ?ast.Alias = null;
    var columns: []const ast.ColumnDefinition = &.{};
    const has_as = try p.acceptWord("as");
    if (has_as and try p.is(.left_paren)) {
        columns = try p.parenthesized(ast.ColumnDefinition, columnDefinition);
    } else if (has_as or Parser.isColumnId(try p.peek())) {
        const text = try p.columnId();
        name = .{ .name = text };
        if (try p.is(.left_paren)) {
            const after = (try p.peekAt(2)).kind;
            if (after == .comma or after == .right_paren)
                name = .{ .name = text, .columns = try p.optionalColumns() }
            else
                columns = try p.parenthesized(ast.ColumnDefinition, columnDefinition);
        }
    }
    return .{ .function = .{
        .pos = pos,
        .lateral = lateral,
        .calls = calls,
        .ordinality = ordinality,
        .alias = name,
        .columns = columns,
    } };
}

fn columnDefinition(p: *Parser) Error!ast.ColumnDefinition {
    const pos = try p.position();
    const name = try p.columnId();
    const type_name = try parse_expr.typeName(p);
    return .{
        .pos = pos,
        .name = name,
        .type = type_name,
        .collation = if (try p.acceptWord("collate")) try p.qualifiedName() else null,
    };
}

fn alias(p: *Parser) Error!?ast.Alias {
    if (!try p.acceptWord("as") and !Parser.isColumnId(try p.peek())) return null;
    const name = try p.columnId();
    return .{ .name = name, .columns = try p.optionalColumns() };
}

pub const AliasRule = enum {
    none,
    any,
    /// A plain name, and not a bare SET, which comes next in UPDATE.
    target,
};

/// `[ONLY] name [*] [alias]`
pub fn relation(p: *Parser, rule: AliasRule) Error!ast.FromItem.Table {
    var table: ast.FromItem.Table = .{ .name = undefined };
    table.only = try p.acceptWord("only");
    const has_paren = table.only and try p.accept(.left_paren);
    table.name = try p.qualifiedName();
    if (has_paren) try p.expect(.right_paren);
    if (!table.only) _ = try p.acceptOperator("*");
    switch (rule) {
        .none => {},
        .any => table.alias = try alias(p),
        .target => if (try p.acceptWord("as") or (!try p.isWord("set") and Parser.isColumnId(try p.peek()))) {
            table.alias = .{ .name = try p.columnId() };
        },
    }
    return table;
}

fn sampled(p: *Parser, table: ast.FromItem.Table) Error!ast.FromItem.Table {
    if (!try p.acceptWord("tablesample")) return table;
    var full = table;
    const method = try p.qualifiedName();
    const arguments = try p.parenthesized(Expr, parse_expr.expression);
    var seed: ?*const Expr = null;
    if (try p.acceptWord("repeatable")) {
        try p.expect(.left_paren);
        seed = try parse_expr.expressionPointer(p);
        try p.expect(.right_paren);
    }
    full.sample = .{ .method = method, .arguments = arguments, .seed = seed };
    return full;
}
