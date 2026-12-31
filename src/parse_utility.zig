//! The grammar of all other statements: transactions, settings, EXPLAIN, COPY, cursors, and so on.

const std = @import("std");
const ast = @import("ast.zig");
const parse_ddl = @import("parse_ddl.zig");
const parse_expr = @import("parse_expr.zig");
const parse_query = @import("parse_query.zig");
const parser_file = @import("parser.zig");
const Parser = parser_file.Parser;
const Error = parser_file.Error;
const Expr = ast.Expr;
const Kind = ast.Statement.Kind;

/// Null if the next statement is something else.
pub fn statement(p: *Parser) Error!?Kind {
    const First = enum {
        begin,
        start,
        commit,
        end,
        rollback,
        abort,
        savepoint,
        release,
        prepare,
        set,
        show,
        reset,
        explain,
        copy,
        vacuum,
        analyze,
        analyse,
        lock,
        checkpoint,
        discard,
        execute,
        deallocate,
        declare,
        fetch,
        move,
        close,
        listen,
        unlisten,
        notify,
        grant,
        revoke,
        call,
        do,
        reindex,
        cluster,
        reassign,
        security,
        import,
        load,
    };
    const pos = try p.position();
    return switch (try p.acceptOneOf(First) orelse return null) {
        .begin => begin: {
            try optionalTransactionWord(p);
            break :begin .{ .transaction = .{ .begin = try transactionModes(p, false) } };
        },
        .start => start: {
            try p.expectWord("transaction");
            break :start .{ .transaction = .{ .begin = try transactionModes(p, false) } };
        },
        .commit => commit: {
            if (try p.acceptWord("prepared")) break :commit .{ .transaction = .{ .commit_prepared = try p.string() } };
            break :commit .{ .transaction = .{ .commit = .{ .chain = try chain(p) } } };
        },
        .end => .{ .transaction = .{ .commit = .{ .chain = try chain(p) } } },
        .rollback => rollback: {
            if (try p.acceptWord("prepared")) break :rollback .{ .transaction = .{ .rollback_prepared = try p.string() } };
            break :rollback try rollback(p);
        },
        .abort => .{ .transaction = .{ .rollback = .{ .chain = try chain(p) } } },
        .savepoint => .{ .transaction = .{ .savepoint = try p.columnId() } },
        .release => release: {
            if (try p.isWord("savepoint") and try p.columnIdFollows(1)) _ = try p.take();
            break :release .{ .transaction = .{ .release = try p.columnId() } };
        },
        .prepare => try prepare(p),
        .set => try set(p, pos),
        .show => .{ .show = try settingName(p, true) },
        .reset => .{ .reset = try settingName(p, true) },
        .explain => try explain(p, pos),
        .copy => .{ .copy = try copy(p) },
        .vacuum => .{ .vacuum = try vacuum(p, false) },
        .analyze, .analyse => .{ .vacuum = try vacuum(p, true) },
        .lock => try lock(p),
        .checkpoint => .checkpoint,
        .discard => .{ .discard = discard: {
            const What = enum { all, plans, sequences, temp, temporary };
            break :discard switch (try p.expectOneOf(What)) {
                .all => .all,
                .plans => .plans,
                .sequences => .sequences,
                .temp, .temporary => .temp,
            };
        } },
        .execute => .{ .execute = .{
            .name = try p.columnId(),
            .arguments = if (try p.is(.left_paren)) try p.parenthesized(Expr, parse_expr.expression) else &.{},
        } },
        .deallocate => deallocate: {
            if (try p.isWord("prepare") and !try endsStatementAt(p, 1)) _ = try p.take();
            break :deallocate .{ .deallocate = if (try p.acceptWord("all")) null else try p.columnId() };
        },
        .declare => .{ .declare_cursor = try declareCursor(p) },
        .fetch => .{ .fetch = try fetch(p, false) },
        .move => .{ .fetch = try fetch(p, true) },
        .close => .{ .close_cursor = if (try p.acceptWord("all")) null else try p.columnId() },
        inline else => |word| {
            const name = comptime name: {
                var buffer: [@tagName(word).len]u8 = undefined;
                _ = std.ascii.upperString(&buffer, @tagName(word));
                const final = buffer;
                break :name &final;
            };
            return p.failAt(.feature_not_supported, pos, name ++ " is not supported", .{});
        },
    };
}

fn endsStatementAt(p: *Parser, n: usize) Error!bool {
    const token = try p.peekAt(n);
    return token.kind == .eof or token.kind == .semicolon;
}

// Transactions

fn optionalTransactionWord(p: *Parser) Error!void {
    if (!try p.acceptWord("work")) _ = try p.acceptWord("transaction");
}

fn chain(p: *Parser) Error!bool {
    try optionalTransactionWord(p);
    if (!try p.acceptWord("and")) return false;
    const no = try p.acceptWord("no");
    try p.expectWord("chain");
    return !no;
}

fn rollback(p: *Parser) Error!Kind {
    const chained = try chain(p);
    if (chained or !try p.acceptWord("to")) return .{ .transaction = .{ .rollback = .{ .chain = chained } } };
    if (try p.isWord("savepoint") and try p.columnIdFollows(1)) _ = try p.take();
    return .{ .transaction = .{ .rollback_to = try p.columnId() } };
}

/// Modes with optional commas between them.
fn transactionModes(p: *Parser, required: bool) Error!ast.TransactionModes {
    var modes: ast.TransactionModes = .{};
    var has_comma = required;
    while (true) {
        if (try p.acceptWords(&.{ "isolation", "level" })) {
            modes.isolation = try isolationLevel(p);
        } else if (try p.acceptWords(&.{ "read", "only" })) {
            modes.read_only = true;
        } else if (try p.acceptWords(&.{ "read", "write" })) {
            modes.read_only = false;
        } else if (try p.acceptWords(&.{ "not", "deferrable" })) {
            modes.deferrable = false;
        } else if (try p.acceptWord("deferrable")) {
            modes.deferrable = true;
        } else if (has_comma) {
            return p.unexpected();
        } else return modes;
        has_comma = try p.accept(.comma);
    }
}

fn isolationLevel(p: *Parser) Error!ast.IsolationLevel {
    if (try p.acceptWord("serializable")) return .serializable;
    if (try p.acceptWords(&.{ "repeatable", "read" })) return .repeatable_read;
    try p.expectWord("read");
    if (try p.acceptWord("committed")) return .read_committed;
    try p.expectWord("uncommitted");
    return .read_uncommitted;
}

// Settings

fn set(p: *Parser, pos: u32) Error!Kind {
    if (try p.acceptWord("constraints")) {
        const names: []const ast.Name = if (try p.acceptWord("all")) &.{} else try p.list(ast.Name, Parser.qualifiedName);
        const deferred = try p.acceptWord("deferred");
        if (!deferred) try p.expectWord("immediate");
        return .{ .set_constraints = .{ .names = names, .deferred = deferred } };
    }
    if (try p.acceptWords(&.{ "session", "characteristics", "as", "transaction" })) {
        return .{ .set_transaction = .{ .session = true, .modes = try transactionModes(p, true) } };
    }
    var s: ast.Set = .{ .pos = pos, .name = undefined, .values = null };
    if (try p.acceptWord("local")) {
        s.scope = .local;
    } else if (try p.isWord("session") and (try p.peekAt(1)).kind != .operator and !try p.isWordAt(1, "to") and !try p.isWordAt(1, "authorization")) {
        _ = try p.take();
    }
    if (try p.acceptWord("transaction")) {
        if (try p.isWord("snapshot")) return p.unsupported("SET TRANSACTION SNAPSHOT");
        return .{ .set_transaction = .{ .session = false, .modes = try transactionModes(p, true) } };
    }

    const Special = enum { schema, names, role };
    const next = try p.peekAt(1);
    const is_special = next.kind != .operator and !next.isKeyword("to") and next.kind != .dot;
    if (is_special) if (try p.acceptOneOf(Special)) |special| {
        s.name = switch (special) {
            .schema => "search_path",
            .names => "client_encoding",
            .role => "role",
        };
        if (special == .names and try endsStatementAt(p, 0) or try p.acceptWord("default")) return .{ .set = s };
        const value = if (special == .role and !try p.is(.string)) try roleOrNone(p) else try p.string();
        s.values = try p.dupe([]const u8, &.{value});
        return .{ .set = s };
    };
    if (try p.acceptWords(&.{ "session", "authorization" })) {
        s.name = "session_authorization";
        if (try p.acceptWord("default")) return .{ .set = s };
        const value = if (try p.is(.string)) try p.string() else try p.roleName();
        s.values = try p.dupe([]const u8, &.{value});
        return .{ .set = s };
    }
    if (try p.acceptWords(&.{ "time", "zone" })) {
        s.name = "timezone";
        if (try p.acceptWord("default") or try p.acceptWord("local")) return .{ .set = s };
        if (try p.isWord("interval")) return p.unsupported("SET TIME ZONE INTERVAL");
        s.values = try p.dupe([]const u8, &.{try parse_ddl.optionValue(p)});
        return .{ .set = s };
    }

    s.name = try settingName(p, false);
    if (!try p.acceptWord("to")) try p.expectOperator("=");
    if (try p.acceptWord("default")) return .{ .set = s };
    s.values = try p.list([]const u8, parse_ddl.optionValue);
    return .{ .set = s };
}

fn roleOrNone(p: *Parser) Error![]const u8 {
    return if (try p.isWord("none")) p.label() else p.roleName();
}

/// The name of a setting. SHOW and RESET know some more, such as ALL and TIME ZONE.
fn settingName(p: *Parser, has_special: bool) Error![]const u8 {
    if (has_special) {
        if (try p.isWord("all")) return p.label();
        if (try p.acceptWords(&.{ "time", "zone" })) return "timezone";
        if (try p.acceptWords(&.{ "transaction", "isolation", "level" })) return "transaction_isolation";
        if (try p.acceptWords(&.{ "session", "authorization" })) return "session_authorization";
    }
    var name = try p.columnId();
    while (try p.accept(.dot)) name = try p.concat(&.{ name, ".", try p.columnId() });
    return name;
}

// EXPLAIN, COPY, VACUUM

/// `name [value]`, as in EXPLAIN and VACUUM.
fn wordOption(p: *Parser) Error!ast.Option {
    const pos = try p.position();
    const name = try p.label();
    const next = (try p.peek()).kind;
    return .{ .pos = pos, .name = name, .value = if (next == .comma or next == .right_paren) null else try parse_ddl.optionValue(p) };
}

fn explain(p: *Parser, pos: u32) Error!Kind {
    var options: std.ArrayList(ast.Option) = .empty;
    if (try p.is(.left_paren) and !try parse_query.startsQueryAt(p, 1)) {
        options.appendSlice(p.arena, try p.parenthesized(ast.Option, wordOption)) catch return p.diag.outOfMemory();
    } else {
        if (try p.acceptWord("analyze") or try p.acceptWord("analyse")) {
            try p.append(ast.Option, &options, .{ .pos = pos, .name = "analyze", .value = null });
        }
        if (try p.acceptWord("verbose")) try p.append(ast.Option, &options, .{ .pos = pos, .name = "verbose", .value = null });
    }
    const start = try p.position();
    const s = try parser_file.statement(p);
    switch (s.kind) {
        .select, .insert, .update, .delete, .merge, .create_table_as, .execute, .declare_cursor, .refresh_view => {},
        else => return p.failAt(.syntax_error, start, "EXPLAIN does not support this statement", .{}),
    }
    return .{ .explain = .{ .options = options.items, .statement = try p.create(ast.Statement, s) } };
}

fn copy(p: *Parser) Error!*const ast.Copy {
    var c: ast.Copy = .{ .source = undefined, .from = false, .file = null, .options = &.{} };
    if (try p.accept(.left_paren)) {
        const start = try p.position();
        const s = try parser_file.statement(p);
        switch (s.kind) {
            .select, .insert, .update, .delete, .merge => {},
            else => return p.failAt(.syntax_error, start, "COPY requires a query", .{}),
        }
        try p.expect(.right_paren);
        c.source = .{ .query = try p.create(ast.Statement, s) };
        try p.expectWord("to");
    } else {
        const name = try p.qualifiedName();
        c.source = .{ .table = .{ .name = name, .columns = try p.optionalColumns() } };
        c.from = try p.acceptWord("from");
        if (!c.from) try p.expectWord("to");
    }
    if (try p.isWord("program")) return p.unsupported("COPY with a program");
    if (try p.is(.string)) {
        c.file = try p.string();
    } else if (!try p.acceptWord("stdin") and !try p.acceptWord("stdout")) return p.unexpected();

    _ = try p.acceptWord("with");
    c.options = if (try p.is(.left_paren)) try p.parenthesized(ast.Copy.CopyOption, copyOption) else try oldCopyOptions(p);
    if (c.from) c.where = try parse_query.where(p);
    return p.create(ast.Copy, c);
}

fn copyOption(p: *Parser) Error!ast.Copy.CopyOption {
    const pos = try p.position();
    var o: ast.Copy.CopyOption = .{ .pos = pos, .name = try p.label() };
    switch ((try p.peek()).kind) {
        .comma, .right_paren => {},
        .left_paren => o.columns = try p.optionalColumns(),
        else => o.value = if (try p.acceptOperator("*")) "*" else try parse_ddl.optionValue(p),
    }
    return o;
}

/// Options without parentheses, from before PostgreSQL 9.0: `CSV HEADER DELIMITER ';'`.
fn oldCopyOptions(p: *Parser) Error![]const ast.Copy.CopyOption {
    const Word = enum { binary, csv, freeze, header, delimiter, null, quote, escape, encoding, force };
    var options: std.ArrayList(ast.Copy.CopyOption) = .empty;
    while (true) {
        const pos = try p.position();
        const word = try p.acceptOneOf(Word) orelse return options.items;
        var o: ast.Copy.CopyOption = .{ .pos = pos, .name = @tagName(word) };
        switch (word) {
            .binary, .csv => {
                o.name = "format";
                o.value = @tagName(word);
            },
            .freeze, .header => {},
            .delimiter, .null, .quote, .escape => {
                _ = try p.acceptWord("as");
                o.value = try p.string();
            },
            .encoding => o.value = try p.string(),
            .force => {
                if (try p.acceptWord("quote")) {
                    o.name = "force_quote";
                } else {
                    o.name = if (try p.acceptWord("not")) "force_not_null" else "force_null";
                    try p.expectWord("null");
                }
                if (try p.acceptOperator("*")) o.value = "*" else o.columns = try p.list([]const u8, Parser.columnId);
            },
        }
        try p.append(ast.Copy.CopyOption, &options, o);
    }
}

const VacuumTable = std.meta.Child(@FieldType(ast.Vacuum, "tables"));

fn vacuum(p: *Parser, analyze_only: bool) Error!*const ast.Vacuum {
    var options: std.ArrayList(ast.Option) = .empty;
    if (try p.is(.left_paren)) {
        options.appendSlice(p.arena, try p.parenthesized(ast.Option, wordOption)) catch return p.diag.outOfMemory();
    } else for ([_][]const u8{ "full", "freeze", "verbose", "analyze" }) |word| {
        if (analyze_only and !std.mem.eql(u8, word, "verbose")) continue;
        const pos = try p.position();
        if (try p.acceptWord(word)) try p.append(ast.Option, &options, .{ .pos = pos, .name = word, .value = null });
    }
    const tables = if (try endsStatementAt(p, 0)) &.{} else try p.list(VacuumTable, vacuumTable);
    return p.create(ast.Vacuum, .{ .analyze_only = analyze_only, .options = options.items, .tables = tables });
}

fn vacuumTable(p: *Parser) Error!VacuumTable {
    const name = try p.qualifiedName();
    return .{ .name = name, .columns = try p.optionalColumns() };
}

fn lock(p: *Parser) Error!Kind {
    _ = try p.acceptWord("table");
    const tables = try p.list(ast.TableTarget, parse_ddl.tableTarget);
    var mode: []const u8 = "access exclusive";
    if (try p.acceptWord("in")) {
        const modes = [_][]const []const u8{
            &.{ "access", "share" },
            &.{ "row", "share" },
            &.{ "row", "exclusive" },
            &.{ "share", "update", "exclusive" },
            &.{ "share", "row", "exclusive" },
            &.{"share"},
            &.{"exclusive"},
            &.{ "access", "exclusive" },
        };
        mode = for (modes) |words| {
            if (try p.acceptWords(words)) break std.mem.join(p.arena, " ", words) catch return p.diag.outOfMemory();
        } else return p.unexpected();
        try p.expectWord("mode");
    }
    return .{ .lock = .{ .tables = tables, .mode = mode, .nowait = try p.acceptWord("nowait") } };
}

// Prepared statements and cursors

fn prepare(p: *Parser) Error!Kind {
    if (try p.acceptWord("transaction")) return .{ .transaction = .{ .prepare = try p.string() } };
    const name = try p.columnId();
    const types: []const ast.TypeName = if (try p.is(.left_paren)) try p.parenthesized(ast.TypeName, parse_expr.typeName) else &.{};
    try p.expectWord("as");
    const start = try p.position();
    const s = try parser_file.statement(p);
    switch (s.kind) {
        .select, .insert, .update, .delete, .merge => {},
        else => return p.failAt(.syntax_error, start, "PREPARE does not support this statement", .{}),
    }
    return .{ .prepare = .{
        .name = name,
        .types = types,
        .statement = try p.create(ast.Statement, s),
        .source = p.lexer.source[start..p.last_end],
    } };
}

fn declareCursor(p: *Parser) Error!*const ast.DeclareCursor {
    var c: ast.DeclareCursor = .{ .name = try p.columnId(), .query = undefined };
    while (true) {
        if (try p.acceptWord("binary")) {
            c.binary = true;
        } else if (try p.acceptWord("insensitive")) {
            c.insensitive = true;
        } else if (try p.acceptWords(&.{ "no", "scroll" })) {
            c.scroll = false;
        } else if (try p.acceptWord("scroll")) {
            c.scroll = true;
        } else if (!try p.acceptWord("asensitive")) break;
    }
    try p.expectWord("cursor");
    c.with_hold = try p.acceptWords(&.{ "with", "hold" });
    if (!c.with_hold) _ = try p.acceptWords(&.{ "without", "hold" });
    try p.expectWord("for");
    if (!try parse_query.startsQuery(p)) return p.unexpected();
    c.query = try parse_query.query(p);
    return p.create(ast.DeclareCursor, c);
}

fn fetch(p: *Parser, move: bool) Error!ast.Fetch {
    const Word = enum { next, prior, first, last, absolute, relative, forward, backward, all };
    const Direction = @FieldType(ast.Fetch, "direction");
    var direction: Direction = .{ .relative_count = 1 };
    // Each word may also be the name of the cursor.
    const is_name = try endsStatementAt(p, 1);
    if (!is_name) {
        if (try p.acceptOneOf(Word)) |word| switch (word) {
            .next => {},
            .prior => direction = .{ .relative_count = -1 },
            .first => direction = .first,
            .last => direction = .last,
            .absolute => direction = .{ .absolute = try p.smallInteger(i64) },
            .relative => direction = .{ .relative = try p.smallInteger(i64) },
            .all => direction = .all_forward,
            .forward, .backward => {
                const forward = word == .forward;
                if (try p.acceptWord("all")) {
                    direction = if (forward) .all_forward else .all_backward;
                } else {
                    const is_count = try p.is(.integer) or try p.is(.operator);
                    const count = if (is_count) try p.smallInteger(i32) else 1;
                    direction = .{ .relative_count = if (forward) count else -@as(i64, count) };
                }
            },
        } else if (try p.is(.integer) or try p.is(.operator)) {
            direction = .{ .relative_count = try p.smallInteger(i32) };
        }
        if (!try p.acceptWord("from")) _ = try p.acceptWord("in");
    }
    return .{ .cursor = try p.columnId(), .move = move, .direction = direction };
}
