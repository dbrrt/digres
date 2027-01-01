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
