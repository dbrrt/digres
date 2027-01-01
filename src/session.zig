//! One client from its first packet to its last: login, then one query after another.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Stream = Io.net.Stream;
const ast = @import("ast.zig");
const config = @import("config.zig");
const Connection = @import("connection.zig").Connection;
const credentials = @import("credentials.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const Report = @import("diag.zig").Report;
const SqlError = @import("diag.zig").Error;
const SqlState = @import("diag.zig").SqlState;
const keywords = @import("keywords.zig");
const lifecycle = @import("lifecycle.zig");
const SessionLogger = @import("log.zig").SessionLogger;
const SessionMemory = @import("memory.zig").SessionMemory;
const parser = @import("parser.zig");
const protocol = @import("protocol.zig");
const Peer = @import("registry.zig").Peer;
const scram = @import("scram.zig");
const Server = @import("server.zig").Server;
const SessionSettings = @import("session_settings.zig").SessionSettings;
const statement_mod = @import("statement.zig");
const Transaction = @import("transaction.zig").Transaction;
const transaction_block = @import("transaction_block.zig");
const TransactionBlock = transaction_block.TransactionBlock;

/// The only one until there are more.
const database_name = "postgres";

const Error = SqlError || Io.Reader.Error || Io.Writer.Error;

const text_type = .{ .id = 25, .len = -1 };

/// Talks to a client until either side ends it, then closes the stream.
/// `address` is null for a Unix socket.
pub fn serve(server: *Server, stream: Stream, address: ?IpAddress) void {
    defer stream.close(server.io);
    var peer: Peer = .{ .stream = stream, .interrupt = .{ .io = server.io } };
    const is_known = if (server.registry.add(&peer)) true else |_| false;
    defer if (is_known) server.registry.remove(&peer);

    const session = server.gpa.create(Session) catch return;
    defer server.gpa.destroy(session);
    session.init(server, &peer, address);
    defer session.deinit();
    if (is_known) session.run() else session.sendFatal(.too_many_connections, "sorry, too many clients already");
}

const Session = struct {
    server: *Server,
    io: Io,
    peer: *Peer,
    address: ?IpAddress,
    logger: SessionLogger,
    diag: Diagnostics,
    memory: SessionMemory,
    settings: SessionSettings,
    tx: Transaction,
    block: TransactionBlock,
    connection: Connection,
    user: []const u8 = "",
    stage: enum { start, login, queries } = .start,
    read_buffer: [8 * 1024]u8,
    write_buffer: [8 * 1024]u8,

    fn init(s: *Session, server: *Server, peer: *Peer, address: ?IpAddress) void {
        s.* = .{
            .server = server,
            .io = server.io,
            .peer = peer,
            .address = address,
            .logger = server.logger.session(peer.key.process_id),
            .diag = .init(server.gpa),
            .memory = undefined,
            .tx = undefined,
            .settings = .init(server.gpa, server.io, server.config),
            .block = .{ .gpa = server.gpa, .settings = &s.settings, .tx = &s.tx },
            .connection = .init(server.io, peer.stream, &s.read_buffer, &s.write_buffer),
            .read_buffer = undefined,
            .write_buffer = undefined,
        };
        s.memory.init(server.gpa, @intCast(server.config.getInteger("query_memory_limit")));
        const database = server.database;
        s.tx.init(server.gpa, &database.catalog, &database.transactions, &database.locks, &peer.interrupt, @bitCast(peer.key.process_id));
    }

    fn deinit(s: *Session) void {
        s.block.deinit();
        s.tx.deinit();
        s.settings.deinit();
        s.memory.deinit();
        s.diag.deinit();
        s.* = undefined;
    }

    fn client(s: *Session) protocol.Backend {
        return .{ .writer = s.connection.writer() };
    }

    fn run(s: *Session) void {
        s.talk() catch |err| switch (err) {
            error.SqlError => {
                const report = s.diag.report.?;
                s.sendFatal(report.state, report.message);
            },
            // The client left, or the server asked for it.
            error.EndOfStream => if (s.isDraining()) s.sendShutdown(),
            error.ReadFailed => if (s.connection.is_timed_out) s.sendTimeout(),
            error.WriteFailed => {},
        };
        s.logger.log(.debug, "session ended", .{});
    }

    fn talk(s: *Session) Error!void {
        if (!try s.login()) return;
        var is_ready = true;
        while (true) {
            if (is_ready) try s.sendReady();
            is_ready = true;
            defer s.memory.endQuery();
            switch (try s.nextMessage()) {
                .query => |text| try s.query(text),
                .terminate => return,
                .sync => {},
                // The rest of a copy that failed. These get no answer.
                .flush, .copy_data, .copy_done, .copy_fail => is_ready = false,
                .parse, .bind, .describe, .execute, .close => {
                    try s.reportUnsupported("the extended query protocol is not supported yet");
                    try s.skipToSync();
                },
                .function_call => try s.reportUnsupported("function calls are not supported"),
                .password => return s.diag.fail(.protocol_violation, "unexpected password message", .{}),
            }
        }
    }

    fn isDraining(s: *const Session) bool {
        return s.peer.is_draining.load(.acquire);
    }

    fn sendFatal(s: *Session, state: SqlState, message: []const u8) void {
        s.logger.log(if (s.stage == .queries) .info else .warning, "session refused or ended", .{ .state = state, .message = message, .user = s.user });
        const old = s.diag.report;
        s.client().report(.{
            .severity = .fatal,
            .state = state,
            .message = message,
            .detail = if (old) |r| r.detail else null,
            .hint = if (old) |r| r.hint else null,
        }) catch return;
        s.connection.writer().flush() catch return;
    }

    fn sendShutdown(s: *Session) void {
        s.diag.clear();
        s.sendFatal(.admin_shutdown, "terminating connection due to administrator command");
    }

    fn sendTimeout(s: *Session) void {
        s.diag.clear();
        switch (s.stage) {
            // It may not even speak this protocol.
            .start => {},
            .login => s.sendFatal(.query_canceled, "canceling authentication due to timeout"),
            .queries => if (s.block.status() == .idle)
                s.sendFatal(.idle_session_timeout, "terminating connection due to idle-session timeout")
            else
                s.sendFatal(.idle_in_transaction_session_timeout, "terminating connection due to idle-in-transaction timeout"),
        }
    }

    // Login

    /// False if the connection was for something else, and is done.
    fn login(s: *Session) Error!bool {
        s.connection.setTimeout(s.server.config.getInteger("authentication_timeout"));
        var buffer: [protocol.max_startup_len]u8 = undefined;
        var refused_count: usize = 0;
        const start = while (true) switch (try protocol.readStartup(&s.connection.reader, &s.diag, &buffer)) {
            .ssl_request, .gss_request => {
                // One request for each kind of encryption.
                refused_count += 1;
                if (refused_count > 2) return s.diag.fail(.protocol_violation, "too many requests for encryption", .{});
                try s.connection.writer().writeByte('N');
                try s.connection.writer().flush();
            },
            .cancel => |key| {
                s.server.registry.cancel(key);
                return false;
            },
            .start => |start| break start,
        };
        s.stage = .login;

        if (start.minor_version > 0 or asksForExtensions(start)) try s.client().negotiateVersion(start);
        s.user = s.memory.session().dupe(u8, start.get("user") orelse "") catch return s.diag.outOfMemory();
        if (s.user.len == 0) {
            return s.diag.fail(.invalid_authorization_specification, "no user name specified in startup packet", .{});
        }
        const database = if (start.get("database")) |name| (if (name.len > 0) name else s.user) else s.user;

        try s.authenticate(database);
        if (!s.server.registry.startSession(s.peer)) {
            return s.diag.fail(.too_many_connections, "sorry, too many clients already", .{});
        }
        if (isReplication(start)) return s.diag.fail(.feature_not_supported, "replication is not supported", .{});
        if (!std.mem.eql(u8, database, database_name)) {
            return s.diag.fail(.invalid_catalog_name, "database \"{s}\" does not exist", .{database});
        }
        try s.applyStartSettings(start);

        try s.client().authenticationOk();
        try s.sendChangedSettings();
        try s.client().keyData(s.peer.key);
        s.stage = .queries;
        s.logger.log(.debug, "session started", .{ .user = s.user });
        return true;
    }

    fn asksForExtensions(start: protocol.Startup.Start) bool {
        var it = start.iterate();
        while (it.next()) |p| if (std.mem.startsWith(u8, p.name, "_pq_.")) return true;
        return false;
    }

    fn isReplication(start: protocol.Startup.Start) bool {
        const text = start.get("replication") orelse return false;
        return config.parseBoolean(text) orelse true;
    }

    fn authenticate(s: *Session, database: []const u8) Error!void {
        const method = s.server.rules.methodFor(.{ .address = s.address, .database = database, .user = s.user }) orelse .reject;
        switch (method) {
            .trust => {},
            .reject => return s.diag.fail(
                .invalid_authorization_specification,
                "the access rules do not let user \"{s}\" connect to database \"{s}\" from here",
                .{ s.user, database },
            ),
            .@"scram-sha-256" => try s.checkPassword(),
        }
    }

    fn checkPassword(s: *Session) Error!void {
        const arena = s.memory.query();
        defer s.memory.endQuery();
        // Without a password the login goes on as usual, so that it does not tell which users exist.
        const text = try lifecycle.readText(s.io, &s.diag, s.server.dir, credentials.file_name, arena);
        const verifier = try credentials.find(&s.diag, arena, text, s.user) orelse
            scram.Verifier.mock(arena, &s.server.login_secret, s.user) catch return s.diag.outOfMemory();
        var exchange: scram.Exchange = .{ .arena = arena, .diag = &s.diag, .verifier = verifier };

        try s.client().authenticationSasl(scram.mechanism);
        const first = try exchange.first(s.io, try s.readPassword(arena));
        try s.client().authenticationSaslContinue(first);
        const proof = try exchange.final(try s.readPassword(arena)) orelse
            return s.diag.fail(.invalid_password, "password authentication failed for user \"{s}\"", .{s.user});
        try s.client().authenticationSaslFinal(proof);
    }

    fn readPassword(s: *Session, arena: Allocator) Error![]const u8 {
        try s.connection.writer().flush();
        return switch (try protocol.readMessage(&s.connection.reader, &s.diag, arena, protocol.max_login_message_len)) {
            .password => |body| body,
            else => s.diag.fail(.protocol_violation, "expected a SASL response", .{}),
        };
    }

    /// Settings come from `options` first, then from the other parameters.
    fn applyStartSettings(s: *Session, start: protocol.Startup.Start) Error!void {
        if (start.get("options")) |text| try s.applyOptions(text);
        var it = start.iterate();
        while (it.next()) |p| {
            const others = [_][]const u8{ "user", "database", "options", "replication" };
            const is_other = std.mem.startsWith(u8, p.name, "_pq_.") or for (others) |name| {
                if (std.mem.eql(u8, p.name, name)) break true;
            } else false;
            if (!is_other) try s.settings.setDefault(&s.diag, p.name, p.value);
        }
        s.settings.setFixed("session_authorization", s.user);
    }

    /// `-c name=value` and `--name=value`, with a backslash before spaces that separate nothing.
    fn applyOptions(s: *Session, text: []const u8) Error!void {
        const arena = s.memory.query();
        defer s.memory.endQuery();
        var words: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (std.ascii.isWhitespace(text[i])) {
                i += 1;
                continue;
            }
            var word: std.ArrayList(u8) = .empty;
            while (i < text.len and !std.ascii.isWhitespace(text[i])) : (i += 1) {
                if (text[i] == '\\' and i + 1 < text.len) i += 1;
                word.append(arena, text[i]) catch return s.diag.outOfMemory();
            }
            words.append(arena, word.items) catch return s.diag.outOfMemory();
        }

        var n: usize = 0;
        while (n < words.items.len) : (n += 1) {
            const word = words.items[n];
            var setting: ?[]const u8 = null;
            if (std.mem.startsWith(u8, word, "--") or std.mem.startsWith(u8, word, "-c") and word.len > 2) {
                setting = word[2..];
            } else if (std.mem.eql(u8, word, "-c") and n + 1 < words.items.len) {
                n += 1;
                setting = words.items[n];
            }
            const assignment = setting orelse return s.invalidOption(word);
            const equals = std.mem.indexOfScalar(u8, assignment, '=') orelse return s.invalidOption(word);
            // PostgreSQL takes dashes for underscores here.
            const name = arena.dupe(u8, assignment[0..equals]) catch return s.diag.outOfMemory();
            std.mem.replaceScalar(u8, name, '-', '_');
            try s.settings.setDefault(&s.diag, name, assignment[equals + 1 ..]);
        }
    }

    fn invalidOption(s: *Session, word: []const u8) SqlError {
        return s.diag.fail(.syntax_error, "invalid command-line argument for server process: {s}", .{word});
    }

    // Queries

    fn sendChangedSettings(s: *Session) Error!void {
        while (s.settings.nextReport()) |index| {
            const value = config.formatValue(s.memory.query(), index, s.settings.current[index]) catch return s.diag.outOfMemory();
            try s.client().parameterStatus(config.definitions[index].name, value);
        }
        s.memory.endQuery();
    }

    fn sendReady(s: *Session) Error!void {
        try s.sendChangedSettings();
        try s.client().readyForQuery(s.block.status());
        try s.connection.writer().flush();
    }

    /// Waits for a message. The time limits end with its first byte.
    fn nextMessage(s: *Session) Error!protocol.Message {
        s.connection.setTimeout(if (s.block.status() == .idle)
            s.settings.getInteger("idle_session_timeout")
        else
            s.settings.getInteger("idle_in_transaction_session_timeout"));
        // What already arrived is left unread as well.
        if (s.isDraining()) return error.EndOfStream;
        _ = try s.connection.reader.peekByte();
        s.connection.setTimeout(0);
        return protocol.readMessage(&s.connection.reader, &s.diag, s.memory.query(), protocol.max_message_len);
    }

    /// Ignores what the client sent before it knew of the error.
    fn skipToSync(s: *Session) Error!void {
        try s.connection.writer().flush();
        while (true) {
            s.memory.endQuery();
            switch (try s.nextMessage()) {
                .sync => return,
                .terminate => return error.EndOfStream,
                else => {},
            }
        }
    }

    fn reportUnsupported(s: *Session, comptime message: []const u8) Error!void {
        s.diag.fail(.feature_not_supported, message, .{}) catch {};
        s.block.fail();
        try s.client().report(s.diag.report.?);
    }

    fn query(s: *Session, text: []const u8) Error!void {
        s.peer.interrupt.startQuery();
        s.runQuery(text) catch |err| {
            if (err != error.SqlError) return err;
            const report = s.diag.report.?;
            if (report.severity != .err) return err;
            s.logger.log(.debug, "statement failed", .{ .state = report.state, .message = report.message });
            s.block.fail();
            try s.client().report(report);
        };
        s.diag.clear();
    }

    fn runQuery(s: *Session, text: []const u8) Error!void {
        try checkEncoding(&s.diag, text);
        const statements = try parser.parse(&s.diag, s.memory.query(), text);
        if (statements.len == 0) try s.client().emptyQuery();
        for (statements, 1..) |statement, n| {
            s.peer.interrupt.startStatement(s.settings.getInteger("statement_timeout"));
            try s.peer.interrupt.check(&s.diag);
            try s.block.startStatement(&s.diag, statement.kind);
            const tag = try s.execute(statement.kind, text, statements.len > 1);
            // The client may rely on what it is told.
            if (n == statements.len) try s.block.endMessage(&s.diag);
            try s.client().commandComplete(tag);
        }
    }

    fn execute(s: *Session, kind: ast.Statement.Kind, source: []const u8, has_others: bool) Error![]const u8 {
        // Several statements in one message form a block of their own.
        const is_in_block = has_others or s.block.state == .explicit;
        switch (kind) {
            .select, .insert, .update, .delete, .create_table, .drop => {
                s.block.has_queried = true;
                return s.runStatement(kind, source);
            },
            .lock => {
                if (!is_in_block) try s.block.requireBlock(&s.diag, "LOCK TABLE");
                return s.runStatement(kind, source);
            },
            .vacuum => {
                if (is_in_block) return s.diag.fail(.active_sql_transaction, "VACUUM cannot run inside a transaction block", .{});
                return s.runStatement(kind, source);
            },
            .transaction => |transaction| {
                const outcome = try s.block.execute(&s.diag, transaction);
                if (outcome.warning) |warning| try s.sendNotice(warning);
                return outcome.tag;
            },
            .set => |set| {
                try s.setSetting(set, is_in_block);
                return "SET";
            },
            .set_transaction => |set| {
                if (set.session) {
                    try s.block.setDefaultModes(&s.diag, set.modes);
                } else if (is_in_block) {
                    try s.block.setModes(&s.diag, set.modes);
                } else {
                    try s.sendNotice(transaction_block.warning(.no_active_sql_transaction, "SET TRANSACTION can only be used in transaction blocks"));
                }
                return "SET";
            },
            .show => |name| {
                try s.show(name);
                return "SHOW";
            },
            .reset => |name| {
                if (std.mem.eql(u8, name, "all")) {
                    try s.settings.resetAll(&s.diag, s.block.depth());
                } else if (!isRole(name)) {
                    try s.settings.set(&s.diag, name, null, .session, s.block.depth());
                }
                return "RESET";
            },
            .discard => |what| switch (what) {
                .all => {
                    if (is_in_block) {
                        return s.diag.fail(.active_sql_transaction, "DISCARD ALL cannot run inside a transaction block", .{});
                    }
                    try s.settings.resetAll(&s.diag, s.block.depth());
                    return "DISCARD ALL";
                },
                // There is none of these yet.
                .plans => return "DISCARD PLANS",
                .sequences => return "DISCARD SEQUENCES",
                .temp => return "DISCARD TEMP",
            },
            else => return s.diag.fail(.feature_not_supported, "this statement is not supported yet", .{}),
        }
    }

    /// Runs a statement that works with tables, or a query.
    fn runStatement(s: *Session, kind: ast.Statement.Kind, source: []const u8) Error![]const u8 {
        s.tx.keeps_snapshot = !std.mem.endsWith(u8, s.settings.getString("transaction_isolation"), "committed");
        s.tx.owner.lock_timeout_ms = s.settings.getInteger("lock_timeout");
        s.tx.owner.deadlock_timeout_ms = s.settings.getInteger("deadlock_timeout");
        var context: statement_mod.Context = .{
            .gpa = s.memory.query_limit.allocator(),
            .rt = .{
                .diag = &s.diag,
                .arena = s.memory.query(),
                .interrupt = &s.peer.interrupt,
                .catalog = &s.tx.catalog,
                .user = s.user,
                .database = database_name,
                .process_id = s.peer.key.process_id,
                .extra_float_digits = @intCast(s.settings.getInteger("extra_float_digits")),
                .escapes_bytea = std.mem.eql(u8, s.settings.getString("bytea_output"), "escape"),
            },
            .tx = &s.tx,
            .search_path = s.settings.getString("search_path"),
            .is_read_only = s.settings.getBoolean("transaction_read_only"),
        };
        return statement_mod.run(&context, StatementClient{ .session = s }, kind, source);
    }

    const StatementClient = struct {
        session: *Session,

        pub fn rowDescription(c: StatementClient, columns: []const protocol.Column) statement_mod.Error!void {
            try c.session.client().rowDescription(columns);
        }

        pub fn dataRow(c: StatementClient, values: []const ?[]const u8) statement_mod.Error!void {
            try c.session.client().dataRow(values);
        }

        pub fn report(c: StatementClient, notice: Report) statement_mod.Error!void {
            try c.session.sendNotice(notice);
        }
    };

    /// Only the user that logged in exists, so changing the role can change nothing.
    fn isRole(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "role") or std.ascii.eqlIgnoreCase(name, "session_authorization");
    }

    fn setSetting(s: *Session, set: ast.Set, is_in_block: bool) Error!void {
        if (isRole(set.name)) {
            const role = (set.values orelse return)[0];
            const is_none = std.ascii.eqlIgnoreCase(set.name, "role") and std.mem.eql(u8, role, "none");
            if (is_none or std.mem.eql(u8, role, s.user)) return;
            return s.diag.fail(.invalid_parameter_value, "role \"{s}\" does not exist", .{role});
        }
        const text = if (set.values) |values| try s.joinValues(set.name, values) else null;
        if (set.scope == .local and !is_in_block) {
            return s.sendNotice(transaction_block.warning(.no_active_sql_transaction, "SET LOCAL can only be used in transaction blocks"));
        }
        try s.settings.set(&s.diag, set.name, text, if (set.scope == .local) .local else .session, s.block.depth());
    }

    fn joinValues(s: *Session, name: []const u8, values: []const []const u8) Error![]const u8 {
        const definition = config.definitions[try config.find(&s.diag, name)];
        if (definition.list == .none) {
            if (values.len == 1) return values[0];
            return s.diag.fail(.invalid_parameter_value, "SET {s} takes only one argument", .{definition.name});
        }
        var list: Io.Writer.Allocating = .init(s.memory.query());
        for (values, 0..) |value, i| {
            if (i > 0) list.writer.writeAll(", ") catch return s.diag.outOfMemory();
            const written = if (definition.list == .quoted) keywords.writeName(&list.writer, value) else list.writer.writeAll(value);
            written catch return s.diag.outOfMemory();
        }
        return list.written();
    }

    fn show(s: *Session, name: []const u8) Error!void {
        const arena = s.memory.query();
        if (std.mem.eql(u8, name, "all")) {
            try s.client().rowDescription(&.{ textColumn("name"), textColumn("setting"), textColumn("description") });
            for (config.definitions, s.settings.current, 0..) |definition, value, i| {
                const text = config.formatValue(arena, i, value) catch return s.diag.outOfMemory();
                try s.client().dataRow(&.{ definition.name, text, definition.description });
            }
            return;
        }
        const index = try config.find(&s.diag, name);
        const text = config.formatValue(arena, index, s.settings.current[index]) catch return s.diag.outOfMemory();
        try s.client().rowDescription(&.{textColumn(config.definitions[index].name)});
        try s.client().dataRow(&.{text});
    }

    fn textColumn(name: []const u8) protocol.Column {
        return .{ .name = name, .type_id = text_type.id, .type_len = text_type.len };
    }

    /// A warning or a notice, if the client wants it.
    fn sendNotice(s: *Session, notice: Report) statement_mod.Error!void {
        const min_level = s.settings.getString("client_min_messages");
        if (std.mem.eql(u8, min_level, "error")) return;
        if (notice.severity == .notice and std.mem.eql(u8, min_level, "warning")) return;
        try s.client().report(notice);
    }
};

fn checkEncoding(diag: *Diagnostics, text: []const u8) SqlError!void {
    if (std.unicode.utf8ValidateSlice(text)) return;
    var i: usize = 0;
    while (true) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const sequence = text[i..@min(i + len, text.len)];
        if (sequence.len == len and std.unicode.utf8ValidateSlice(sequence)) {
            i += len;
            continue;
        }
        var buffer: [4 * 5]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        for (sequence, 0..) |byte, n| w.print("{s}0x{x:0>2}", .{ if (n == 0) "" else " ", byte }) catch unreachable;
        return diag.fail(.character_not_in_repertoire, "invalid byte sequence for encoding \"UTF8\": {s}", .{w.buffered()});
    }
}

test "the bad bytes of a text are named" {
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    try checkEncoding(&diag, "aé€😀");
    for ([_][2][]const u8{ .{ "é\xff", "0xff" }, .{ "a\xe2\x28\xa1b", "0xe2 0x28 0xa1" }, .{ "\xf0\x9f", "0xf0 0x9f" } }) |case| {
        try std.testing.expectError(error.SqlError, checkEncoding(&diag, case[0]));
        try std.testing.expect(std.mem.endsWith(u8, diag.report.?.message, case[1]));
    }
}
