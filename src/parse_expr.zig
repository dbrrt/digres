//! The grammar of expressions and type names.

const std = @import("std");
const ast = @import("ast.zig");
const keywords = @import("keywords.zig");
const parse_query = @import("parse_query.zig");
const Parser = @import("parser.zig").Parser;
const Error = @import("parser.zig").Error;
const Token = @import("lexer.zig").Token;
const Expr = ast.Expr;

/// From weakest to strongest, as in PostgreSQL.
const Level = enum(u8) {
    @"or" = 1,
    @"and",
    not,
    is,
    comparison,
    /// BETWEEN, IN, LIKE, ILIKE, SIMILAR
    range,
    /// All operators without a level of their own
    operator,
    additive,
    multiplicative,
    power,
    at,
    collate,
    sign,
    cast,

    fn next(level: Level) Level {
        return @enumFromInt(@intFromEnum(level) + 1);
    }

    fn below(a: Level, b: Level) bool {
        return @intFromEnum(a) < @intFromEnum(b);
    }
};

const Mode = enum {
    full,
    /// Without the words that could also follow the expression, as in column defaults.
    restricted,
};

pub fn expression(p: *Parser) Error!Expr {
    return climb(p, .@"or", .full);
}

pub fn restrictedExpression(p: *Parser) Error!Expr {
    return climb(p, .is, .restricted);
}

pub fn expressions(p: *Parser) Error![]const Expr {
    return p.list(Expr, expression);
}

pub fn expressionPointer(p: *Parser) Error!*const Expr {
    return p.create(Expr, try expression(p));
}

fn climb(p: *Parser, min: Level, mode: Mode) Error!Expr {
    try p.checkStack();
    var left = try prefix(p, mode);
    while (try suffix(p, left, min, mode)) |longer| left = longer;
    return left;
}

fn pointer(p: *Parser, min: Level, mode: Mode) Error!*const Expr {
    return p.create(Expr, try climb(p, min, mode));
}

fn prefix(p: *Parser, mode: Mode) Error!Expr {
    const token = try p.peek();
    if (mode == .full and token.isKeyword("not")) {
        _ = try p.take();
        return p.expr(token.start, .{ .not = try pointer(p, .not, mode) });
    }
    if (token.kind == .operator and !token.isOperator("*")) {
        const is_sign = token.isOperator("-") or token.isOperator("+");
        _ = try p.take();
        const operand = try climb(p, if (is_sign) .sign else .additive, mode);
        if (token.isOperator("-")) switch (operand.node) {
            .integer, .decimal => |text| if (text[0] != '-') {
                const negative = try p.concat(&.{ "-", text });
                return p.expr(token.start, if (operand.node == .integer) .{ .integer = negative } else .{ .decimal = negative });
            },
            else => {},
        };
        return p.expr(token.start, .{ .unary = .{
            .operator = .{ .pos = token.start, .name = token.text },
            .operand = try p.create(Expr, operand),
        } });
    }
    if (token.isKeyword("operator") and (try p.peekAt(1)).kind == .left_paren) {
        const operator = try qualifiedOperator(p);
        return p.expr(token.start, .{ .unary = .{ .operator = operator, .operand = try pointer(p, .additive, mode) } });
    }
    return primary(p);
}

/// Extends `left` by the operator that follows, or returns null if that binds weaker than `min`.
fn suffix(p: *Parser, left: Expr, min: Level, mode: Mode) Error!?Expr {
    const token = try p.peek();
    switch (token.kind) {
        .typecast => {
            _ = try p.take();
            const type_name = try typeName(p);
            return try p.expr(token.start, .{ .cast = .{ .operand = try p.create(Expr, left), .type = type_name } });
        },
        .operator => {
            const level = operatorLevel(token.text);
            if (level.below(min)) return null;
            _ = try p.take();
            return try operatorSuffix(p, left, .{ .pos = token.start, .name = token.text }, level, mode);
        },
        .keyword => {},
        else => return null,
    }

    if (token.isKeyword("operator") and (try p.peekAt(1)).kind == .left_paren) {
        if (Level.operator.below(min)) return null;
        return try operatorSuffix(p, left, try qualifiedOperator(p), .operator, mode);
    }
    if (token.isKeyword("is")) {
        if (Level.is.below(min)) return null;
        if (mode == .restricted) {
            const at: usize = if (try p.isWordAt(1, "not")) 2 else 1;
            if (!try p.isWordAt(at, "distinct")) return null;
        }
        return try isSuffix(p, left, mode);
    }
    if (mode == .restricted) return null;

    if (token.isKeyword("and") or token.isKeyword("or")) {
        const is_and = token.isKeyword("and");
        const level: Level = if (is_and) .@"and" else .@"or";
        if (level.below(min)) return null;
        var operands: std.ArrayList(Expr) = .empty;
        try p.append(Expr, &operands, left);
        while (try p.acceptWord(token.text)) try p.append(Expr, &operands, try climb(p, level.next(), mode));
        return try p.expr(token.start, .{ .logical = .{
            .operator = if (is_and) .@"and" else .@"or",
            .operands = operands.items,
        } });
    }
    if (token.isKeyword("isnull") or token.isKeyword("notnull")) {
        if (Level.is.below(min)) return null;
        _ = try p.take();
        return try p.expr(token.start, .{ .is = .{
            .operand = try p.create(Expr, left),
            .what = .null,
            .negated = token.isKeyword("notnull"),
        } });
    }
    if (token.isKeyword("at")) {
        if (Level.at.below(min)) return null;
        _ = try p.take();
        const operand: ast.Argument = .{ .value = left };
        if (try p.acceptWord("local")) return try systemCall(p, token.start, "timezone", &.{operand});
        try p.expectWords(&.{ "time", "zone" });
        const zone = try climb(p, .collate, mode);
        return try systemCall(p, token.start, "timezone", &.{ .{ .value = zone }, operand });
    }
    if (token.isKeyword("collate")) {
        if (Level.collate.below(min)) return null;
        _ = try p.take();
        const name = try p.qualifiedName();
        return try p.expr(token.start, .{ .collate = .{ .operand = try p.create(Expr, left), .name = name } });
    }

    const negated = token.isKeyword("not");
    const word = if (negated) try p.peekAt(1) else token;
    const Range = enum { between, in, like, ilike, similar };
    if (word.kind != .keyword) return null;
    const range = std.meta.stringToEnum(Range, word.text) orelse return null;
    if (Level.range.below(min)) return null;
    if (negated) _ = try p.take();
    _ = try p.take();
    const operand = try p.create(Expr, left);
    const result = switch (range) {
        .in => return try inSuffix(p, token.start, operand, negated),
        .between => between: {
            const symmetric = try p.acceptWord("symmetric");
            if (!symmetric) _ = try p.acceptWord("asymmetric");
            const low = try pointer(p, .is, .restricted);
            try p.expectWord("and");
            break :between try p.expr(token.start, .{ .between = .{
                .operand = operand,
                .low = low,
                .high = try pointer(p, .operator, mode),
                .symmetric = symmetric,
                .negated = negated,
            } });
        },
        .like, .ilike, .similar => like: {
            if (range == .similar) try p.expectWord("to");
            if (range != .similar) if (try quantifier(p)) |all| {
                const names = [2][2][]const u8{ .{ "~~", "!~~" }, .{ "~~*", "!~~*" } };
                const name = names[@intFromBool(range == .ilike)][@intFromBool(negated)];
                break :like try quantified(p, left, .{ .pos = token.start, .name = name }, all);
            };
            const pattern = try pointer(p, .operator, mode);
            break :like try p.expr(token.start, .{ .like = .{
                .kind = switch (range) {
                    .like => .like,
                    .ilike => .ilike,
                    else => .similar,
                },
                .operand = operand,
                .pattern = pattern,
                .escape = if (try p.acceptWord("escape")) try pointer(p, .operator, mode) else null,
                .negated = negated,
            } });
        },
    };
    try refuseChain(p, .range);
    return result;
}

fn operatorLevel(text: []const u8) Level {
    if (text.len == 1) switch (text[0]) {
        '<', '>', '=' => return .comparison,
        '+', '-' => return .additive,
        '*', '/', '%' => return .multiplicative,
        '^' => return .power,
        else => return .operator,
    };
    for ([_][]const u8{ "<=", ">=", "<>" }) |comparison| if (std.mem.eql(u8, text, comparison)) return .comparison;
    return .operator;
}

/// `a < b < c` has no meaning: these operators do not chain.
fn refuseChain(p: *Parser, level: Level) Error!void {
    const token = try p.peek();
    const clash = switch (level) {
        .comparison => token.kind == .operator and operatorLevel(token.text) == .comparison,
        .is => token.isKeyword("is") or token.isKeyword("isnull") or token.isKeyword("notnull"),
        .range => range: {
            const word = if (token.isKeyword("not")) try p.peekAt(1) else token;
            for ([_][]const u8{ "between", "in", "like", "ilike", "similar" }) |w| {
                if (word.isKeyword(w)) break :range true;
            }
            break :range false;
        },
        else => false,
    };
    if (clash) return p.unexpected();
}

fn operatorSuffix(p: *Parser, left: Expr, operator: ast.Operator, level: Level, mode: Mode) Error!Expr {
    if (mode == .full) if (try quantifier(p)) |all| return quantified(p, left, operator, all);
    const right = try pointer(p, level.next(), mode);
    if (level == .comparison) try refuseChain(p, level);
    return p.expr(operator.pos, .{ .binary = .{
        .operator = operator,
        .left = try p.create(Expr, left),
        .right = right,
    } });
}

/// Takes ANY, SOME, or ALL before a parenthesis; the result is true for ALL.
fn quantifier(p: *Parser) Error!?bool {
    const token = try p.peek();
    const all = token.isKeyword("all");
    if (!all and !token.isKeyword("any") and !token.isKeyword("some")) return null;
    if ((try p.peekAt(1)).kind != .left_paren) return null;
    _ = try p.take();
    return all;
}

fn quantified(p: *Parser, left: Expr, operator: ast.Operator, all: bool) Error!Expr {
    const start = try p.position();
    try p.expect(.left_paren);
    const right = try insideParens(p, start);
    try p.expect(.right_paren);
    return p.expr(operator.pos, .{ .quantified = .{
        .operator = operator,
        .left = try p.create(Expr, left),
        .right = try p.create(Expr, right),
        .all = all,
    } });
}

/// `OPERATOR(schema.+)`
fn qualifiedOperator(p: *Parser) Error!ast.Operator {
    const pos = (try p.take()).start;
    try p.expect(.left_paren);
    var schema: ?[]const u8 = null;
    if (!try p.is(.operator)) {
        schema = try p.columnId();
        try p.expect(.dot);
    }
    const name = try operatorName(p);
    try p.expect(.right_paren);
    return .{ .pos = pos, .schema = schema, .name = name };
}

fn operatorName(p: *Parser) Error![]const u8 {
    if (!try p.is(.operator)) return p.unexpected();
    return (try p.take()).text;
}

/// An operator as in `USING <` and `WITH =`.
pub fn anyOperator(p: *Parser) Error!ast.Operator {
    if (try p.isWord("operator")) return qualifiedOperator(p);
    const pos = try p.position();
    return .{ .pos = pos, .name = try operatorName(p) };
}

fn isSuffix(p: *Parser, left: Expr, mode: Mode) Error!Expr {
    const pos = (try p.take()).start;
    const negated = try p.acceptWord("not");
    const operand = try p.create(Expr, left);
    if (try p.acceptWord("distinct")) {
        try p.expectWord("from");
        const right = try pointer(p, .comparison, mode);
        try refuseChain(p, .is);
        return p.expr(pos, .{ .is_distinct = .{ .left = operand, .right = right, .negated = negated } });
    }
    const what = try p.expectOneOf(ast.IsTest);
    return p.expr(pos, .{ .is = .{ .operand = operand, .what = what, .negated = negated } });
}

fn inSuffix(p: *Parser, pos: u32, operand: *const Expr, negated: bool) Error!Expr {
    const start = try p.position();
    try p.expect(.left_paren);
    const first = try insideParens(p, start);
    if (first.node == .query and !try p.is(.comma)) {
        try p.expect(.right_paren);
        return p.expr(pos, .{ .in_query = .{ .operand = operand, .query = first.node.query, .negated = negated } });
    }
    var items: std.ArrayList(Expr) = .empty;
    try p.append(Expr, &items, first);
    while (try p.accept(.comma)) try p.append(Expr, &items, try expression(p));
    try p.expect(.right_paren);
    return p.expr(pos, .{ .in_list = .{ .operand = operand, .list = items.items, .negated = negated } });
}

/// What follows a parenthesis: a query, or an expression that may begin with one, as in
/// `((SELECT 1) UNION SELECT 2)` and `((SELECT 1) + 2)`.
fn insideParens(p: *Parser, pos: u32) Error!Expr {
    if (try parse_query.startsQuery(p) and !try p.is(.left_paren)) {
        return p.expr(pos, .{ .query = try parse_query.query(p) });
    }
    const inner = try expression(p);
    if (inner.node == .query and try parse_query.continuesQuery(p)) {
        return p.expr(pos, .{ .query = try parse_query.continueQuery(p, inner.node.query) });
    }
    return inner;
}

fn systemCall(p: *Parser, pos: u32, name: []const u8, arguments: []const ast.Argument) Error!Expr {
    return p.expr(pos, .{ .call = .{
        .name = try systemName(p, pos, name),
        .arguments = try p.dupe(ast.Argument, arguments),
    } });
}

fn systemName(p: *Parser, pos: u32, name: []const u8) Error!ast.Name {
    return .{ .pos = pos, .parts = try p.dupe([]const u8, &.{ "pg_catalog", name }) };
}

pub fn primary(p: *Parser) Error!Expr {
    const token = try p.peek();
    const pos = token.start;
    switch (token.kind) {
        .integer, .decimal, .string, .bit_string, .hex_string => {
            _ = try p.take();
            return p.expr(pos, switch (token.kind) {
                .integer => .{ .integer = token.text },
                .decimal => .{ .decimal = token.text },
                .string => .{ .string = token.text },
                .bit_string => .{ .bit_string = token.text },
                else => .{ .hex_string = token.text },
            });
        },
        .parameter => {
            _ = try p.take();
            const number = std.fmt.parseInt(u16, token.text, 10) catch 0;
            if (number == 0) return p.failAt(.undefined_parameter, pos, "there is no parameter ${s}", .{token.text});
            return indirection(p, try p.expr(pos, .{ .parameter = number }));
        },
        .operator => {
            if (!token.isOperator("*")) return p.unexpected();
            _ = try p.take();
            return p.expr(pos, .{ .star = .{ .pos = pos, .parts = &.{} } });
        },
        .left_paren => return parens(p),
        .name => return nameExpression(p),
        .keyword => return keywordExpression(p, token),
        else => return p.unexpected(),
    }
}

fn parens(p: *Parser) Error!Expr {
    const pos = (try p.take()).start;
    const first = try insideParens(p, pos);
    if (!try p.is(.comma)) {
        try p.expect(.right_paren);
        return indirection(p, first);
    }
    var fields: std.ArrayList(Expr) = .empty;
    try p.append(Expr, &fields, first);
    while (try p.accept(.comma)) try p.append(Expr, &fields, try expression(p));
    try p.expect(.right_paren);
    return rowSuffix(p, pos, fields.items);
}

fn rowSuffix(p: *Parser, pos: u32, fields: []const Expr) Error!Expr {
    if (!try p.isWord("overlaps")) return indirection(p, try p.expr(pos, .{ .row = fields }));
    const at = (try p.take()).start;
    const right = try primary(p);
    if (fields.len != 2) return p.failAt(.syntax_error, pos, "wrong number of parameters on left side of OVERLAPS expression", .{});
    if (right.node != .row or right.node.row.len != 2) {
        return p.failAt(.syntax_error, right.pos, "wrong number of parameters on right side of OVERLAPS expression", .{});
    }
    const other = right.node.row;
    return systemCall(p, at, "overlaps", &.{ .{ .value = fields[0] }, .{ .value = fields[1] }, .{ .value = other[0] }, .{ .value = other[1] } });
}

/// Subscripts and fields after an expression.
fn indirection(p: *Parser, base: Expr) Error!Expr {
    var e = base;
    while (true) {
        const token = try p.peek();
        if (token.kind == .left_bracket) {
            const s = try subscript(p);
            e = try p.expr(token.start, .{ .subscript = .{
                .base = try p.create(Expr, e),
                .lower = s.lower,
                .upper = s.upper,
                .is_slice = s.is_slice,
            } });
        } else if (token.kind == .dot) {
            _ = try p.take();
            const name = if (try p.acceptOperator("*")) null else try p.label();
            e = try p.expr(token.start, .{ .field = .{ .base = try p.create(Expr, e), .name = name } });
            if (name == null) return e;
        } else return e;
    }
}

pub fn subscript(p: *Parser) Error!@FieldType(ast.ColumnTarget.PathStep, "subscript") {
    try p.expect(.left_bracket);
    var lower: ?*const Expr = null;
    if (!try p.is(.colon)) lower = try expressionPointer(p);
    const is_slice = try p.accept(.colon);
    var upper: ?*const Expr = null;
    if (is_slice and !try p.is(.right_bracket)) upper = try expressionPointer(p);
    try p.expect(.right_bracket);
    return .{ .lower = lower, .upper = upper, .is_slice = is_slice };
}

/// Starts with a name: a column, a call, or a constant such as `date '2020-01-01'`.
fn nameExpression(p: *Parser) Error!Expr {
    const first = try p.take();
    var parts: std.ArrayList([]const u8) = .empty;
    try p.append([]const u8, &parts, first.text);
    while (try p.is(.dot)) {
        if ((try p.peekAt(1)).isOperator("*")) {
            _ = try p.take();
            _ = try p.take();
            return p.expr(first.start, .{ .star = .{ .pos = first.start, .parts = parts.items } });
        }
        _ = try p.take();
        try p.append([]const u8, &parts, try p.label());
    }
    const name: ast.Name = .{ .pos = first.start, .parts = parts.items };
    switch ((try p.peek()).kind) {
        .left_paren => return call(p, name),
        .string => return constant(p, .{ .name = name }),
        else => {},
    }
    if (first.kind == .keyword and !Parser.isColumnId(first)) return p.unexpected();
    return indirection(p, try p.expr(first.start, .{ .column = name }));
}

fn constant(p: *Parser, type_name: ast.TypeName) Error!Expr {
    const token = try p.take();
    const text = try p.expr(token.start, .{ .string = token.text });
    var full = type_name;
    if (std.mem.eql(u8, type_name.name.last(), "interval") and type_name.modifiers.len == 0) {
        full.modifiers = try intervalFields(p);
    }
    return p.expr(type_name.name.pos, .{ .cast = .{ .operand = try p.create(Expr, text), .type = full } });
}

fn keywordExpression(p: *Parser, token: Token) Error!Expr {
    const Word = enum {
        null,
        true,
        false,
        default,
        case,
        exists,
        array,
        row,
        cast,
        grouping,
        extract,
        position,
        substring,
        overlay,
        trim,
        normalize,
        collation,
        coalesce,
        nullif,
        greatest,
        least,
        current_date,
        current_time,
        current_timestamp,
        localtime,
        localtimestamp,
        current_user,
        current_role,
        user,
        session_user,
        system_user,
        current_catalog,
        current_schema,
        current,
    };
    const pos = token.start;
    const next = try p.peekAt(1);
    const word = std.meta.stringToEnum(Word, token.text) orelse {
        if (builtinTypeFollows(token)) return constantOrName(p);
        return nameExpression(p);
    };
    const node: Expr.Node = switch (word) {
        .null => .null,
        .true => .{ .boolean = true },
        .false => .{ .boolean = false },
        .default => .default,
        .case => return case(p),
        .array => return array(p),
        .cast => {
            _ = try p.take();
            try p.expect(.left_paren);
            const operand = try expressionPointer(p);
            try p.expectWord("as");
            const type_name = try typeName(p);
            try p.expect(.right_paren);
            return p.expr(pos, .{ .cast = .{ .operand = operand, .type = type_name } });
        },
        .current_role, .user, .current_user => .{ .special = .{ .function = .current_user, .arguments = &.{} } },
        .current_date, .session_user, .system_user, .current_catalog => .{ .special = .{
            .function = std.meta.stringToEnum(ast.Special, token.text).?,
            .arguments = &.{},
        } },
        .current_schema => {
            if (next.kind == .left_paren) return nameExpression(p);
            _ = try p.take();
            return p.expr(pos, .{ .special = .{ .function = .current_schema, .arguments = &.{} } });
        },
        .current_time, .current_timestamp, .localtime, .localtimestamp => {
            _ = try p.take();
            const precision = if (try p.is(.left_paren)) try p.parenthesized(Expr, expression) else &.{};
            return p.expr(pos, .{ .special = .{
                .function = std.meta.stringToEnum(ast.Special, token.text).?,
                .arguments = precision,
            } });
        },
        .current => {
            if (!next.isKeyword("of")) return nameExpression(p);
            _ = try p.take();
            _ = try p.take();
            return p.expr(pos, .{ .current_of = try p.columnId() });
        },
        .collation => {
            _ = try p.take();
            try p.expectWord("for");
            const operand = try p.parenthesized(Expr, expression);
            return systemCall(p, pos, "pg_collation_for", &.{.{ .value = operand[0] }});
        },
        .exists, .row, .grouping, .extract, .position, .substring, .overlay, .trim, .normalize, .coalesce, .nullif, .greatest, .least => {
            if (next.kind != .left_paren) return nameExpression(p);
            _ = try p.take();
            const start = try p.position();
            _ = try p.take();
            switch (word) {
                .exists => {
                    const inner = try insideParens(p, start);
                    try p.expect(.right_paren);
                    if (inner.node != .query) return p.failAt(.syntax_error, start, "EXISTS requires a query", .{});
                    return p.expr(pos, .{ .exists = inner.node.query });
                },
                .row => {
                    const fields = if (try p.is(.right_paren)) &.{} else try expressions(p);
                    try p.expect(.right_paren);
                    return rowSuffix(p, pos, fields);
                },
                .extract => {
                    const field_token = try p.peek();
                    const field = if (field_token.kind == .string) try p.string() else try p.label();
                    try p.expectWord("from");
                    const source = try expression(p);
                    try p.expect(.right_paren);
                    const field_expr = try p.expr(field_token.start, .{ .string = field });
                    return systemCall(p, pos, "extract", &.{ .{ .value = field_expr }, .{ .value = source } });
                },
                .position => {
                    const needle = try restrictedExpression(p);
                    try p.expectWord("in");
                    const haystack = try restrictedExpression(p);
                    try p.expect(.right_paren);
                    return systemCall(p, pos, "position", &.{ .{ .value = haystack }, .{ .value = needle } });
                },
                .substring => return substring(p, pos),
                .overlay => {
                    var arguments: std.ArrayList(ast.Argument) = .empty;
                    try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
                    for ([_][]const u8{ "placing", "from", "for" }) |separator| {
                        const found = if (std.mem.eql(u8, separator, "for")) try p.acceptWord(separator) else try p.accept(.comma) or try p.acceptWord(separator);
                        if (!found) break;
                        try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
                    }
                    if (try p.accept(.comma)) try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
                    try p.expect(.right_paren);
                    return systemCall(p, pos, "overlay", arguments.items);
                },
                .trim => return trim(p, pos),
                .normalize => {
                    const text = try expression(p);
                    const form_pos = try p.position();
                    const form = if (try p.accept(.comma)) try p.label() else "nfc";
                    try p.expect(.right_paren);
                    const form_expr = try p.expr(form_pos, .{ .string = form });
                    return systemCall(p, pos, "normalize", &.{ .{ .value = text }, .{ .value = form_expr } });
                },
                else => {
                    const arguments = try expressions(p);
                    try p.expect(.right_paren);
                    if (word == .grouping) return p.expr(pos, .{ .grouping = arguments });
                    if (word == .nullif and arguments.len != 2) return p.failAt(.syntax_error, pos, "NULLIF requires two arguments", .{});
                    return p.expr(pos, .{ .special = .{
                        .function = std.meta.stringToEnum(ast.Special, token.text).?,
                        .arguments = arguments,
                    } });
                },
            }
        },
    };
    _ = try p.take();
    return p.expr(pos, node);
}

fn case(p: *Parser) Error!Expr {
    const pos = (try p.take()).start;
    const operand = if (try p.isWord("when")) null else try expressionPointer(p);
    var whens: std.ArrayList(ast.When) = .empty;
    while (try p.isWord("when")) {
        const when = (try p.take()).start;
        const condition = try expression(p);
        try p.expectWord("then");
        try p.append(ast.When, &whens, .{ .pos = when, .condition = condition, .result = try expression(p) });
    }
    if (whens.items.len == 0) return p.unexpected();
    const otherwise = if (try p.acceptWord("else")) try expressionPointer(p) else null;
    try p.expectWord("end");
    return p.expr(pos, .{ .case = .{ .operand = operand, .whens = whens.items, .otherwise = otherwise } });
}

fn array(p: *Parser) Error!Expr {
    const pos = (try p.take()).start;
    if (try p.is(.left_paren)) {
        const start = try p.position();
        _ = try p.take();
        const inner = try insideParens(p, start);
        if (inner.node != .query) return p.unexpected();
        try p.expect(.right_paren);
        return p.expr(pos, .{ .array_query = inner.node.query });
    }
    return arrayElements(p, pos);
}

/// `[1, 2]`; elements in brackets are inner arrays.
fn arrayElements(p: *Parser, pos: u32) Error!Expr {
    try p.checkStack();
    try p.expect(.left_bracket);
    var items: std.ArrayList(Expr) = .empty;
    if (!try p.is(.right_bracket)) while (true) {
        const start = try p.position();
        const item = if (try p.is(.left_bracket)) try arrayElements(p, start) else try expression(p);
        try p.append(Expr, &items, item);
        if (!try p.accept(.comma)) break;
    };
    try p.expect(.right_bracket);
    return p.expr(pos, .{ .array = items.items });
}

fn substring(p: *Parser, pos: u32) Error!Expr {
    const text = try expression(p);
    if (try p.is(.comma) or try p.is(.right_paren)) {
        var arguments: std.ArrayList(ast.Argument) = .empty;
        try p.append(ast.Argument, &arguments, .{ .value = text });
        while (try p.accept(.comma)) try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
        try p.expect(.right_paren);
        return systemCall(p, pos, "substring", arguments.items);
    }
    if (try p.acceptWord("similar")) {
        const pattern = try expression(p);
        try p.expectWord("escape");
        const escape = try expression(p);
        try p.expect(.right_paren);
        return systemCall(p, pos, "substring", &.{ .{ .value = text }, .{ .value = pattern }, .{ .value = escape } });
    }
    var from: ?Expr = null;
    var length: ?Expr = null;
    while (true) {
        if (from == null and try p.acceptWord("from")) {
            from = try expression(p);
        } else if (length == null and try p.acceptWord("for")) {
            length = try expression(p);
        } else break;
    }
    try p.expect(.right_paren);
    const start = from orelse try p.expr(pos, .{ .integer = "1" });
    const full = [_]ast.Argument{ .{ .value = text }, .{ .value = start }, .{ .value = length orelse start } };
    return systemCall(p, pos, "substring", full[0..if (length == null) 2 else 3]);
}

fn trim(p: *Parser, pos: u32) Error!Expr {
    const Side = enum { both, leading, trailing };
    const side = try p.acceptOneOf(Side) orelse .both;
    var arguments: std.ArrayList(ast.Argument) = .empty;
    if (!try p.acceptWord("from")) try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
    const has_from = arguments.items.len == 0 or try p.acceptWord("from");
    if (has_from) {
        // The text comes first, then the characters to cut.
        try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
        std.mem.reverse(ast.Argument, arguments.items);
    }
    while (try p.accept(.comma)) try p.append(ast.Argument, &arguments, .{ .value = try expression(p) });
    try p.expect(.right_paren);
    return systemCall(p, pos, switch (side) {
        .both => "btrim",
        .leading => "ltrim",
        .trailing => "rtrim",
    }, arguments.items);
}

fn argument(p: *Parser) Error!ast.Argument {
    const next = try p.peekAt(1);
    if (next.kind == .equals_greater or next.kind == .colon_equals) {
        const name = try p.label();
        _ = try p.take();
        return .{ .name = name, .value = try expression(p) };
    }
    return .{ .value = try expression(p) };
}

pub fn call(p: *Parser, name: ast.Name) Error!Expr {
    try p.expect(.left_paren);
    var c: ast.Call = .{ .name = name };
    if (try p.isOperator("*") and (try p.peekAt(1)).kind == .right_paren) {
        _ = try p.take();
        c.star = true;
    } else if (!try p.is(.right_paren)) {
        c.distinct = try p.acceptWord("distinct");
        if (!c.distinct) _ = try p.acceptWord("all");
        var arguments: std.ArrayList(ast.Argument) = .empty;
        while (true) {
            c.variadic = try p.acceptWord("variadic");
            try p.append(ast.Argument, &arguments, try argument(p));
            if (c.variadic or !try p.accept(.comma)) break;
        }
        c.arguments = arguments.items;
        c.order_by = try parse_query.orderBy(p);
    }
    try p.expect(.right_paren);

    if (try p.acceptWords(&.{ "within", "group" })) {
        try p.expect(.left_paren);
        c.order_by = try parse_query.orderBy(p);
        c.within_group = true;
        try p.expect(.right_paren);
    }
    if (try p.isWord("filter") and (try p.peekAt(1)).kind == .left_paren) {
        _ = try p.take();
        _ = try p.take();
        try p.expectWord("where");
        c.filter = try expressionPointer(p);
        try p.expect(.right_paren);
    }
    if (try p.acceptWord("over")) {
        c.over = if (try p.is(.left_paren))
            try parse_query.window(p)
        else
            .{ .base = try p.columnId(), .is_reference = true };
    }
    return p.expr(name.pos, .{ .call = c });
}

// Type names

fn builtinTypeFollows(token: Token) bool {
    return std.meta.stringToEnum(BuiltinType, token.text) != null;
}

const BuiltinType = enum {
    int,
    integer,
    smallint,
    bigint,
    real,
    float,
    double,
    decimal,
    dec,
    numeric,
    boolean,
    bit,
    character,
    char,
    varchar,
    national,
    nchar,
    time,
    timestamp,
    interval,
    json,
};

/// `int '4'`, or a column or call where the word is an ordinary name.
fn constantOrName(p: *Parser) Error!Expr {
    const token = try p.peek();
    const next = try p.peekAt(1);
    if (next.kind == .dot or token.isKeyword("double") and !next.isKeyword("precision")) return nameExpression(p);
    // PostgreSQL has no such calls either, but a column may be named "time".
    const type_name = try simpleType(p);
    if (!try p.is(.string)) return p.unexpected();
    return constant(p, type_name);
}

pub fn typeName(p: *Parser) Error!ast.TypeName {
    const is_set = try p.acceptWord("setof");
    var t = try simpleType(p);
    t.is_set = is_set;
    if (try p.acceptWord("array")) {
        t.dimensions = 1;
        if (try p.accept(.left_bracket)) {
            _ = try p.smallInteger(u31);
            try p.expect(.right_bracket);
        }
        return t;
    }
    while (try p.accept(.left_bracket)) {
        if (!try p.is(.right_bracket)) _ = try p.smallInteger(u31);
        try p.expect(.right_bracket);
        t.dimensions = @min(t.dimensions + 1, 6);
    }
    return t;
}

fn simpleType(p: *Parser) Error!ast.TypeName {
    const token = try p.peek();
    const pos = token.start;
    const builtin = if (token.kind == .keyword and (try p.peekAt(1)).kind != .dot)
        std.meta.stringToEnum(BuiltinType, token.text)
    else
        null;
    const word = builtin orelse {
        if (!Parser.isTypeFunctionName(token)) return p.unexpected();
        const name = try p.restOfName(pos, try p.label());
        if (try p.isOperator("%") and try p.isWordAt(1, "type")) {
            _ = try p.take();
            _ = try p.take();
            return .{ .name = name, .of_column = true };
        }
        return .{ .name = name, .modifiers = try typeModifiers(p) };
    };
    if (word == .double and !try p.isWordAt(1, "precision")) {
        return .{ .name = try p.restOfName(pos, try p.label()) };
    }
    _ = try p.take();
    var modifiers: []const Expr = &.{};
    const name: []const u8 = switch (word) {
        .int, .integer => "int4",
        .smallint => "int2",
        .bigint => "int8",
        .real => "float4",
        .boolean => "bool",
        .json => "json",
        .double => double: {
            try p.expectWord("precision");
            break :double "float8";
        },
        .float => float: {
            if (!try p.accept(.left_paren)) break :float "float8";
            const at = try p.position();
            const bits = try p.smallInteger(i32);
            try p.expect(.right_paren);
            if (bits < 1) return p.failAt(.invalid_parameter_value, at, "precision for type float must be at least 1 bit", .{});
            if (bits > 53) return p.failAt(.invalid_parameter_value, at, "precision for type float must be less than 54 bits", .{});
            break :float if (bits <= 24) "float4" else "float8";
        },
        .decimal, .dec, .numeric => numeric: {
            modifiers = try typeModifiers(p);
            break :numeric "numeric";
        },
        .bit => bit: {
            const varying = try p.acceptWord("varying");
            modifiers = try typeModifiers(p);
            if (modifiers.len == 0 and !varying) modifiers = try oneModifier(p, pos, "1");
            break :bit if (varying) "varbit" else "bit";
        },
        .character, .char, .varchar, .national, .nchar => char: {
            if (word == .national and !try p.acceptWord("character")) try p.expectWord("char");
            const varying = word == .varchar or try p.acceptWord("varying");
            modifiers = try typeModifiers(p);
            if (modifiers.len == 0 and !varying) modifiers = try oneModifier(p, pos, "1");
            break :char if (varying) "varchar" else "bpchar";
        },
        .time, .timestamp => time: {
            modifiers = try typeModifiers(p);
            const with_zone = try p.acceptWords(&.{ "with", "time", "zone" });
            if (!with_zone) _ = try p.acceptWords(&.{ "without", "time", "zone" });
            if (word == .time) break :time if (with_zone) "timetz" else "time";
            break :time if (with_zone) "timestamptz" else "timestamp";
        },
        .interval => interval: {
            if (try p.is(.left_paren)) {
                const precision = try typeModifiers(p);
                modifiers = try p.dupe(Expr, &.{ try p.expr(pos, .{ .integer = "32767" }), precision[0] });
            } else modifiers = try intervalFields(p);
            break :interval "interval";
        },
    };
    return .{ .name = try systemName(p, pos, name), .modifiers = modifiers };
}

fn typeModifiers(p: *Parser) Error![]const Expr {
    return if (try p.is(.left_paren)) p.parenthesized(Expr, expression) else &.{};
}

fn oneModifier(p: *Parser, pos: u32, value: []const u8) Error![]const Expr {
    return p.dupe(Expr, &.{try p.expr(pos, .{ .integer = value })});
}

/// `YEAR TO MONTH` and so on, as PostgreSQL's bit mask, then the precision of the seconds.
fn intervalFields(p: *Parser) Error![]const Expr {
    const Field = enum(u5) { year = 2, month = 1, day = 3, hour = 10, minute = 11, second = 12 };
    const order = [_]Field{ .year, .month, .day, .hour, .minute, .second };
    const pos = try p.position();
    const first = try p.acceptOneOf(Field) orelse return &.{};
    var last = first;
    if (first != .month and first != .second and try p.acceptWord("to")) {
        last = try p.expectOneOf(Field);
        const from = std.mem.indexOfScalar(Field, &order, first).?;
        const to = std.mem.indexOfScalar(Field, &order, last).?;
        if (to <= from or (first == .year and last != .month)) return p.unexpected();
    }
    var mask: u32 = 0;
    var inside = false;
    for (order) |field| {
        if (field == first) inside = true;
        if (inside) mask |= @as(u32, 1) << @intFromEnum(field);
        if (field == last) break;
    }
    const text = std.fmt.allocPrint(p.arena, "{d}", .{mask}) catch return p.diag.outOfMemory();
    const mask_expr = try p.expr(pos, .{ .integer = text });
    if (last != .second or !try p.is(.left_paren)) return p.dupe(Expr, &.{mask_expr});
    const precision = try typeModifiers(p);
    return p.dupe(Expr, &.{ mask_expr, precision[0] });
}
