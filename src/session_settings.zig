//! The settings of one session. Changes follow transactions: a rollback undoes them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const Config = config.Config;
const Value = config.Value;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;

const Values = [config.definitions.len]Value;

/// Each takes the value of `default_` and its name when a transaction starts.
const transaction_settings = [_][]const u8{ "transaction_isolation", "transaction_read_only", "transaction_deferrable" };

pub const Scope = enum { session, local };

pub const SessionSettings = struct {
    gpa: Allocator,
    io: Io,
    /// Holds the texts of all values below, except those of the server's configuration.
    strings: std.heap.ArenaAllocator,
    /// What RESET returns to.
    defaults: Values,
    /// The values without SET LOCAL.
    session: Values,
    current: Values,
    /// The values the client knows.
    reported: ?Values = null,
    /// The values before the first change at each depth of the transaction, outermost first.
    saved: std.ArrayList(Saved) = .empty,

    const Saved = struct { depth: usize, session: Values, current: Values };

    /// `server` must outlive the session.
    pub fn init(gpa: Allocator, io: Io, server: *const Config) SessionSettings {
        var values: Values = undefined;
        for (&values, server.settings) |*value, setting| value.* = setting.value;
        return .{
            .gpa = gpa,
            .io = io,
            .strings = .init(gpa),
            .defaults = values,
            .session = values,
            .current = values,
        };
    }

    pub fn deinit(s: *SessionSettings) void {
        s.saved.deinit(s.gpa);
        s.strings.deinit();
        s.* = undefined;
    }

    pub fn getBoolean(s: *const SessionSettings, comptime name: []const u8) bool {
        return s.current[comptime config.indexOf(name).?].boolean;
    }

    pub fn getInteger(s: *const SessionSettings, comptime name: []const u8) i64 {
        return s.current[comptime config.indexOf(name).?].integer;
    }

    pub fn getString(s: *const SessionSettings, comptime name: []const u8) []const u8 {
        return s.current[comptime config.indexOf(name).?].string;
    }

    /// Sets a value for the whole session, as the startup packet does. RESET returns to it.
    pub fn setDefault(s: *SessionSettings, diag: *Diagnostics, name: []const u8, text: []const u8) Error!void {
        const index = try config.find(diag, name);
        if (config.definitions[index].context != .session) return config.cannotChange(diag, index);
        const value = try config.parseValue(diag, s.io, s.strings.allocator(), index, text, s.current[index]);
        s.setEverywhere(index, value);
    }

    /// Sets a value that clients can see but not change. `text` must outlive the session.
    pub fn setFixed(s: *SessionSettings, comptime name: []const u8, text: []const u8) void {
        s.setEverywhere(comptime config.indexOf(name).?, .{ .string = text });
    }

    fn setEverywhere(s: *SessionSettings, index: usize, value: Value) void {
        s.defaults[index] = value;
        s.session[index] = value;
        s.current[index] = value;
    }

    /// `depth` is 1 in a transaction and one more in each savepoint. Null text stands for the default.
    pub fn set(s: *SessionSettings, diag: *Diagnostics, name: []const u8, text: ?[]const u8, scope: Scope, depth: usize) Error!void {
        const index = try config.find(diag, name);
        if (config.definitions[index].context != .session) return config.cannotChange(diag, index);
        const value = if (text) |t|
            try config.parseValue(diag, s.io, s.strings.allocator(), index, t, s.current[index])
        else
            s.defaults[index];
        try s.save(diag, depth);
        s.current[index] = value;
        if (scope == .session) s.session[index] = value;
    }

    pub fn resetAll(s: *SessionSettings, diag: *Diagnostics, depth: usize) Error!void {
        try s.save(diag, depth);
        for (config.definitions, 0..) |definition, i| {
            // The transaction goes on as it is.
            if (std.mem.startsWith(u8, definition.name, "transaction_") and definition.kind != .integer) continue;
            s.session[i] = s.defaults[i];
            s.current[i] = s.defaults[i];
        }
    }

    fn save(s: *SessionSettings, diag: *Diagnostics, depth: usize) Error!void {
        if (s.saved.items.len > 0 and s.saved.items[s.saved.items.len - 1].depth >= depth) return;
        s.saved.append(s.gpa, .{ .depth = depth, .session = s.session, .current = s.current }) catch
            return diag.outOfMemory();
    }

    pub fn begin(s: *SessionSettings) void {
        std.debug.assert(s.saved.items.len == 0);
        inline for (transaction_settings) |name| {
            const value = s.current[comptime config.indexOf("default_" ++ name).?];
            const index = comptime config.indexOf(name).?;
            s.session[index] = value;
            s.current[index] = value;
        }
    }

    pub const TransactionModes = [transaction_settings.len]Value;

    /// The modes of the running transaction. Valid after it too: choices are texts of the program.
    pub fn transactionModes(s: *const SessionSettings) TransactionModes {
        var modes: TransactionModes = undefined;
        inline for (transaction_settings, &modes) |name, *mode| mode.* = s.current[comptime config.indexOf(name).?];
        return modes;
    }

    pub fn setTransactionModes(s: *SessionSettings, modes: TransactionModes) void {
        inline for (transaction_settings, modes) |name, mode| s.current[comptime config.indexOf(name).?] = mode;
    }

    pub fn commit(s: *SessionSettings) void {
        s.current = s.session;
        s.endTransaction();
    }

    pub fn rollback(s: *SessionSettings) void {
        s.rollbackTo(1);
        s.endTransaction();
    }

    /// Undoes the changes made at `depth` and deeper.
    pub fn rollbackTo(s: *SessionSettings, depth: usize) void {
        while (s.saved.items.len > 0 and s.saved.items[s.saved.items.len - 1].depth >= depth) {
            const saved = s.saved.pop().?;
            s.session = saved.session;
            s.current = saved.current;
        }
    }

    /// The changes made at `depth` and deeper become changes of the depth above.
    pub fn release(s: *SessionSettings, depth: usize) void {
        while (s.saved.items.len > 0) {
            const last = &s.saved.items[s.saved.items.len - 1];
            if (last.depth < depth) return;
            const has_outer = s.saved.items.len > 1 and s.saved.items[s.saved.items.len - 2].depth >= depth - 1;
            if (!has_outer) {
                last.depth = depth - 1;
                return;
            }
            _ = s.saved.pop();
        }
    }

    fn endTransaction(s: *SessionSettings) void {
        s.saved.clearRetainingCapacity();
        // Replaced values stay in the arena, so a session that keeps changing settings fills it.
        if (s.strings.queryCapacity() > 64 * 1024) s.compact();
    }

    /// Moves the texts in use to a new arena. When memory is short, all stays as it is.
    fn compact(s: *SessionSettings) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        var values: [4]Values = .{ s.defaults, s.session, s.current, s.reported orelse s.current };
        for (&values) |*list| for (list, config.definitions) |*value, definition| {
            if (value.* != .string or definition.kind == .choice) continue;
            value.string = arena.allocator().dupe(u8, value.string) catch return arena.deinit();
        };
        s.strings.deinit();
        s.strings = arena;
        s.defaults, s.session, s.current = values[0..3].*;
        if (s.reported != null) s.reported = values[3];
    }

    /// The next setting whose value the client has to be told, or null.
    pub fn nextReport(s: *SessionSettings) ?usize {
        const is_first = s.reported == null;
        if (is_first) s.reported = s.current;
        for (config.definitions, 0..) |definition, i| {
            if (!definition.is_reported) continue;
            if (is_first or !sameValue(s.reported.?[i], s.current[i])) {
                s.reported.?[i] = s.current[i];
                // At first all are due: a value that never occurs marks those that are left.
                if (is_first) for (config.definitions[i + 1 ..], i + 1..) |other, j| {
                    if (other.is_reported) s.reported.?[j] = .{ .integer = -1 };
                };
                return i;
            }
        }
        return null;
    }
};

fn sameValue(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .string => |text| std.mem.eql(u8, text, b.string),
        .boolean => |boolean| boolean == b.boolean,
        .integer => |integer| integer == b.integer,
    };
}

const testing = std.testing;

const Fixture = struct {
    server: Config,
    diag: Diagnostics,
    s: SessionSettings,

    fn init(f: *Fixture) void {
        f.server = .init(testing.io, testing.allocator);
        f.diag = .init(testing.allocator);
        f.s = .init(testing.allocator, testing.io, &f.server);
    }

    fn deinit(f: *Fixture) void {
        f.s.deinit();
        f.diag.deinit();
        f.server.deinit();
    }

    fn set(f: *Fixture, text: []const u8, scope: Scope, depth: usize) !void {
        try f.s.set(&f.diag, "application_name", text, scope, depth);
    }

    fn expect(f: *Fixture, text: []const u8) !void {
        try testing.expectEqualStrings(text, f.s.getString("application_name"));
    }
};

test "changes follow the transaction" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = &f.s;

    s.begin();
    try f.set("a", .session, 1);
    s.commit();
    try f.expect("a");

    s.begin();
    try f.set("b", .local, 1);
    try f.expect("b");
    s.commit();
    try f.expect("a");

    s.begin();
    try f.set("b", .session, 1);
    try f.set("c", .session, 2);
    try f.set("d", .local, 3);
    s.rollbackTo(2);
    try f.expect("b");
    // Released: undone only with the whole transaction, and LOCAL still ends with it.
    try f.set("e", .session, 2);
    try f.set("f", .local, 3);
    s.release(3);
    s.release(2);
    try f.expect("f");
    s.rollbackTo(2);
    try f.expect("f");
    s.commit();
    try f.expect("e");

    s.begin();
    try f.set("g", .session, 3);
    s.release(3);
    s.rollbackTo(2);
    try f.expect("e");
    try f.set("h", .session, 1);
    s.rollback();
    try f.expect("e");
}

test "transaction settings start from their defaults" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.s.begin();
    try f.s.set(&f.diag, "default_transaction_isolation", "serializable", .session, 1);
    try f.s.set(&f.diag, "transaction_isolation", "repeatable read", .session, 1);
    try testing.expectEqualStrings("repeatable read", f.s.getString("transaction_isolation"));
    f.s.commit();
    f.s.begin();
    try testing.expectEqualStrings("serializable", f.s.getString("transaction_isolation"));
    f.s.commit();
}

test "every reported setting is due once, then only after changes" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var expected: usize = 0;
    for (config.definitions) |definition| expected += @intFromBool(definition.is_reported);
    var count: usize = 0;
    while (f.s.nextReport()) |_| count += 1;
    try testing.expectEqual(expected, count);

    f.s.begin();
    try f.set("x", .local, 1);
    try testing.expectEqualStrings("application_name", config.definitions[f.s.nextReport().?].name);
    try testing.expectEqual(null, f.s.nextReport());
    f.s.rollback();
    try testing.expectEqualStrings("application_name", config.definitions[f.s.nextReport().?].name);
    try testing.expectEqual(null, f.s.nextReport());
}

test "a session that keeps changing settings does not grow" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var buffer: [1000]u8 = undefined;
    for (0..1000) |i| {
        @memset(&buffer, @intCast('a' + i % 26));
        f.s.begin();
        try f.set(&buffer, .session, 1);
        f.s.commit();
        try testing.expect(f.s.strings.queryCapacity() < 256 * 1024);
        try f.expect(&buffer);
    }
}
