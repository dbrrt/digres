//! The grammar of statements that change rows: INSERT, UPDATE, DELETE, and MERGE.

const std = @import("std");
const ast = @import("ast.zig");
const parse_ddl = @import("parse_ddl.zig");
const parse_expr = @import("parse_expr.zig");
const parse_query = @import("parse_query.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;
const Expr = ast.Expr;

/// Null if the next statement is something else.
pub fn statement(p: *Parser, with: ?ast.With) Error!?ast.Statement.Kind {
    const First = enum { insert, update, delete, merge };
    return switch (try p.acceptOneOf(First) orelse return null) {
        .insert => .{ .insert = try insert(p, with) },
        .update => .{ .update = try update(p, with) },
        .delete => .{ .delete = try delete(p, with) },
        .merge => .{ .merge = try merge(p, with) },
    };
}

fn insert(p: *Parser, with: ?ast.With) Error!*const ast.Insert {
    try p.expectWord("into");
    var s: ast.Insert = .{ .with = with, .table = try p.qualifiedName(), .source = null };
    if (try p.acceptWord("as")) s.alias = try p.columnId();
    if (try p.is(.left_paren) and !try parse_query.startsQueryAt(p, 1)) {
        s.columns = try p.parenthesized(ast.ColumnTarget, columnTarget);
    }
    s.overriding = try overriding(p);
    if (!try p.acceptWords(&.{ "default", "values" })) {
        if (!try parse_query.startsQuery(p)) return p.unexpected();
        s.source = try parse_query.query(p);
    }
    s.on_conflict = try onConflict(p);
    s.returning = try parse_query.returning(p);
    return p.create(ast.Insert, s);
}

fn overriding(p: *Parser) Error!@FieldType(ast.Insert, "overriding") {
    if (!try p.acceptWord("overriding")) return .none;
    const is_user = try p.acceptWord("user");
    if (!is_user) try p.expectWord("system");
    try p.expectWord("value");
    return if (is_user) .user else .system;
}

fn onConflict(p: *Parser) Error!?ast.OnConflict {
    const pos = try p.position();
    if (!try p.acceptWords(&.{ "on", "conflict" })) return null;
    var c: ast.OnConflict = .{ .pos = pos, .target = .none, .update = null };
    if (try p.acceptWords(&.{ "on", "constraint" })) {
        c.target = .{ .constraint = try p.columnId() };
    } else if (try p.is(.left_paren)) {
        const elements = try p.parenthesized(ast.IndexElement, parse_ddl.indexElement);
        c.target = .{ .index = .{ .elements = elements, .where = try parse_query.where(p) } };
    }
    try p.expectWord("do");
    if (try p.acceptWord("nothing")) return c;
    try p.expectWords(&.{ "update", "set" });
    if (c.target == .none) {
        return p.failAt(.syntax_error, pos, "ON CONFLICT DO UPDATE requires inference specification or constraint name", .{});
    }
    const sets = try p.list(ast.Assignment, assignment);
    c.update = .{ .sets = sets, .where = try parse_query.where(p) };
    return c;
}

fn columnTarget(p: *Parser) Error!ast.ColumnTarget {
    const pos = try p.position();
    const name = try p.columnId();
    var path: std.ArrayList(ast.ColumnTarget.PathStep) = .empty;
    while (true) {
        if (try p.is(.left_bracket)) {
            try p.append(ast.ColumnTarget.PathStep, &path, .{ .subscript = try parse_expr.subscript(p) });
        } else if (try p.accept(.dot)) {
            try p.append(ast.ColumnTarget.PathStep, &path, .{ .field = try p.label() });
        } else break;
    }
    return .{ .pos = pos, .name = name, .path = path.items };
}

fn assignment(p: *Parser) Error!ast.Assignment {
    const pos = try p.position();
    const is_row = try p.is(.left_paren);
    const targets = if (is_row)
        try p.parenthesized(ast.ColumnTarget, columnTarget)
    else
        try p.dupe(ast.ColumnTarget, &.{try columnTarget(p)});
    try p.expectOperator("=");
    return .{ .pos = pos, .targets = targets, .value = try parse_expr.expression(p), .is_row = is_row };
}

fn update(p: *Parser, with: ?ast.With) Error!*const ast.Update {
    const table = try parse_query.relation(p, .target);
    try p.expectWord("set");
    const sets = try p.list(ast.Assignment, assignment);
    const from: []const ast.FromItem = if (try p.acceptWord("from")) try p.list(ast.FromItem, parse_query.fromItem) else &.{};
    const where = try parse_query.where(p);
    return p.create(ast.Update, .{
        .with = with,
        .table = table,
        .sets = sets,
        .from = from,
        .where = where,
        .returning = try parse_query.returning(p),
    });
}

fn delete(p: *Parser, with: ?ast.With) Error!*const ast.Delete {
    try p.expectWord("from");
    const table = try parse_query.relation(p, .target);
    const using: []const ast.FromItem = if (try p.acceptWord("using")) try p.list(ast.FromItem, parse_query.fromItem) else &.{};
    const where = try parse_query.where(p);
    return p.create(ast.Delete, .{
        .with = with,
        .table = table,
        .using = using,
        .where = where,
        .returning = try parse_query.returning(p),
    });
}

fn merge(p: *Parser, with: ?ast.With) Error!*const ast.Merge {
    try p.expectWord("into");
    const table = try parse_query.relation(p, .target);
    try p.expectWord("using");
    const source = try parse_query.fromItem(p);
    try p.expectWord("on");
    const condition = try parse_expr.expression(p);
    var whens: std.ArrayList(ast.MergeWhen) = .empty;
    while (try p.isWord("when")) try p.append(ast.MergeWhen, &whens, try mergeWhen(p));
    if (whens.items.len == 0) return p.unexpected();
    return p.create(ast.Merge, .{
        .with = with,
        .table = table,
        .source = source,
        .condition = condition,
        .whens = whens.items,
        .returning = try parse_query.returning(p),
    });
}

fn mergeWhen(p: *Parser) Error!ast.MergeWhen {
    const pos = (try p.take()).start;
    var when: ast.MergeWhen = .{ .pos = pos, .match = .matched, .condition = null, .action = .nothing };
    if (try p.acceptWord("not")) {
        try p.expectWord("matched");
        when.match = .not_matched_by_target;
        if (try p.acceptWords(&.{ "by", "source" })) {
            when.match = .not_matched_by_source;
        } else if (try p.acceptWord("by")) try p.expectWord("target");
    } else try p.expectWord("matched");
    if (try p.acceptWord("and")) when.condition = try parse_expr.expression(p);
    try p.expectWord("then");

    if (try p.acceptWords(&.{ "do", "nothing" })) return when;
    if (when.match == .not_matched_by_target) {
        try p.expectWord("insert");
        const columns: []const ast.ColumnTarget = if (try p.is(.left_paren)) try p.parenthesized(ast.ColumnTarget, columnTarget) else &.{};
        const override = try overriding(p);
        var values: ?[]const Expr = null;
        if (!try p.acceptWords(&.{ "default", "values" })) {
            try p.expectWord("values");
            values = try p.parenthesized(Expr, parse_expr.expression);
        }
        when.action = .{ .insert = .{ .columns = columns, .overriding = override, .values = values } };
    } else if (try p.acceptWord("delete")) {
        when.action = .delete;
    } else {
        try p.expectWords(&.{ "update", "set" });
        when.action = .{ .update = try p.list(ast.Assignment, assignment) };
    }
    return when;
}
