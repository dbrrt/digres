//! Compares what sessions see and do to each other with PostgreSQL, see
//! tools/generate_isolation_results.py.

const std = @import("std");
const testing = std.testing;
const access = @import("access.zig");
const Client = @import("server_test.zig").Client;
const Fixture = @import("server_test.zig").Fixture;
const Locks = @import("locks.zig").Locks;

const io = testing.io;

fn waiterCount(locks: *Locks) usize {
    locks.mutex.lockUncancelable(io);
    defer locks.mutex.unlock(io);
    var count: usize = 0;
    var all = locks.all.valueIterator();
    while (all.next()) |lock| count += lock.queue.items.len;
    return count;
}

test "sessions affect each other as in PostgreSQL" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{});
    defer f.deinit();
    var clients: [3]Client = undefined;
    var is_open: [clients.len]bool = @splat(false);
    defer for (&clients, is_open) |*client, is| if (is) client.close();

    var failures: usize = 0;
    var lines = std.mem.splitScalar(u8, @embedFile("testdata/isolation.txt"), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '=') {
            for (&clients, &is_open) |*client, *is| if (is.*) {
                client.close();
                is.* = false;
            };
            continue;
        }
        const index = line[0] - 'a';
        const client = &clients[index];
        if (!is_open[index]) {
            try f.login(client);
            is_open[index] = true;
        }
        const text = std.mem.trimStart(u8, line[2..], " ");
        if (line[1] == '>') {
            const count = waiterCount(&f.database.locks);
            try client.send('Q', try std.mem.concat(client.arena.allocator(), u8, &.{ text, "\x00" }));
            for (0..2000) |_| {
                if (waiterCount(&f.database.locks) > count) break;
                try io.sleep(.fromMilliseconds(1), .awake);
            } else {
                std.debug.print("does not wait: {s}\n found: {s}\n", .{ line, try client.reply() });
                return error.DoesNotWait;
            }
            continue;
        }
        const actual = if (line[1] == '<') try client.reply() else try client.query(text);
        const expected = lines.next().?[2..];
        if (std.mem.eql(u8, expected, actual)) continue;
        failures += 1;
        std.debug.print("{s}\n expected: {s}\n found:    {s}\n", .{ line, expected, actual });
    }
    try testing.expectEqual(0, failures);
}

/// Moves money between accounts until done, over and over if others are in the way.
fn transfer(c: *Client, seed: u64, count: usize) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const isolation = if (seed % 2 == 0) "READ COMMITTED" else "REPEATABLE READ";
    var done: usize = 0;
    while (done < count) {
        _ = c.arena.reset(.retain_capacity);
        const from = random.uintLessThan(u8, 8);
        const to = random.uintLessThan(u8, 8);
        const savepoint = if (random.boolean()) "SAVEPOINT s; UPDATE accounts SET balance = 0; ROLLBACK TO s; " else "";
        const reply = try c.query(try std.fmt.allocPrint(c.arena.allocator(),
            \\BEGIN ISOLATION LEVEL {s}; SELECT balance FROM accounts WHERE id = {d} FOR UPDATE; {s}
            \\UPDATE accounts SET balance = balance - 1 WHERE id = {d}; UPDATE accounts SET balance = balance + 1 WHERE id = {d}; COMMIT
        , .{ isolation, from, savepoint, from, to }));
        if (std.mem.endsWith(u8, reply, "COMMIT; I")) {
            done += 1;
            continue;
        }
        const is_expected = std.mem.indexOf(u8, reply, "ERROR 40001") != null or std.mem.indexOf(u8, reply, "ERROR 40P01") != null;
        if (!is_expected) {
            std.debug.print("{s}\n", .{reply});
            return error.UnexpectedReply;
        }
        try c.expect("ROLLBACK; I", "ROLLBACK");
    }
}

fn watch(c: *Client, is_done: *std.atomic.Value(bool)) !void {
    while (!is_done.load(.acquire)) {
        _ = c.arena.reset(.retain_capacity);
        try c.expect("8 800 SELECT 1; I", "SELECT count(*), sum(balance) FROM accounts");
        try c.expect("VACUUM; I", "VACUUM accounts");
        try c.expect("BEGIN; 800 SELECT 1; 800 SELECT 1; COMMIT; I",
            \\BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT sum(balance) FROM accounts; SELECT sum(balance) FROM accounts; COMMIT
        );
    }
}

test "concurrent transfers keep the sum" {
    var f: Fixture = undefined;
    try f.init(access.default_file, &.{.{ "deadlock_timeout", "5ms" }});
    defer f.deinit();
    var clients: [6]Client = undefined;
    for (&clients, 0..) |*client, i| {
        errdefer for (clients[0..i]) |*open| open.close();
        try f.login(client);
    }
    defer for (&clients) |*client| client.close();
    try clients[0].expect("CREATE TABLE; INSERT 0 8; I",
        \\CREATE TABLE accounts (id int, balance int);
        \\INSERT INTO accounts VALUES (0, 100), (1, 100), (2, 100), (3, 100), (4, 100), (5, 100), (6, 100), (7, 100)
    );

    var is_done: std.atomic.Value(bool) = .init(false);
    var watcher = try io.concurrent(watch, .{ &clients[5], &is_done });
    var futures: [5]@TypeOf(io.concurrent(transfer, .{ &clients[0], 0, 0 }) catch unreachable) = undefined;
    for (&futures, clients[0..5], 0..) |*future, *client, seed| future.* = try io.concurrent(transfer, .{ client, seed, 60 });
    var result: anyerror!void = {};
    for (&futures) |*future| future.await(io) catch |err| {
        result = err;
    };
    is_done.store(true, .release);
    watcher.await(io) catch |err| {
        result = err;
    };
    try result;

    // Everything that was replaced is gone.
    try clients[0].expect("VACUUM; I", "VACUUM accounts");
    var relations = f.database.catalog.relations.valueIterator();
    while (relations.next()) |relation| if (std.mem.eql(u8, relation.*.class.relname, "accounts")) {
        try testing.expect(try f.database.store.store().blockCount(relation.*.heap.relation) < 10);
    };
}
