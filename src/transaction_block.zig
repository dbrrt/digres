//! What BEGIN, COMMIT, savepoints and errors do to the state of a session.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;
const Report = @import("diag.zig").Report;
const SessionSettings = @import("session_settings.zig").SessionSettings;
const Transaction = @import("transaction.zig").Transaction;
const TransactionStatus = @import("protocol.zig").TransactionStatus;

/// What a transaction statement did.
pub const Outcome = struct { tag: []const u8, warning: ?Report = null };

pub const TransactionBlock = struct {
    gpa: Allocator,
    settings: *SessionSettings,
    tx: *Transaction,
    /// `implicit` lasts until the end of the message from the client.
    state: enum { idle, implicit, explicit, failed } = .idle,
    /// Their names, outermost first.
    savepoints: std.ArrayList([]const u8) = .empty,
    /// The isolation level is fixed from the first query on.
    has_queried: bool = false,

    pub fn deinit(b: *TransactionBlock) void {
        b.dropSavepoints(0);
        b.savepoints.deinit(b.gpa);
        b.* = undefined;
    }

    pub fn status(b: *const TransactionBlock) TransactionStatus {
        return switch (b.state) {
            .idle, .implicit => .idle,
            .explicit => .in_block,
            .failed => .failed,
        };
    }

    /// 1, and one more in each savepoint.
    pub fn depth(b: *const TransactionBlock) usize {
        return b.savepoints.items.len + 1;
    }

    /// To be called before each statement. After an error, only the end of the block can follow.
    pub fn startStatement(b: *TransactionBlock, diag: *Diagnostics, statement: ast.Statement.Kind) Error!void {
        switch (b.state) {
            .idle => b.begin(.implicit),
            .implicit, .explicit => {},
            .failed => {
                if (statement == .transaction) switch (statement.transaction) {
                    .commit, .rollback, .rollback_to => return,
                    else => {},
                };
                return diag.fail(
                    .in_failed_sql_transaction,
                    "current transaction is aborted, commands ignored until end of transaction block",
                    .{},
                );
            },
        }
    }

    /// To be called when a statement fails.
    pub fn fail(b: *TransactionBlock) void {
        switch (b.state) {
            .idle, .failed => {},
            .implicit => b.rollback(),
            .explicit => {
                b.settings.rollbackTo(b.depth());
                // The locks go at once. Others need not wait until the client has reacted.
                if (b.tx.level() > 0) b.tx.rollbackLevel(b.tx.level()) else b.tx.rollback();
                b.state = .failed;
            },
        }
    }

    /// To be called at the end of each message, before its last answer.
    pub fn endMessage(b: *TransactionBlock, diag: *Diagnostics) Error!void {
        if (b.state == .implicit) try b.commit(diag);
    }

    fn begin(b: *TransactionBlock, state: @FieldType(TransactionBlock, "state")) void {
        b.settings.begin();
        b.state = state;
        b.has_queried = false;
    }

    /// After an error, everything was rolled back.
    fn commit(b: *TransactionBlock, diag: *Diagnostics) Error!void {
        errdefer b.rollback();
        try b.tx.commit(diag);
        b.settings.commit();
        b.dropSavepoints(0);
        b.state = .idle;
    }

    fn rollback(b: *TransactionBlock) void {
        b.tx.rollback();
        b.settings.rollback();
        b.dropSavepoints(0);
        b.state = .idle;
    }

    fn dropSavepoints(b: *TransactionBlock, len: usize) void {
        while (b.savepoints.items.len > len) b.gpa.free(b.savepoints.pop().?);
    }

    pub fn execute(b: *TransactionBlock, diag: *Diagnostics, statement: ast.Transaction) Error!Outcome {
        switch (statement) {
            .begin => |modes| {
                const is_repeated = b.state == .explicit;
                b.state = .explicit;
                try b.setModes(diag, modes);
                return .{ .tag = "BEGIN", .warning = if (is_repeated)
                    warning(.active_sql_transaction, "there is already a transaction in progress")
                else
                    null };
            },
            .commit => |how| return b.finish(diag, .commit, how.chain),
            .rollback => |how| return b.finish(diag, .rollback, how.chain),
            .savepoint => |name| {
                try b.requireBlock(diag, "SAVEPOINT");
                const copy = b.gpa.dupe(u8, name) catch return diag.outOfMemory();
                errdefer b.gpa.free(copy);
                b.savepoints.ensureUnusedCapacity(b.gpa, 1) catch return diag.outOfMemory();
                try b.tx.savepoint(diag);
                b.savepoints.appendAssumeCapacity(copy);
                return .{ .tag = "SAVEPOINT" };
            },
            .release => |name| {
                try b.requireBlock(diag, "RELEASE SAVEPOINT");
                const index = try b.findSavepoint(diag, name);
                b.settings.release(index + 2);
                b.tx.releaseTo(@intCast(index));
                b.dropSavepoints(index);
                return .{ .tag = "RELEASE" };
            },
            .rollback_to => |name| {
                try b.requireBlock(diag, "ROLLBACK TO SAVEPOINT");
                const index = try b.findSavepoint(diag, name);
                b.settings.rollbackTo(index + 2);
                b.tx.rollbackLevel(@intCast(index + 1));
                b.dropSavepoints(index + 1);
                b.state = .explicit;
                return .{ .tag = "ROLLBACK" };
            },
            .prepare, .commit_prepared, .rollback_prepared => {
                return diag.fail(.feature_not_supported, "prepared transactions are not supported", .{});
            },
        }
    }

    fn finish(b: *TransactionBlock, diag: *Diagnostics, how: enum { commit, rollback }, chain: bool) Error!Outcome {
        const is_commit = how == .commit and b.state != .failed;
        const tag = if (is_commit) "COMMIT" else "ROLLBACK";
        if (b.state != .explicit and b.state != .failed) {
            if (chain) try b.requireBlock(diag, if (how == .commit) "COMMIT AND CHAIN" else "ROLLBACK AND CHAIN");
            // This also ends what went before in the same message.
            if (is_commit) try b.commit(diag) else b.rollback();
            return .{ .tag = tag, .warning = warning(.no_active_sql_transaction, "there is no transaction in progress") };
        }
        const modes = b.settings.transactionModes();
        if (is_commit) try b.commit(diag) else b.rollback();
        if (chain) {
            b.begin(.explicit);
            b.settings.setTransactionModes(modes);
        }
        return .{ .tag = tag };
    }

    fn findSavepoint(b: *TransactionBlock, diag: *Diagnostics, name: []const u8) Error!usize {
        var i = b.savepoints.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, b.savepoints.items[i], name)) return i;
        }
        return diag.fail(.invalid_savepoint_specification, "savepoint \"{s}\" does not exist", .{name});
    }

    pub fn requireBlock(b: *const TransactionBlock, diag: *Diagnostics, what: []const u8) Error!void {
        if (b.state == .explicit or b.state == .failed) return;
        return diag.fail(.no_active_sql_transaction, "{s} can only be used in transaction blocks", .{what});
    }

    pub fn setModes(b: *TransactionBlock, diag: *Diagnostics, modes: ast.TransactionModes) Error!void {
        if (modes.isolation) |isolation| {
            const name = isolationName(isolation);
            if (b.has_queried and !std.mem.eql(u8, name, b.settings.getString("transaction_isolation"))) {
                return diag.fail(.active_sql_transaction, "SET TRANSACTION ISOLATION LEVEL must be called before any query", .{});
            }
            try b.settings.set(diag, "transaction_isolation", name, .local, b.depth());
        }
        if (modes.read_only) |read_only| {
            if (b.has_queried and !read_only and b.settings.getBoolean("transaction_read_only")) {
                return diag.fail(.active_sql_transaction, "transaction read-write mode must be set before any query", .{});
            }
            try b.settings.set(diag, "transaction_read_only", onOff(read_only), .local, b.depth());
        }
        if (modes.deferrable) |deferrable| {
            if (b.has_queried) {
                return diag.fail(.active_sql_transaction, "SET TRANSACTION [NOT] DEFERRABLE must be called before any query", .{});
            }
            try b.settings.set(diag, "transaction_deferrable", onOff(deferrable), .local, b.depth());
        }
    }

    /// SET SESSION CHARACTERISTICS
    pub fn setDefaultModes(b: *TransactionBlock, diag: *Diagnostics, modes: ast.TransactionModes) Error!void {
        const s = b.settings;
        if (modes.isolation) |i| try s.set(diag, "default_transaction_isolation", isolationName(i), .session, b.depth());
        if (modes.read_only) |on| try s.set(diag, "default_transaction_read_only", onOff(on), .session, b.depth());
        if (modes.deferrable) |on| try s.set(diag, "default_transaction_deferrable", onOff(on), .session, b.depth());
    }
};

fn onOff(value: bool) []const u8 {
    return if (value) "on" else "off";
}

fn isolationName(isolation: ast.IsolationLevel) []const u8 {
    return switch (isolation) {
        .read_uncommitted => "read uncommitted",
        .read_committed => "read committed",
        .repeatable_read => "repeatable read",
        .serializable => "serializable",
    };
}

pub fn warning(state: @FieldType(Report, "state"), message: []const u8) Report {
    return .{ .severity = .warning, .state = state, .message = message };
}

const testing = std.testing;
const Config = @import("config.zig").Config;
const parser = @import("parser.zig");

const Fixture = struct {
    server: Config,
    diag: Diagnostics,
    settings: SessionSettings,
    database: @import("catalog.zig").Fixture,
    block: TransactionBlock,
    arena: std.heap.ArenaAllocator,

    fn init(f: *Fixture) !void {
        f.server = .init(testing.io, testing.allocator);
        f.diag = .init(testing.allocator);
        f.settings = .init(testing.allocator, testing.io, &f.server);
        try f.database.init();
        f.block = .{ .gpa = testing.allocator, .settings = &f.settings, .tx = &f.database.tx };
        f.arena = .init(testing.allocator);
    }

    fn deinit(f: *Fixture) void {
        f.block.deinit();
        f.database.deinit();
        f.settings.deinit();
        f.diag.deinit();
        f.server.deinit();
        f.arena.deinit();
    }

    /// Runs one message and returns the tag of its last statement, or the SQLSTATE of its warning or error.
    fn run(f: *Fixture, source: []const u8) ![]const u8 {
        var result: []const u8 = "";
        for (try parser.parse(&f.diag, f.arena.allocator(), source)) |statement| {
            result = f.runOne(statement.kind) catch {
                f.block.fail();
                return f.diag.report.?.state.code();
            };
        }
        try f.block.endMessage(&f.diag);
        return result;
    }

    fn runOne(f: *Fixture, kind: ast.Statement.Kind) Error![]const u8 {
        try f.block.startStatement(&f.diag, kind);
        switch (kind) {
            .transaction => |t| {
                const outcome = try f.block.execute(&f.diag, t);
                return if (outcome.warning) |w| w.state.code() else outcome.tag;
            },
            .set => |set| {
                const scope: @import("session_settings.zig").Scope = if (set.scope == .local) .local else .session;
                try f.settings.set(&f.diag, set.name, set.values.?[0], scope, f.block.depth());
                return "SET";
            },
            .set_transaction => |set| {
                try f.block.setModes(&f.diag, set.modes);
                return "SET";
            },
            .select => {
                f.block.has_queried = true;
                return "SELECT";
            },
            else => unreachable,
        }
    }

    fn expect(f: *Fixture, expected: []const u8, source: []const u8) !void {
        try testing.expectEqualStrings(expected, try f.run(source));
    }

    fn expectName(f: *Fixture, expected: []const u8) !void {
        try testing.expectEqualStrings(expected, f.settings.getString("application_name"));
    }
};

test "blocks begin and end" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect("25P01", "COMMIT");
    try f.expect("25P01", "ROLLBACK");
    try f.expect("25P01", "SAVEPOINT a");
    try f.expect("25P01", "COMMIT AND CHAIN");
    try f.expect("BEGIN", "BEGIN");
    try testing.expectEqual(.in_block, f.block.status());
    try f.expect("25001", "BEGIN");
    try f.expect("COMMIT", "COMMIT");
    try testing.expectEqual(.idle, f.block.status());

    try f.expect("SELECT", "BEGIN; SELECT 1");
    try f.expect("3B001", "ROLLBACK TO x");
    try testing.expectEqual(.failed, f.block.status());
    try f.expect("25P02", "SELECT 1");
    try f.expect("25P02", "BEGIN");
    try f.expect("ROLLBACK", "COMMIT");
    try testing.expectEqual(.idle, f.block.status());
}

test "savepoints undo settings and errors" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect("SAVEPOINT", "BEGIN; SET application_name = a; SAVEPOINT s; SET application_name = b; SAVEPOINT s");
    try f.expect("SET", "SET application_name = c");
    try f.expect("3B001", "RELEASE nope");
    try f.expectName("b");
    try f.expect("ROLLBACK", "ROLLBACK TO s");
    try f.expectName("b");
    try f.expect("RELEASE", "RELEASE s");
    // The outer one of the same name is visible again.
    try f.expect("ROLLBACK", "ROLLBACK TO s");
    try f.expectName("a");
    try f.expect("COMMIT", "COMMIT");
    try f.expectName("a");
}

test "a message without a block is one transaction" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect("25P01", "SET application_name = a; SAVEPOINT s");
    try f.expectName("");
    try f.expect("25P01", "SET application_name = a; COMMIT; SAVEPOINT s");
    try f.expectName("a");
}

test "transaction modes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.expect("BEGIN", "BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY");
    // Make the end of the transaction move the texts.
    for (0..100) |_| try f.expect("SET", "SET application_name = '" ++ "x" ** 1000 ++ "'");
    try f.expect("COMMIT", "COMMIT AND CHAIN");
    try testing.expectEqualStrings("serializable", f.settings.getString("transaction_isolation"));
    try testing.expect(f.settings.getBoolean("transaction_read_only"));
    try f.expect("SELECT", "SELECT 1");
    try f.expect("SET", "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE");
    try f.expect("25001", "SET TRANSACTION ISOLATION LEVEL READ COMMITTED");
    try f.expect("ROLLBACK", "ROLLBACK");
    try f.expect("BEGIN", "BEGIN");
    try testing.expectEqualStrings("read committed", f.settings.getString("transaction_isolation"));
}
