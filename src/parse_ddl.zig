//! The grammar of statements that define objects: CREATE, ALTER, DROP, TRUNCATE, and COMMENT.

const std = @import("std");
const ast = @import("ast.zig");
const parse_expr = @import("parse_expr.zig");
const parse_query = @import("parse_query.zig");
const parser_file = @import("parser.zig");
const Parser = parser_file.Parser;
const Error = parser_file.Error;
const Expr = ast.Expr;
const Kind = ast.Statement.Kind;
const Names = []const []const u8;

/// Null if the next statement is something else.
pub fn statement(p: *Parser) Error!?Kind {
    const First = enum { create, alter, drop, truncate, comment, refresh };
    return switch (try p.acceptOneOf(First) orelse return null) {
        .create => try create(p),
        .alter => try alter(p),
        .drop => try drop(p),
        .truncate => try truncate(p),
        .comment => try comment(p),
        .refresh => refresh: {
            try p.expectWords(&.{ "materialized", "view" });
            const concurrently = try p.acceptWord("concurrently");
            const name = try p.qualifiedName();
            break :refresh .{ .refresh_view = .{ .name = name, .concurrently = concurrently, .with_data = try withData(p) } };
        },
    };
}

fn create(p: *Parser) Error!Kind {
    const pos: u32 = @intCast(p.last_end - "create".len);
    const or_replace = try p.acceptWords(&.{ "or", "replace" });
    if (!or_replace) {
        if (try p.acceptWord("schema")) return .{ .create_schema = try createSchema(p) };
        if (try p.acceptWords(&.{ "materialized", "view" })) return createTable(p, .permanent, true);
        const unique = try p.acceptWord("unique");
        if (try p.acceptWord("index")) return .{ .create_index = try createIndex(p, pos, unique) };
        if (unique) return p.unexpected();
    }
    const persistence = try parse_query.persistence(p);
    if (!or_replace) {
        if (try p.acceptWord("table")) return createTable(p, persistence, false);
        if (try p.acceptWord("sequence")) {
            const if_not_exists = try p.ifNotExists();
            const name = try p.qualifiedName();
            return .{ .create_sequence = try p.create(ast.CreateSequence, .{
                .name = name,
                .if_not_exists = if_not_exists,
                .persistence = persistence,
                .options = try sequenceOptions(p),
            }) };
        }
    }
    const recursive = try p.acceptWord("recursive");
    if (try p.acceptWord("view")) return .{ .create_view = try createView(p, or_replace, persistence, recursive) };
    if (recursive or persistence != .permanent or (try p.peek()).kind != .keyword) return p.unexpected();
    return unsupportedObject(p, "CREATE");
}

/// For objects that PostgreSQL has and Digres does not have yet.
fn unsupportedObject(p: *Parser, comptime verb: []const u8) Error {
    const Object = enum {
        access,
        aggregate,
        cast,
        collation,
        constraint,
        conversion,
        database,
        default,
        domain,
        event,
        extension,
        foreign,
        function,
        group,
        language,
        large,
        operator,
        policy,
        procedure,
        publication,
        role,
        routine,
        rule,
        server,
        statistics,
        subscription,
        system,
        tablespace,
        text,
        transform,
        trigger,
        trusted,
        type,
        user,
    };
    const token = try p.peek();
    const object = std.meta.stringToEnum(Object, token.text) orelse return p.unexpected();
    var buffer: [32]u8 = undefined;
    return p.failAt(.feature_not_supported, token.start, verb ++ " {s} is not supported", .{std.ascii.upperString(&buffer, @tagName(object))});
}

// Tables

fn createTable(p: *Parser, persistence: ast.Persistence, is_view: bool) Error!Kind {
    const if_not_exists = try p.ifNotExists();
    var t: ast.CreateTable = .{ .name = try p.qualifiedName(), .if_not_exists = if_not_exists, .persistence = persistence };

    // `(a, b)` before AS names the columns; anything longer defines them.
    var names: Names = &.{};
    var has_definitions = false;
    if (!is_view and try p.acceptWords(&.{ "partition", "of" })) {
        const parent = try p.qualifiedName();
        if (try p.is(.left_paren)) try tableElements(p, &t, false);
        t.partition_of = .{ .parent = parent, .bound = try partitionBound(p) };
        has_definitions = true;
    } else if (!is_view and try p.isWord("of")) {
        return p.unsupported("a table of a composite type");
    } else if (try p.is(.left_paren)) {
        const after = (try p.peekAt(2)).kind;
        if (is_view or (after == .comma or after == .right_paren) and Parser.isColumnId(try p.peekAt(1))) {
            names = try p.optionalColumns();
        } else {
            try tableElements(p, &t, true);
            has_definitions = true;
            if (try p.acceptWord("inherits")) t.inherits = try p.parenthesized(ast.Name, Parser.qualifiedName);
        }
    }
    if (has_definitions and try p.acceptWords(&.{ "partition", "by" })) {
        const strategy = try p.columnId();
        t.partition_by = .{ .strategy = strategy, .elements = try p.parenthesized(ast.IndexElement, indexElement) };
    }
    try accessMethod(p);
    t.options = try storageOptions(p);
    if (!is_view and try p.acceptWords(&.{ "on", "commit" })) {
        t.on_commit = if (try p.acceptWord("drop")) .drop else if (try p.acceptWords(&.{ "delete", "rows" })) .delete else preserve: {
            try p.expectWords(&.{ "preserve", "rows" });
            break :preserve .preserve;
        };
        if (persistence != .temporary) {
            return p.failAt(.invalid_table_definition, t.name.pos, "ON COMMIT can only be used on temporary tables", .{});
        }
    }
    if (try p.isWord("tablespace")) return p.unsupported("TABLESPACE");
    if (has_definitions) return .{ .create_table = try p.create(ast.CreateTable, t) };

    try p.expectWord("as");
    const start = try p.position();
    const query = try parser_file.statement(p);
    if (query.kind != .select and query.kind != .execute) {
        return p.failAt(.syntax_error, start, "CREATE TABLE AS requires a query", .{});
    }
    return .{ .create_table_as = try p.create(ast.CreateTableAs, .{
        .name = t.name,
        .if_not_exists = if_not_exists,
        .persistence = persistence,
        .is_materialized_view = is_view,
        .columns = names,
        .options = t.options,
        .query = try p.create(ast.Statement, query),
        .with_data = try withData(p),
    }) };
}

fn withData(p: *Parser) Error!bool {
    if (try p.acceptWords(&.{ "with", "no", "data" })) return false;
    _ = try p.acceptWords(&.{ "with", "data" });
    return true;
}

fn accessMethod(p: *Parser) Error!void {
    if (!try p.acceptWord("using")) return;
    const pos = try p.position();
    const method = try p.columnId();
    if (!std.mem.eql(u8, method, "heap")) return p.failAt(.undefined_object, pos, "access method \"{s}\" does not exist", .{method});
}

fn storageOptions(p: *Parser) Error![]const ast.Option {
    return if (try p.acceptWord("with")) p.parenthesized(ast.Option, option) else &.{};
}

/// The parts of a table in parentheses. In a partition, columns have no types.
fn tableElements(p: *Parser, t: *ast.CreateTable, has_types: bool) Error!void {
    var columns: std.ArrayList(ast.ColumnDefinition) = .empty;
    var constraints: std.ArrayList(ast.Constraint) = .empty;
    var likes: std.ArrayList(ast.CreateTable.Like) = .empty;
    try p.expect(.left_paren);
    if (!try p.is(.right_paren)) while (true) {
        if (has_types and try p.acceptWord("like")) {
            try p.append(ast.CreateTable.Like, &likes, try likeClause(p));
        } else if (try startsTableConstraint(p)) {
            try p.append(ast.Constraint, &constraints, try tableConstraint(p));
        } else {
            try p.append(ast.ColumnDefinition, &columns, try columnDefinition(p, has_types));
        }
        if (!try p.accept(.comma)) break;
    };
    try p.expect(.right_paren);
    t.columns = columns.items;
    t.constraints = constraints.items;
    t.likes = likes.items;
}

fn likeClause(p: *Parser) Error!ast.CreateTable.Like {
    const name = try p.qualifiedName();
    var including: std.ArrayList([]const u8) = .empty;
    var excluding: std.ArrayList([]const u8) = .empty;
    while (true) {
        const items = if (try p.acceptWord("including")) &including else if (try p.acceptWord("excluding")) &excluding else break;
        try p.append([]const u8, items, try p.label());
    }
    return .{ .name = name, .including = including.items, .excluding = excluding.items };
}

fn startsTableConstraint(p: *Parser) Error!bool {
    const First = enum { constraint, check, unique, primary, foreign, not };
    const token = try p.peek();
    if (token.kind != .keyword) return false;
    if (std.meta.stringToEnum(First, token.text) != null) return true;
    const next = try p.peekAt(1);
    return token.isKeyword("exclude") and (next.kind == .left_paren or next.isKeyword("using"));
}

fn columnDefinition(p: *Parser, has_type: bool) Error!ast.ColumnDefinition {
    const pos = try p.position();
    var column: ast.ColumnDefinition = .{ .pos = pos, .name = try p.columnId(), .type = null };
    if (has_type) column.type = try parse_expr.typeName(p) else _ = try p.acceptWords(&.{ "with", "options" });
    if (try p.isWord("storage") or try p.isWord("compression")) return p.unsupported("STORAGE or COMPRESSION in a column definition");

    var constraints: std.ArrayList(ast.Constraint) = .empty;
    while (true) {
        if (try p.acceptWord("collate")) {
            if (column.collation != null) return p.failAt(.syntax_error, pos, "multiple COLLATE clauses not allowed", .{});
            column.collation = try p.qualifiedName();
            continue;
        }
        const start = try p.position();
        const name = if (try p.acceptWord("constraint")) try p.columnId() else null;
        if (name == null and constraints.items.len > 0) {
            if (try constraintAttribute(p, &constraints.items[constraints.items.len - 1])) continue;
        }
        const kind = try columnConstraint(p) orelse {
            if (name != null) return p.unexpected();
            break;
        };
        try p.append(ast.Constraint, &constraints, .{ .pos = start, .name = name, .kind = kind });
    }
    column.constraints = constraints.items;
    return column;
}

fn columnConstraint(p: *Parser) Error!?ast.Constraint.Kind {
    if (try p.acceptWords(&.{ "not", "null" })) return .{ .not_null = null };
    if (try p.acceptWord("null")) return .null;
    if (try p.acceptWord("default")) return .{ .default = try parse_expr.restrictedExpression(p) };
    if (try p.acceptWord("check")) return .{ .check = try parenthesizedExpression(p) };
    if (try p.acceptWord("unique")) {
        const distinct = try nullsNotDistinct(p);
        try refuseIndexOptions(p);
        return .{ .unique = .{ .nulls_not_distinct = distinct } };
    }
    if (try p.acceptWords(&.{ "primary", "key" })) {
        try refuseIndexOptions(p);
        return .{ .primary_key = .{} };
    }
    if (try p.isWord("references")) return .{ .foreign_key = try references(p, &.{}) };
    if (!try p.acceptWord("generated")) return null;

    const always = try p.acceptWord("always");
    if (!always) try p.expectWords(&.{ "by", "default" });
    try p.expectWord("as");
    if (try p.acceptWord("identity")) return .{ .identity = .{ .always = always, .options = try identityOptions(p) } };
    if (!always) return p.unexpected();
    const e = try parenthesizedExpression(p);
    const stored = try p.acceptWord("stored");
    if (!stored) _ = try p.acceptWord("virtual");
    return .{ .generated = .{ .expr = e, .stored = stored } };
}

fn identityOptions(p: *Parser) Error![]const ast.SequenceOption {
    if (!try p.accept(.left_paren)) return &.{};
    const options = try sequenceOptions(p);
    try p.expect(.right_paren);
    return options;
}

fn parenthesizedExpression(p: *Parser) Error!Expr {
    try p.expect(.left_paren);
    const e = try parse_expr.expression(p);
    try p.expect(.right_paren);
    return e;
}

fn nullsNotDistinct(p: *Parser) Error!bool {
    if (try p.acceptWords(&.{ "nulls", "not", "distinct" })) return true;
    _ = try p.acceptWords(&.{ "nulls", "distinct" });
    return false;
}

fn refuseIndexOptions(p: *Parser) Error!void {
    if (try p.isWord("with")) return p.unsupported("WITH in a constraint");
    if (try p.areWords(&.{ "using", "index", "tablespace" })) return p.unsupported("TABLESPACE");
}

/// Takes what may follow a constraint: DEFERRABLE, INITIALLY DEFERRED, NOT VALID, and so on.
fn constraintAttribute(p: *Parser, c: *ast.Constraint) Error!bool {
    const pos = try p.position();
    if (try p.acceptWords(&.{ "no", "inherit" })) {
        c.no_inherit = true;
        return true;
    }
    if (try p.acceptWords(&.{ "not", "valid" })) {
        c.not_valid = true;
        return true;
    }
    if (try p.acceptWords(&.{ "initially", "immediate" }) or try p.acceptWords(&.{ "not", "deferrable" })) return true;
    if (try p.acceptWord("deferrable")) {
        c.deferrable = true;
    } else if (try p.acceptWords(&.{ "initially", "deferred" })) {
        c.deferrable = true;
        c.initially_deferred = true;
    } else return false;
    switch (c.kind) {
        .unique, .primary_key, .foreign_key, .exclusion => return true,
        else => return p.failAt(.syntax_error, pos, "misplaced DEFERRABLE clause", .{}),
    }
}

fn tableConstraint(p: *Parser) Error!ast.Constraint {
    const pos = try p.position();
    const name = if (try p.acceptWord("constraint")) try p.columnId() else null;
    var c: ast.Constraint = .{ .pos = pos, .name = name, .kind = undefined };
    c.kind = if (try p.acceptWord("check"))
        .{ .check = try parenthesizedExpression(p) }
    else if (try p.acceptWord("unique"))
        .{ .unique = try key(p, try nullsNotDistinct(p)) }
    else if (try p.acceptWords(&.{ "primary", "key" }))
        .{ .primary_key = try key(p, false) }
    else if (try p.acceptWords(&.{ "foreign", "key" }))
        .{ .foreign_key = try references(p, try p.parenthesized([]const u8, Parser.columnId)) }
    else if (try p.acceptWords(&.{ "not", "null" }))
        .{ .not_null = try p.columnId() }
    else exclusion: {
        try p.expectWord("exclude");
        const method = if (try p.acceptWord("using")) try p.columnId() else "btree";
        const elements = try p.parenthesized(ast.Constraint.Exclusion, exclusion);
        try refuseIndexOptions(p);
        const where = if (try p.acceptWord("where")) try parenthesizedExpression(p) else null;
        break :exclusion .{ .exclusion = .{ .method = method, .elements = elements, .where = where } };
    };
    while (try constraintAttribute(p, &c)) {}
    return c;
}

fn exclusion(p: *Parser) Error!ast.Constraint.Exclusion {
    const element = try indexElement(p);
    try p.expectWord("with");
    return .{ .element = element, .operator = try parse_expr.anyOperator(p) };
}

fn key(p: *Parser, nulls_not_distinct: bool) Error!ast.Constraint.Key {
    if (try p.acceptWords(&.{ "using", "index" })) return .{ .index = try p.columnId() };
    const columns = try p.parenthesized([]const u8, Parser.columnId);
    const include: Names = if (try p.acceptWord("include")) try p.parenthesized([]const u8, Parser.columnId) else &.{};
    try refuseIndexOptions(p);
    return .{ .columns = columns, .include = include, .nulls_not_distinct = nulls_not_distinct };
}

fn references(p: *Parser, columns: Names) Error!ast.Constraint.ForeignKey {
    try p.expectWord("references");
    const table = try p.qualifiedName();
    var f: ast.Constraint.ForeignKey = .{ .columns = columns, .table = table, .table_columns = try p.optionalColumns() };
    if (try p.acceptWord("match")) f.match = try p.expectOneOf(@TypeOf(f.match));
    while (true) {
        if (try p.acceptWords(&.{ "on", "delete" })) {
            f.on_delete = try referenceAction(p);
        } else if (try p.acceptWords(&.{ "on", "update" })) {
            f.on_update = try referenceAction(p);
        } else return f;
    }
}

fn referenceAction(p: *Parser) Error!ast.Constraint.ForeignKey.Action {
    if (try p.acceptWord("cascade")) return .{ .kind = .cascade };
    if (try p.acceptWord("restrict")) return .{ .kind = .restrict };
    if (try p.acceptWords(&.{ "no", "action" })) return .{};
    try p.expectWord("set");
    const is_null = try p.acceptWord("null");
    if (!is_null) try p.expectWord("default");
    return .{ .kind = if (is_null) .set_null else .set_default, .columns = try p.optionalColumns() };
}

fn partitionBound(p: *Parser) Error!ast.PartitionBound {
    if (try p.acceptWord("default")) return .default;
    try p.expectWords(&.{ "for", "values" });
    if (try p.acceptWord("in")) return .{ .in = try p.parenthesized(Expr, parse_expr.expression) };
    if (try p.acceptWord("from")) {
        const from = try p.parenthesized(Expr, parse_expr.expression);
        try p.expectWord("to");
        return .{ .range = .{ .from = from, .to = try p.parenthesized(Expr, parse_expr.expression) } };
    }
    try p.expectWord("with");
    try p.expect(.left_paren);
    try expectName(p, "modulus");
    const modulus = try p.smallInteger(u32);
    try p.expect(.comma);
    try expectName(p, "remainder");
    const remainder = try p.smallInteger(u32);
    try p.expect(.right_paren);
    return .{ .hash = .{ .modulus = modulus, .remainder = remainder } };
}

/// Takes a word that is no keyword.
fn expectName(p: *Parser, name: []const u8) Error!void {
    const token = try p.peek();
    if (token.kind != .name or !std.mem.eql(u8, token.text, name)) return p.unexpected();
    _ = try p.take();
}

// Options

/// `name`, `name = value`, or `name.name = value`
fn option(p: *Parser) Error!ast.Option {
    const pos = try p.position();
    var name = try p.label();
    while (try p.accept(.dot)) name = try p.concat(&.{ name, ".", try p.label() });
    return .{ .pos = pos, .name = name, .value = if (try p.acceptOperator("=")) try optionValue(p) else null };
}

/// A string, a number, or a word such as `on`.
pub fn optionValue(p: *Parser) Error![]const u8 {
    const token = try p.peek();
    switch (token.kind) {
        .string => return p.string(),
        .name, .keyword => return p.label(),
        else => {},
    }
    const negative = try p.acceptOperator("-");
    if (!negative) _ = try p.acceptOperator("+");
    if (!try p.is(.integer) and !try p.is(.decimal)) return p.unexpected();
    const digits = (try p.take()).text;
    return if (negative) p.concat(&.{ "-", digits }) else digits;
}

fn sequenceOptions(p: *Parser) Error![]const ast.SequenceOption {
    var options: std.ArrayList(ast.SequenceOption) = .empty;
    while (try sequenceOption(p)) |o| try p.append(ast.SequenceOption, &options, o);
    return options.items;
}

fn sequenceOption(p: *Parser) Error!?ast.SequenceOption {
    if (try p.acceptWords(&.{ "no", "minvalue" })) return .{ .min_value = null };
    if (try p.acceptWords(&.{ "no", "maxvalue" })) return .{ .max_value = null };
    if (try p.acceptWords(&.{ "no", "cycle" })) return .{ .cycle = false };
    const First = enum { as, increment, minvalue, maxvalue, start, restart, cache, cycle, owned };
    switch (try p.acceptOneOf(First) orelse return null) {
        .as => return .{ .type = try parse_expr.typeName(p) },
        .increment => {
            _ = try p.acceptWord("by");
            return .{ .increment = try p.signedInteger() };
        },
        .minvalue => return .{ .min_value = try p.signedInteger() },
        .maxvalue => return .{ .max_value = try p.signedInteger() },
        .start => {
            _ = try p.acceptWord("with");
            return .{ .start = try p.signedInteger() };
        },
        .restart => {
            const has_value = try p.acceptWord("with") or try p.is(.integer) or try p.is(.operator);
            return .{ .restart = if (has_value) try p.signedInteger() else null };
        },
        .cache => return .{ .cache = try p.signedInteger() },
        .cycle => return .{ .cycle = true },
        .owned => {
            try p.expectWord("by");
            return .{ .owned_by = if (try p.acceptWord("none")) null else try p.qualifiedName() };
        },
    }
}

// Indexes, schemas, views

fn createIndex(p: *Parser, pos: u32, unique: bool) Error!*const ast.CreateIndex {
    var s: ast.CreateIndex = .{ .pos = pos, .name = null, .table = undefined, .unique = unique, .elements = &.{} };
    s.concurrently = try p.acceptWord("concurrently");
    s.if_not_exists = try p.ifNotExists();
    if (s.if_not_exists or !try p.isWord("on")) s.name = try p.columnId();
    try p.expectWord("on");
    s.only = try p.acceptWord("only");
    s.table = try p.qualifiedName();
    if (try p.acceptWord("using")) s.method = try p.columnId();
    s.elements = try p.parenthesized(ast.IndexElement, indexElement);
    if (try p.acceptWord("include")) s.include = try p.parenthesized([]const u8, Parser.columnId);
    s.nulls_not_distinct = try nullsNotDistinct(p);
    s.options = try storageOptions(p);
    if (try p.isWord("tablespace")) return p.unsupported("TABLESPACE");
    if (try p.acceptWord("where")) s.where = try parse_expr.expression(p);
    return p.create(ast.CreateIndex, s);
}

/// A column, a call, or an expression in parentheses, and how to order it.
pub fn indexElement(p: *Parser) Error!ast.IndexElement {
    const has_paren = try p.is(.left_paren);
    const pos = try p.position();
    var element: ast.IndexElement = .{ .expr = try parse_expr.primary(p) };
    switch (element.expr.node) {
        .call, .special => {},
        .column => |name| if (!has_paren and name.parts.len > 1) {
            return p.failAt(.syntax_error, pos, "an index column has no table name", .{});
        },
        else => if (!has_paren) return p.failAt(.syntax_error, pos, "an index expression must be in parentheses", .{}),
    }
    if (try p.acceptWord("collate")) element.collation = try p.qualifiedName();
    const is_nulls = try p.isWord("nulls") and (try p.isWordAt(1, "first") or try p.isWordAt(1, "last"));
    if (!is_nulls and Parser.isColumnId(try p.peek())) element.operator_class = try p.qualifiedName();
    element.descending = try p.acceptWord("desc");
    if (!element.descending) _ = try p.acceptWord("asc");
    element.nulls = try parse_query.nullsOrder(p);
    return element;
}

fn createSchema(p: *Parser) Error!*const ast.CreateSchema {
    var s: ast.CreateSchema = .{ .name = null, .if_not_exists = try p.ifNotExists() };
    if (!try p.isWord("authorization")) s.name = try p.columnId();
    if (try p.acceptWord("authorization")) s.owner = try p.roleName();
    var elements: std.ArrayList(ast.Statement) = .empty;
    while (try p.isWord("create")) {
        const start = try p.position();
        const element = try parser_file.statement(p);
        switch (element.kind) {
            .create_table, .create_index, .create_view, .create_sequence => {},
            else => return p.failAt(.syntax_error, start, "CREATE SCHEMA cannot contain this statement", .{}),
        }
        try p.append(ast.Statement, &elements, element);
    }
    if (s.if_not_exists and elements.items.len > 0) {
        return p.failAt(.feature_not_supported, elements.items[0].pos, "CREATE SCHEMA IF NOT EXISTS cannot include schema elements", .{});
    }
    s.elements = elements.items;
    return p.create(ast.CreateSchema, s);
}

fn createView(p: *Parser, or_replace: bool, persistence: ast.Persistence, recursive: bool) Error!*const ast.CreateView {
    const name = try p.qualifiedName();
    const columns = if (recursive) try p.parenthesized([]const u8, Parser.columnId) else try p.optionalColumns();
    const options = try storageOptions(p);
    try p.expectWord("as");
    const start = try p.position();
    if (!try parse_query.startsQuery(p)) return p.unexpected();
    const query = try parse_query.query(p);
    const source = p.lexer.source[start..p.last_end];
    var check: @FieldType(ast.CreateView, "check_option") = .none;
    if (try p.acceptWord("with")) {
        check = if (try p.acceptWord("local")) .local else .cascaded;
        if (check == .cascaded) _ = try p.acceptWord("cascaded");
        try p.expectWords(&.{ "check", "option" });
    }
    return p.create(ast.CreateView, .{
        .name = name,
        .or_replace = or_replace,
        .persistence = persistence,
        .recursive = recursive,
        .columns = columns,
        .options = options,
        .query = query,
        .source = source,
        .check_option = check,
    });
}

// DROP, TRUNCATE, COMMENT

fn objectKind(p: *Parser) Error!?ast.ObjectKind {
    if (try p.acceptWords(&.{ "materialized", "view" })) return .materialized_view;
    if (try p.acceptWord("user")) return .role;
    return p.acceptOneOf(ast.ObjectKind);
}

fn drop(p: *Parser) Error!Kind {
    const kind = try objectKind(p) orelse return unsupportedObject(p, "DROP");
    if (kind == .column or kind == .constraint) return p.unexpected();
    const concurrently = kind == .index and try p.acceptWord("concurrently");
    const if_exists = try p.ifExists();
    var objects: std.ArrayList(ast.Drop.Object) = .empty;
    while (true) {
        var object: ast.Drop.Object = .{ .name = try p.qualifiedName() };
        switch (kind) {
            .function, .procedure, .routine => if (try p.accept(.left_paren)) {
                object.arguments = if (try p.is(.right_paren)) &.{} else try p.list(ast.TypeName, parse_expr.typeName);
                try p.expect(.right_paren);
            },
            .trigger, .policy => {
                try p.expectWord("on");
                object.on = try p.qualifiedName();
            },
            else => {},
        }
        try p.append(ast.Drop.Object, &objects, object);
        if (!try p.accept(.comma)) break;
    }
    return .{ .drop = try p.create(ast.Drop, .{
        .kind = kind,
        .objects = objects.items,
        .if_exists = if_exists,
        .concurrently = concurrently,
        .behavior = try p.behavior(),
    }) };
}

pub fn tableTarget(p: *Parser) Error!ast.TableTarget {
    const only = try p.acceptWord("only");
    const has_paren = only and try p.accept(.left_paren);
    const name = try p.qualifiedName();
    if (has_paren) try p.expect(.right_paren);
    if (!only) _ = try p.acceptOperator("*");
    return .{ .name = name, .only = only };
}

fn truncate(p: *Parser) Error!Kind {
    _ = try p.acceptWord("table");
    const tables = try p.list(ast.TableTarget, tableTarget);
    const restart = try p.acceptWords(&.{ "restart", "identity" });
    if (!restart) _ = try p.acceptWords(&.{ "continue", "identity" });
    return .{ .truncate = try p.create(ast.Truncate, .{
        .tables = tables,
        .restart_identity = restart,
        .behavior = try p.behavior(),
    }) };
}

fn comment(p: *Parser) Error!Kind {
    try p.expectWord("on");
    const kind = try objectKind(p) orelse return unsupportedObject(p, "COMMENT ON");
    switch (kind) {
        .function, .procedure, .routine, .trigger, .policy, .constraint => return p.unsupported("COMMENT on this kind of object"),
        else => {},
    }
    const name = try p.qualifiedName();
    try p.expectWord("is");
    return .{ .comment = .{ .kind = kind, .name = name, .text = if (try p.acceptWord("null")) null else try p.string() } };
}

// ALTER

fn alter(p: *Parser) Error!Kind {
    const kind = try objectKind(p) orelse return unsupportedObject(p, "ALTER");
    switch (kind) {
        .table, .index, .view, .materialized_view, .sequence, .schema => {},
        .column, .constraint => return p.unexpected(),
        else => return p.unsupported("ALTER for this kind of object"),
    }
    const if_exists = kind != .schema and try p.ifExists();
    const only = kind == .table and try p.acceptWord("only");
    const name = try p.qualifiedName();
    if (kind == .table) _ = try p.acceptOperator("*");
    if (kind == .sequence) {
        const options = try sequenceOptions(p);
        if (options.len > 0) return .{ .alter_sequence = .{ .name = name, .if_exists = if_exists, .options = options } };
    }
    const actions = if (kind == .table) try p.list(Action, tableAction) else try p.dupe(Action, &.{try tableAction(p)});
    if (actions.len > 1) for (actions) |action| switch (action) {
        // These have the statement for themselves in PostgreSQL.
        .rename, .rename_column, .rename_constraint, .set_schema, .attach_partition, .detach_partition => {
            return p.failAt(.syntax_error, name.pos, "this ALTER TABLE action cannot be combined with others", .{});
        },
        else => {},
    };
    return .{ .alter_table = try p.create(ast.AlterTable, .{
        .kind = kind,
        .name = name,
        .if_exists = if_exists,
        .only = only,
        .actions = actions,
    }) };
}

const Action = ast.AlterTable.Action;

fn tableAction(p: *Parser) Error!Action {
    const First = enum { add, drop, alter, rename, set, reset, owner, validate, enable, disable, force, no, replica, attach, detach, inherit };
    switch (try p.expectOneOf(First)) {
        .add => {
            if (try startsTableConstraint(p)) return .{ .add_constraint = try tableConstraint(p) };
            _ = try p.acceptWord("column");
            const if_not_exists = try p.ifNotExists();
            return .{ .add_column = .{ .column = try columnDefinition(p, true), .if_not_exists = if_not_exists } };
        },
        .drop => {
            const is_constraint = try p.acceptWord("constraint");
            if (!is_constraint) _ = try p.acceptWord("column");
            const if_exists = try p.ifExists();
            const pos = try p.position();
            const name = try p.columnId();
            const behavior = try p.behavior();
            if (is_constraint) return .{ .drop_constraint = .{ .pos = pos, .name = name, .if_exists = if_exists, .behavior = behavior } };
            return .{ .drop_column = .{ .pos = pos, .name = name, .if_exists = if_exists, .behavior = behavior } };
        },
        .alter => {
            _ = try p.acceptWord("column");
            return columnAction(p);
        },
        .rename => {
            const pos = try p.position();
            if (try p.acceptWord("to")) return .{ .rename = try p.columnId() };
            const is_constraint = try p.acceptWord("constraint");
            if (!is_constraint) _ = try p.acceptWord("column");
            const from = try p.columnId();
            try p.expectWord("to");
            const to = try p.columnId();
            if (is_constraint) return .{ .rename_constraint = .{ .pos = pos, .from = from, .to = to } };
            return .{ .rename_column = .{ .pos = pos, .from = from, .to = to } };
        },
        .set => {
            if (try p.acceptWord("schema")) return .{ .set_schema = try p.columnId() };
            if (try p.acceptWord("logged")) return .{ .set_logged = true };
            if (try p.acceptWord("unlogged")) return .{ .set_logged = false };
            if (try p.isWord("tablespace")) return p.unsupported("TABLESPACE");
            return .{ .set_options = try p.parenthesized(ast.Option, option) };
        },
        .reset => return .{ .reset_options = try p.parenthesized(ast.Option, option) },
        .owner => {
            try p.expectWord("to");
            return .{ .set_owner = try p.roleName() };
        },
        .validate => {
            try p.expectWord("constraint");
            return .{ .validate_constraint = try p.columnId() };
        },
        .enable, .disable => |word| {
            // `take` moved past the word, so `word` tells which one it was.
            if (try p.acceptWords(&.{ "row", "level", "security" })) {
                return .{ .row_security = if (word == .enable) .enable else .disable };
            }
            try p.expectWord("trigger");
            const name = if (try p.isWord("all") or try p.isWord("user")) try p.label() else try p.columnId();
            return .{ .enable_trigger = .{ .name = name, .enable = word == .enable } };
        },
        .force => {
            try p.expectWords(&.{ "row", "level", "security" });
            return .{ .row_security = .force };
        },
        .no => {
            if (try p.acceptWord("inherit")) return .{ .no_inherit = try p.qualifiedName() };
            try p.expectWords(&.{ "force", "row", "level", "security" });
            return .{ .row_security = .no_force };
        },
        .replica => {
            try p.expectWord("identity");
            const ReplicaKind = enum { default, full, nothing, using };
            return .{ .replica_identity = switch (try p.expectOneOf(ReplicaKind)) {
                .default => .{ .kind = .default, .index = null },
                .full => .{ .kind = .full, .index = null },
                .nothing => .{ .kind = .nothing, .index = null },
                .using => using: {
                    try p.expectWord("index");
                    break :using .{ .kind = .index, .index = try p.columnId() };
                },
            } };
        },
        .attach => {
            try p.expectWord("partition");
            const name = try p.qualifiedName();
            return .{ .attach_partition = .{ .name = name, .bound = try partitionBound(p) } };
        },
        .detach => {
            try p.expectWord("partition");
            const name = try p.qualifiedName();
            return .{ .detach_partition = .{ .name = name, .concurrently = try p.acceptWord("concurrently") } };
        },
        .inherit => return .{ .inherit = try p.qualifiedName() },
    }
}

fn columnAction(p: *Parser) Error!Action {
    const pos = try p.position();
    const column = try p.columnId();
    const First = enum { type, set, drop, add };
    switch (try p.expectOneOf(First)) {
        .type => return setType(p, pos, column),
        .set => {
            if (try p.acceptWords(&.{ "data", "type" })) return setType(p, pos, column);
            if (try p.acceptWord("default")) return .{ .set_default = .{ .pos = pos, .column = column, .expr = try parse_expr.expression(p) } };
            if (try p.acceptWords(&.{ "not", "null" })) return .{ .set_not_null = .{ .pos = pos, .column = column, .value = true } };
            if (try p.acceptWord("statistics")) {
                return .{ .set_statistics = .{ .pos = pos, .column = column, .target = try p.smallInteger(i32) } };
            }
            try p.expectWord("storage");
            return .{ .set_storage = .{ .pos = pos, .column = column, .storage = try p.label() } };
        },
        .drop => {
            if (try p.acceptWord("default")) return .{ .set_default = .{ .pos = pos, .column = column, .expr = null } };
            if (try p.acceptWords(&.{ "not", "null" })) return .{ .set_not_null = .{ .pos = pos, .column = column, .value = false } };
            if (try p.acceptWord("expression")) {
                return .{ .drop_expression = .{ .pos = pos, .column = column, .if_exists = try p.ifExists() } };
            }
            try p.expectWord("identity");
            return .{ .drop_identity = .{ .pos = pos, .column = column, .if_exists = try p.ifExists() } };
        },
        .add => {
            try p.expectWord("generated");
            const always = try p.acceptWord("always");
            if (!always) try p.expectWords(&.{ "by", "default" });
            try p.expectWords(&.{ "as", "identity" });
            return .{ .add_identity = .{ .pos = pos, .column = column, .always = always, .options = try identityOptions(p) } };
        },
    }
}

fn setType(p: *Parser, pos: u32, column: []const u8) Error!Action {
    const type_name = try parse_expr.typeName(p);
    const collation = if (try p.acceptWord("collate")) try p.qualifiedName() else null;
    const using = if (try p.acceptWord("using")) try parse_expr.expression(p) else null;
    return .{ .set_type = .{ .pos = pos, .column = column, .type = type_name, .collation = collation, .using = using } };
}
