//! Turns SQL text into syntax trees. This file has the parts that all grammars share;
//! `parse_expr`, `parse_query`, `parse_dml`, `parse_ddl`, and `parse_utility` have the grammars.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const keywords = @import("keywords.zig");
const lexer_file = @import("lexer.zig");
const parse_ddl = @import("parse_ddl.zig");
const parse_dml = @import("parse_dml.zig");
const parse_query = @import("parse_query.zig");
const parse_utility = @import("parse_utility.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlState = @import("diag.zig").SqlState;
const Token = lexer_file.Token;

pub const Error = @import("diag.zig").Error;

/// Bytes of stack that parsing may use, the default of `max_stack_depth` in PostgreSQL. A thread
/// needs clearly more than this.
const max_stack = 2 * 1024 * 1024;
/// Bounds the height of trees that grow without recursion, such as `1 + 1 + 1`.
const max_height = 2000;

/// Parses all statements in `source`, which must be valid UTF-8. Trees live in `arena` and may
/// point into `source`.
pub fn parse(diag: *Diagnostics, arena: Allocator, source: []const u8) Error![]const ast.Statement {
    var p: Parser = .{ .lexer = .{ .source = source, .arena = arena, .diag = diag }, .arena = arena, .diag = diag, .stack_start = @frameAddress() };
    var statements: std.ArrayList(ast.Statement) = .empty;
    while (true) {
        while (try p.accept(.semicolon)) {}
        if ((try p.peek()).kind == .eof) return statements.items;
        const s = try statement(&p);
        try p.append(ast.Statement, &statements, s);
        const next = try p.peek();
        if (next.kind != .semicolon and next.kind != .eof) return p.unexpected();
    }
}

/// Parses text that is one expression, such as a stored default.
pub fn parseExpression(diag: *Diagnostics, arena: Allocator, source: []const u8) Error!ast.Expr {
    var p: Parser = .{ .lexer = .{ .source = source, .arena = arena, .diag = diag }, .arena = arena, .diag = diag, .stack_start = @frameAddress() };
    const e = try @import("parse_expr.zig").expression(&p);
    if ((try p.peek()).kind != .eof) return p.unexpected();
    return e;
}

pub fn statement(p: *Parser) Error!ast.Statement {
    try p.checkStack();
    const first = try p.peek();
    const kind = if (try parse_query.startsQuery(p))
        try parse_query.queryStatement(p)
    else if (first.kind != .keyword)
        return p.unexpected()
    else
        try parse_dml.statement(p, null) orelse try parse_ddl.statement(p) orelse
            try parse_utility.statement(p) orelse return p.unexpected();
    return .{ .pos = first.start, .end = p.last_end, .kind = kind };
}

pub const Parser = struct {
    lexer: lexer_file.Lexer,
    arena: Allocator,
    diag: *Diagnostics,
    /// Tokens read ahead.
    ahead: [4]Token = undefined,
    ahead_len: usize = 0,
    /// End of the last token taken.
    last_end: u32 = 0,
    /// Address in the stack where parsing began.
    stack_start: usize,

    pub fn peekAt(p: *Parser, n: usize) Error!Token {
        while (p.ahead_len <= n) {
            p.ahead[p.ahead_len] = try p.lexer.next();
            p.ahead_len += 1;
        }
        return p.ahead[n];
    }

    pub fn peek(p: *Parser) Error!Token {
        return p.peekAt(0);
    }

    pub fn take(p: *Parser) Error!Token {
        const token = try p.peek();
        std.mem.copyForwards(Token, p.ahead[0 .. p.ahead_len - 1], p.ahead[1..p.ahead_len]);
        p.ahead_len -= 1;
        p.last_end = token.end;
        return token;
    }

    pub fn position(p: *Parser) Error!u32 {
        return (try p.peek()).start;
    }

    /// For every function that can call itself through others.
    pub fn checkStack(p: *Parser) Error!void {
        const here = @frameAddress();
        const used = @max(here, p.stack_start) - @min(here, p.stack_start);
        if (used > max_stack) return p.tooComplex();
    }

    fn tooComplex(p: *Parser) Error {
        return p.diag.fail(.statement_too_complex, "stack depth limit exceeded", .{});
    }

    // Errors

    pub fn failAt(p: *Parser, state: SqlState, pos: u32, comptime fmt: []const u8, args: anytype) Error {
        return p.diag.failAt(state, lexer_file.characterPosition(p.lexer.source, pos), fmt, args);
    }

    /// A syntax error at the next token.
    pub fn unexpected(p: *Parser) Error {
        const token = try p.peek();
        if (token.kind == .eof) return p.failAt(.syntax_error, token.start, "syntax error at end of input", .{});
        const text = p.lexer.source[token.start..token.end];
        return p.failAt(.syntax_error, token.start, "syntax error at or near \"{s}\"", .{text});
    }

    /// For grammar that PostgreSQL has and Digres does not.
    pub fn unsupported(p: *Parser, comptime what: []const u8) Error {
        const pos = (try p.peek()).start;
        return p.failAt(.feature_not_supported, pos, what ++ " is not supported", .{});
    }

    // Tokens

    pub fn is(p: *Parser, kind: lexer_file.Kind) Error!bool {
        return (try p.peek()).kind == kind;
    }

    pub fn accept(p: *Parser, kind: lexer_file.Kind) Error!bool {
        if (!try p.is(kind)) return false;
        _ = try p.take();
        return true;
    }

    pub fn expect(p: *Parser, kind: lexer_file.Kind) Error!void {
        if (!try p.accept(kind)) return p.unexpected();
    }

    pub fn isWord(p: *Parser, word: []const u8) Error!bool {
        return (try p.peek()).isKeyword(word);
    }

    pub fn isWordAt(p: *Parser, n: usize, word: []const u8) Error!bool {
        return (try p.peekAt(n)).isKeyword(word);
    }

    /// Whether the next tokens are these keywords.
    pub fn areWords(p: *Parser, words: []const []const u8) Error!bool {
        for (words, 0..) |word, i| if (!try p.isWordAt(i, word)) return false;
        return true;
    }

    pub fn acceptWord(p: *Parser, word: []const u8) Error!bool {
        if (!try p.isWord(word)) return false;
        _ = try p.take();
        return true;
    }

    pub fn acceptWords(p: *Parser, words: []const []const u8) Error!bool {
        if (!try p.areWords(words)) return false;
        for (words) |_| _ = try p.take();
        return true;
    }

    /// Takes one of the names of `T` if it is next.
    pub fn acceptOneOf(p: *Parser, comptime T: type) Error!?T {
        const token = try p.peek();
        if (token.kind != .keyword) return null;
        const value = std.meta.stringToEnum(T, token.text) orelse return null;
        _ = try p.take();
        return value;
    }

    pub fn expectOneOf(p: *Parser, comptime T: type) Error!T {
        return try p.acceptOneOf(T) orelse p.unexpected();
    }

    pub fn expectWord(p: *Parser, word: []const u8) Error!void {
        if (!try p.acceptWord(word)) return p.unexpected();
    }

    pub fn expectWords(p: *Parser, words: []const []const u8) Error!void {
        for (words) |word| try p.expectWord(word);
    }

    pub fn isOperator(p: *Parser, text: []const u8) Error!bool {
        return (try p.peek()).isOperator(text);
    }

    pub fn acceptOperator(p: *Parser, text: []const u8) Error!bool {
        if (!try p.isOperator(text)) return false;
        _ = try p.take();
        return true;
    }

    pub fn expectOperator(p: *Parser, text: []const u8) Error!void {
        if (!try p.acceptOperator(text)) return p.unexpected();
    }

    // Names

    /// Whether an option such as `CONCURRENTLY` or `IF` before a name is really the name.
    pub fn columnIdFollows(p: *Parser, n: usize) Error!bool {
        return isColumnId(try p.peekAt(n));
    }

    /// A name for a table, a column, or most other things.
    pub fn columnId(p: *Parser) Error![]const u8 {
        if (!isColumnId(try p.peek())) return p.unexpected();
        return p.takeName();
    }

    pub fn isColumnId(token: Token) bool {
        return switch (token.kind) {
            .name => true,
            .keyword => switch (keywords.classOf(token.text).?) {
                .unreserved, .column_name => true,
                else => false,
            },
            else => false,
        };
    }

    pub fn isTypeFunctionName(token: Token) bool {
        return switch (token.kind) {
            .name => true,
            .keyword => switch (keywords.classOf(token.text).?) {
                .unreserved, .type_function_name => true,
                else => false,
            },
            else => false,
        };
    }

    /// A name where every keyword is allowed, as after AS or a dot.
    pub fn label(p: *Parser) Error![]const u8 {
        const token = try p.peek();
        if (token.kind != .name and token.kind != .keyword) return p.unexpected();
        return p.takeName();
    }

    fn takeName(p: *Parser) Error![]const u8 {
        return (try p.take()).text;
    }

    pub fn qualifiedName(p: *Parser) Error!ast.Name {
        const pos = try p.position();
        return p.restOfName(pos, try p.columnId());
    }

    pub fn restOfName(p: *Parser, pos: u32, first: []const u8) Error!ast.Name {
        var parts: std.ArrayList([]const u8) = .empty;
        try p.append([]const u8, &parts, first);
        while (try p.accept(.dot)) try p.append([]const u8, &parts, try p.label());
        return .{ .pos = pos, .parts = parts.items };
    }

    /// A role name; `current_user` and the like count as names.
    pub fn roleName(p: *Parser) Error![]const u8 {
        if (try p.isWord("current_user") or try p.isWord("current_role") or try p.isWord("session_user")) return p.label();
        return p.columnId();
    }

    pub fn string(p: *Parser) Error![]const u8 {
        if (!try p.is(.string)) return p.unexpected();
        return (try p.take()).text;
    }

    /// An integer with an optional sign, as text.
    pub fn signedInteger(p: *Parser) Error![]const u8 {
        const negative = try p.acceptOperator("-");
        if (!negative) _ = try p.acceptOperator("+");
        if (!try p.is(.integer)) return p.unexpected();
        const digits = (try p.take()).text;
        return if (negative) p.concat(&.{ "-", digits }) else digits;
    }

    pub fn smallInteger(p: *Parser, comptime T: type) Error!T {
        const pos = try p.position();
        const text = try p.signedInteger();
        return std.fmt.parseInt(T, text, 10) catch
            p.failAt(.numeric_value_out_of_range, pos, "value \"{s}\" is out of range", .{text});
    }

    // Memory

    pub fn create(p: *Parser, comptime T: type, value: T) Error!*const T {
        const pointer = p.arena.create(T) catch return p.diag.outOfMemory();
        pointer.* = value;
        return pointer;
    }

    pub fn append(p: *Parser, comptime T: type, items: *std.ArrayList(T), item: T) Error!void {
        items.append(p.arena, item) catch return p.diag.outOfMemory();
    }

    pub fn concat(p: *Parser, parts: []const []const u8) Error![]const u8 {
        return std.mem.concat(p.arena, u8, parts) catch p.diag.outOfMemory();
    }

    pub fn dupe(p: *Parser, comptime T: type, items: []const T) Error![]const T {
        return p.arena.dupe(T, items) catch p.diag.outOfMemory();
    }

    /// One or more items with commas between them.
    pub fn list(p: *Parser, comptime T: type, comptime item: fn (*Parser) Error!T) Error![]const T {
        var items: std.ArrayList(T) = .empty;
        while (true) {
            try p.append(T, &items, try item(p));
            if (!try p.accept(.comma)) return items.items;
        }
    }

    pub fn parenthesized(p: *Parser, comptime T: type, comptime item: fn (*Parser) Error!T) Error![]const T {
        try p.expect(.left_paren);
        const items = try p.list(T, item);
        try p.expect(.right_paren);
        return items;
    }

    pub fn optionalColumns(p: *Parser) Error![]const []const u8 {
        return if (try p.is(.left_paren)) p.parenthesized([]const u8, columnId) else &.{};
    }

    pub fn expr(p: *Parser, pos: u32, node: ast.Expr.Node) Error!ast.Expr {
        return .{ .pos = pos, .height = try p.heightAbove(node), .node = node };
    }

    pub fn heightAbove(p: *Parser, value: anytype) Error!u16 {
        const height = ast.heightBelow(value) + 1;
        if (height > max_height) return p.tooComplex();
        return height;
    }

    pub fn ifExists(p: *Parser) Error!bool {
        return p.acceptWords(&.{ "if", "exists" });
    }

    pub fn ifNotExists(p: *Parser) Error!bool {
        return p.acceptWords(&.{ "if", "not", "exists" });
    }

    pub fn behavior(p: *Parser) Error!ast.Behavior {
        return try p.acceptOneOf(ast.Behavior) orelse .restrict;
    }
};
