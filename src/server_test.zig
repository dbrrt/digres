//! Tests of the whole server through its sockets.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const testing = std.testing;
const access = @import("access.zig");
const Config = @import("config.zig").Config;
const credentials = @import("credentials.zig");
const Database = @import("database.zig").Database;
const Diagnostics = @import("diag.zig").Diagnostics;
const DirFiles = @import("files.zig").DirFiles;
const Logger = @import("log.zig").Logger;
const Server = @import("server.zig").Server;
const TestClient = @import("scram.zig").TestClient;

const io = testing.io;

pub const Fixture = struct {
    tmp: testing.TmpDir,
    config: Config,
    diag: Diagnostics,
    log_writer: Io.Writer.Discarding,
    logger: Logger,
    files: DirFiles,
    database: Database,
    server: Server,
    is_running: bool,
    path_buffer: [std.fs.max_path_bytes]u8,
    path: []const u8,

    pub fn init(f: *Fixture, access_rules: []const u8, settings: []const [2][]const u8) !void {
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.config = .init(io, testing.allocator);
        errdefer f.config.deinit();
        f.diag = .init(testing.allocator);
        errdefer f.diag.deinit();
        f.log_writer = .init(&.{});
        f.logger = .{ .io = io, .writer = &f.log_writer.writer };
        const directory = f.path_buffer[0..try f.tmp.dir.realPath(io, &f.path_buffer)];
        try f.config.set(&f.diag, "listen_address", "", .file);
        try f.config.set(&f.diag, "unix_socket_directory", directory, .file);
        for (settings) |setting| try f.config.set(&f.diag, setting[0], setting[1], .flag);
        const suffix = try std.fmt.bufPrint(f.path_buffer[directory.len..], "/.s.PGSQL.{d}", .{f.config.getInteger("port")});
        f.path = f.path_buffer[0 .. directory.len + suffix.len];
        f.files = .{ .io = io, .dir = f.tmp.dir };
        try Database.create(io, testing.allocator, &f.diag, f.files.files(), .{});
        try f.openDatabase();
        errdefer f.database.close();
        try f.server.start(&f.diag, f.options(access_rules));
        f.is_running = true;
    }

    fn openDatabase(f: *Fixture) !void {
        try f.database.open(io, testing.allocator, &f.diag, f.files.files(), .{ .cache_size = 1 << 20 });
    }

    fn restart(f: *Fixture, how: enum { clean, killed }) !void {
        f.stop();
        if (how == .clean) try f.database.checkpoint(&f.diag);
        f.database.close();
        try f.openDatabase();
        try f.server.start(&f.diag, f.options(access.default_file));
        f.is_running = true;
    }

    fn options(f: *Fixture, access_rules: []const u8) Server.Options {
        return .{
            .io = io,
            .gpa = testing.allocator,
            .config = &f.config,
            .logger = &f.logger,
            .dir = f.tmp.dir,
            .database = &f.database,
            .access_rules = access_rules,
        };
    }

    fn stop(f: *Fixture) void {
        f.server.stop();
        f.is_running = false;
    }

    pub fn deinit(f: *Fixture) void {
        if (f.is_running) f.stop();
        f.database.close();
        f.diag.deinit();
        f.config.deinit();
        f.tmp.cleanup();
    }

    fn connect(f: *Fixture, c: *Client) !void {
        c.init(try (try net.UnixAddress.init(f.path)).connect(io));
    }

    pub fn login(f: *Fixture, c: *Client) !void {
        try f.connect(c);
        errdefer c.close();
        try c.start(&.{ "user", "ann", "database", "postgres" });
        _ = try c.reply();
    }
};

/// Sends messages and turns the replies into short texts.
pub const Client = struct {
    stream: net.Stream,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    read_buffer: [4096]u8,
    write_buffer: [4096]u8,
    arena: std.heap.ArenaAllocator,
    key: [8]u8,

    pub fn init(c: *Client, stream: net.Stream) void {
        c.stream = stream;
        c.reader = stream.reader(io, &c.read_buffer);
        c.writer = stream.writer(io, &c.write_buffer);
        c.arena = .init(testing.allocator);
    }

    pub fn close(c: *Client) void {
        c.stream.close(io);
        c.arena.deinit();
    }

    fn start(c: *Client, parameters: []const []const u8) !void {
        var len: u32 = 9;
        for (parameters) |p| len += @intCast(p.len + 1);
        const w = &c.writer.interface;
        try w.writeInt(u32, len, .big);
        try w.writeInt(u32, 3 << 16, .big);
        for (parameters) |p| {
            try w.writeAll(p);
            try w.writeByte(0);
        }
        try w.writeByte(0);
        try w.flush();
    }

    pub fn send(c: *Client, kind: u8, body: []const u8) !void {
        const w = &c.writer.interface;
        try w.writeByte(kind);
        try w.writeInt(u32, @intCast(body.len + 4), .big);
        try w.writeAll(body);
        try w.flush();
    }

    const Message = struct { kind: u8, body: []const u8 };

    fn read(c: *Client) !Message {
        const r = &c.reader.interface;
        const kind = try r.takeByte();
        const len = try r.takeInt(u32, .big);
        const body = try c.arena.allocator().alloc(u8, len - 4);
        try r.readSliceAll(body);
        return .{ .kind = kind, .body = body };
    }

    /// Everything up to ReadyForQuery, or up to the end of the connection.
    pub fn reply(c: *Client) ![]const u8 {
        var text: Io.Writer.Allocating = .init(c.arena.allocator());
        const w = &text.writer;
        while (true) {
            const message = c.read() catch |err| switch (err) {
                error.EndOfStream => {
                    try w.writeAll("closed");
                    return text.written();
                },
                else => return err,
            };
            const body = message.body;
            switch (message.kind) {
                'Z' => {
                    try w.print("{c}", .{body[0]});
                    return text.written();
                },
                'K' => c.key = body[0..8].*,
                'C' => try w.print("{s}; ", .{body[0 .. body.len - 1]}),
                'D' => {
                    var rest = body[2..];
                    while (rest.len > 0) {
                        const len = std.mem.readInt(i32, rest[0..4], .big);
                        rest = rest[4..];
                        if (len < 0) {
                            try w.writeAll("null ");
                            continue;
                        }
                        try w.print("{s} ", .{rest[0..@intCast(len)]});
                        rest = rest[@intCast(len)..];
                    }
                },
                'E', 'N' => {
                    var fields = std.mem.splitScalar(u8, body, 0);
                    while (fields.next()) |field| if (field.len > 0) switch (field[0]) {
                        'S', 'C' => try w.print("{s} ", .{field[1..]}),
                        'P' => try w.print("at {s} ", .{field[1..]}),
                        else => {},
                    };
                },
                'S' => {
                    const end = std.mem.indexOfScalar(u8, body, 0).?;
                    // The ones at login are many.
                    if (std.mem.eql(u8, body[0..end], "application_name")) try w.print("[{s}] ", .{body[end + 1 .. body.len - 1]});
                },
                'T' => {},
                else => try w.print("{c} ", .{message.kind}),
            }
        }
    }

    pub fn query(c: *Client, text: []const u8) ![]const u8 {
        try c.send('Q', try std.mem.concat(c.arena.allocator(), u8, &.{ text, "\x00" }));
        return c.reply();
    }

    pub fn expect(c: *Client, expected: []const u8, text: []const u8) !void {
        try testing.expectEqualStrings(expected, try c.query(text));
    }
};

test "queries, errors and settings" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{});
    defer f.deinit();
    var c: Client = undefined;
    try f.connect(&c);
    defer c.close();
    // Encryption is refused first.
    try c.writer.interface.writeAll("\x00\x00\x00\x08\x04\xd2\x16\x2f");
    try c.writer.interface.flush();
    try testing.expectEqual('N', try c.reader.interface.takeByte());
    try c.start(&.{ "user", "ann", "database", "postgres", "application_name", "t", "options", "-c statement_timeout=1min --search-path=a\\ b" });
    try testing.expectEqualStrings("R [t] I", try c.reply());

    try c.expect("1 SELECT 1; I", "SELECT 1");
    try c.expect("null x t ann postgres SELECT 1; I", "SELECT null, 'x', true, current_user, current_catalog");
    try c.expect("I I", ";");
    try c.expect("ERROR 42601 at 11 I", "SELECT 1 +");
    try c.expect("ERROR 22021 I", "SELECT '\xff'");
    try c.expect("1 SELECT 1; ERROR 42703 at 18 I", "SELECT 1; SELECT nope");
    try c.expect("1min SHOW; I", "SHOW statement_timeout");
    try c.expect("a b SHOW; I", "SHOW search_path");

    try c.expect("SET; [x] I", "SET application_name = x");
    try c.expect("SET; 1 SELECT 1; ERROR 42703 at 44 I", "SET application_name = y; SELECT 1; SELECT nope");
    try c.expect("x SHOW; I", "SHOW application_name");
    try c.expect("WARNING 25P01 SET; I", "SET LOCAL application_name = y");
    try c.expect("SET; a, \"B c\" SHOW; I", "SET search_path = a, \"B c\"; SHOW search_path");
    try c.expect("ERROR 22023 I", "SET application_name = a, b");
    try c.expect("ERROR 42704 I", "SHOW nope");
    try c.expect("ERROR 22023 I", "SET ROLE nope");
    try c.expect("SET; SET; RESET; I", "SET ROLE ann; SET SESSION AUTHORIZATION DEFAULT; RESET ROLE");

    try c.expect("BEGIN; SET; [y] T", "BEGIN; SET application_name = y");
    // The error undoes the settings, not the end of the block.
    try c.expect("ERROR 25001 [x] E", "DISCARD ALL");
    try c.expect("ERROR 25P02 E", "SELECT 1");
    try c.expect("ROLLBACK; I", "COMMIT");
    try c.expect("DISCARD ALL; [t] I", "DISCARD ALL");
    try c.expect("ERROR 0A000 I", "CREATE VIEW v AS SELECT 1");

    // Messages of the extended protocol are skipped up to Sync.
    try c.send('P', "\x00SELECT 1\x00\x00\x00");
    try c.send('D', "S\x00");
    try c.send('S', "");
    try testing.expectEqualStrings("ERROR 0A000 I", try c.reply());
    try c.send('c', "");
    try c.expect("1 SELECT 1; I", "SELECT 1");
    try c.send('?', "");
    try testing.expectEqualStrings("FATAL 08P01 closed", try c.reply());
}

test "tables survive restarts" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{});
    defer f.deinit();
    {
        var c: Client = undefined;
        try f.login(&c);
        defer c.close();
        try c.expect("CREATE TABLE; INSERT 0 2; I", "CREATE TABLE t (a int, b text); INSERT INTO t VALUES (1, 'x'), (2, NULL)");
        try c.expect("CREATE TABLE; DROP TABLE; I", "CREATE TABLE gone (a int); DROP TABLE gone");
        try c.expect("NOTICE 00000 DROP TABLE; I", "DROP TABLE IF EXISTS gone");
        try c.expect("SET; DROP TABLE; RESET; I", "SET client_min_messages = warning; DROP TABLE IF EXISTS gone; RESET client_min_messages");
        try c.expect("BEGIN; ERROR 25006 E", "BEGIN READ ONLY; INSERT INTO t VALUES (3)");
        try c.expect("ROLLBACK; I", "ROLLBACK");
        try c.expect("BEGIN; UPDATE 1; ROLLBACK; I", "BEGIN; UPDATE t SET b = 'z' WHERE a = 1; ROLLBACK");
        try c.expect("UPDATE 1; ERROR 22012 I", "UPDATE t SET a = 4 WHERE a = 2; SELECT 1 / 0");
        try c.expect("BEGIN; UPDATE 1; UPDATE 1; COMMIT; I", "BEGIN; UPDATE t SET b = 'y' WHERE a = 1; UPDATE t SET a = 3 WHERE a = 2; COMMIT");
        try c.expect("SET; 1e+20 \\001 SELECT 1; I", "SET bytea_output = escape; SELECT 1e20::float8, '\\x01'::bytea");
    }
    for ([_]u64{ 0, 1 }) |expected| {
        try f.restart(if (expected == 0) .clean else .killed);
        try testing.expectEqual(expected, @min(1, f.database.replayed_count));
        var c: Client = undefined;
        try f.login(&c);
        defer c.close();
        try c.expect("1 y 3 null SELECT 2; I", "SELECT * FROM t ORDER BY a");
        try c.expect("CREATE TABLE; INSERT 0 1; DELETE 1; I", "CREATE TABLE v (a int); INSERT INTO v VALUES (1); DELETE FROM v");
        try c.expect("DROP TABLE; I", "DROP TABLE v");
    }
    var c: Client = undefined;
    try f.login(&c);
    defer c.close();
    try c.expect("ERROR 42P01 at 15 I", "SELECT * FROM gone");
    try c.expect("CREATE TABLE; INSERT 0 2; 2 SELECT 1; I", "CREATE TABLE u (a int); INSERT INTO u SELECT a FROM t; SELECT count(*) FROM u");
}

test "logins that are refused" {
    var f: Fixture = undefined;
    try f.init("local all eve reject\nlocal all all trust\n", &.{});
    defer f.deinit();
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ "FATAL 28000 closed", &.{} },
        .{ "FATAL 28000 closed", &.{ "user", "eve", "database", "postgres" } },
        .{ "FATAL 3D000 closed", &.{ "user", "ann" } },
        .{ "FATAL 42704 closed", &.{ "user", "ann", "database", "postgres", "nope", "1" } },
        .{ "FATAL 55P02 closed", &.{ "user", "ann", "database", "postgres", "options", "-c port=1" } },
        .{ "FATAL 42601 closed", &.{ "user", "ann", "database", "postgres", "options", "-x" } },
        .{ "FATAL 0A000 closed", &.{ "user", "ann", "database", "postgres", "replication", "true" } },
    };
    for (cases) |case| {
        var c: Client = undefined;
        try f.connect(&c);
        defer c.close();
        try c.start(case[1]);
        try testing.expectEqualStrings(case[0], try c.reply());
    }
}

test "passwords" {
    var f: Fixture = undefined;
    try f.init("local all all scram-sha-256\n", &.{});
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const users = try credentials.withPassword(&f.diag, io, arena.allocator(), "", "ann", "secret");
    try f.tmp.dir.writeFile(io, .{ .sub_path = credentials.file_name, .data = users });

    const cases = [_][3][]const u8{
        .{ "ann", "secret", "R R [] I" },
        .{ "ann", "wrong", "FATAL 28P01 closed" },
        .{ "bob", "secret", "FATAL 28P01 closed" },
    };
    for (cases) |case| {
        var c: Client = undefined;
        try f.connect(&c);
        defer c.close();
        const scram: TestClient = .{ .arena = arena.allocator(), .password = case[1] };
        try c.start(&.{ "user", case[0], "database", "postgres" });
        try testing.expectEqual('R', (try c.read()).kind);
        try c.send('p', try scram.first());
        try c.send('p', try scram.final((try c.read()).body[4..]));
        try testing.expectEqualStrings(case[2], try c.reply());
    }
}

test "a query is canceled from another connection or by its timeout" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{});
    defer f.deinit();
    var c: Client = undefined;
    try f.login(&c);
    defer c.close();
    try c.expect("SET; ERROR 57014 I", "SET statement_timeout = 20; SELECT pg_sleep(60)");

    try c.send('Q', "SELECT pg_sleep(60)\x00");
    // The query may not have begun yet, and then a request has no effect.
    var future = try io.concurrent(Client.reply, .{&c});
    for (0..200) |_| {
        for ([_]u8{ 1, 0 }) |wrong| {
            var other: Client = undefined;
            try f.connect(&other);
            defer other.close();
            try other.writer.interface.writeAll("\x00\x00\x00\x10\x04\xd2\x16\x2e");
            var key = c.key;
            key[7] ^= wrong;
            try other.writer.interface.writeAll(&key);
            try other.writer.interface.flush();
            try testing.expectEqualStrings("closed", try other.reply());
        }
        if (f.server.registry.count() == 1) break;
    }
    try testing.expectEqualStrings("ERROR 57014 I", try future.await(io));
    try c.expect("1 SELECT 1; I", "SELECT 1");
}

test "limits on the number of sessions and their idle time" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{ .{ "max_connections", "1" }, .{ "authentication_timeout", "50" } });
    defer f.deinit();
    var c: Client = undefined;
    try f.login(&c);
    defer c.close();
    {
        var other: Client = undefined;
        try f.connect(&other);
        defer other.close();
        try other.start(&.{ "user", "ann", "database", "postgres" });
        try testing.expectEqualStrings("FATAL 53300 closed", try other.reply());
    }
    {
        // Says nothing.
        var other: Client = undefined;
        try f.connect(&other);
        defer other.close();
        try testing.expectEqualStrings("closed", try other.reply());
    }
    try c.expect("SET; SET; BEGIN; T", "SET idle_in_transaction_session_timeout = 20; SET idle_session_timeout = '1h'; BEGIN");
    try testing.expectEqualStrings("FATAL 25P03 closed", try c.reply());

    // The place is free again once the session is gone.
    while (f.server.registry.count() > 0) try io.sleep(.fromMilliseconds(1), .awake);
    var next: Client = undefined;
    try f.login(&next);
    defer next.close();
    try next.expect("SET; I", "SET idle_session_timeout = 20");
    try testing.expectEqualStrings("FATAL 57P05 closed", try next.reply());
}

test "stopping waits for running queries, within limits" {
    for ([_][3][]const u8{
        .{ "60s", "SELECT pg_sleep(0.1)\x00", " SELECT 1; IFATAL 57P01 closed" },
        .{ "20", "SELECT pg_sleep(60)\x00", "FATAL 57P01 closed" },
    }) |case| {
        var f: Fixture = undefined;
        try f.init(access.default_file, &.{.{ "shutdown_timeout", case[0] }});
        defer f.deinit();
        var idle: Client = undefined;
        try f.login(&idle);
        defer idle.close();
        var busy: Client = undefined;
        try f.login(&busy);
        defer busy.close();
        try busy.send('Q', case[1]);
        try io.sleep(.fromMilliseconds(30), .awake);
        f.stop();
        try testing.expectEqualStrings("FATAL 57P01 closed", try idle.reply());
        const first = try busy.reply();
        const second = if (std.mem.endsWith(u8, first, "closed")) "" else try busy.reply();
        try testing.expectEqualStrings(case[2], try std.mem.concat(busy.arena.allocator(), u8, &.{ first, second }));
        // The socket is gone.
        try testing.expectError(error.FileNotFound, f.connect(&idle));
    }
}

test "200 clients at once" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{.{ "max_connections", "200" }});
    defer f.deinit();
    const clients = try testing.allocator.alloc(Client, 200);
    defer testing.allocator.free(clients);
    var count: usize = 0;
    defer for (clients[0..count]) |*c| c.close();
    for (clients) |*c| {
        try f.login(c);
        count += 1;
    }
    for (clients) |*c| try c.send('Q', "SELECT 1\x00");
    for (clients) |*c| try testing.expectEqualStrings("1 SELECT 1; I", try c.reply());
    try testing.expectEqual(200, f.server.registry.count());
    for (clients) |*c| try c.send('X', "");
    for (clients) |*c| try testing.expectEqualStrings("closed", try c.reply());
}

test "TCP, and one server per address" {
    var f: Fixture = undefined;
    var random: [2]u8 = undefined;
    // Another program may have taken the port.
    for (0..20) |i| {
        io.random(&random);
        const port = 20_000 + @as(u32, std.mem.readInt(u16, &random, .little)) % 10_000;
        var buffer: [8]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d}", .{port});
        if (f.init(access.default_file, &.{ .{ "listen_address", "127.0.0.1" }, .{ "port", text } })) break else |err| if (i == 19) return err;
    }
    defer f.deinit();
    const address: net.IpAddress = try .parse("127.0.0.1", @intCast(f.config.getInteger("port")));
    var c: Client = undefined;
    c.init(try address.connect(io, .{ .mode = .stream }));
    defer c.close();
    try c.start(&.{ "user", "ann", "database", "postgres" });
    _ = try c.reply();
    try c.expect("1 SELECT 1; I", "SELECT 1");

    var second: Server = undefined;
    try testing.expectError(error.SqlError, second.start(&f.diag, f.options(access.default_file)));
    try f.config.set(&f.diag, "listen_address", "", .flag);
    try testing.expectError(error.SqlError, second.start(&f.diag, f.options(access.default_file)));
}
