//! Work on the storage that goes on while the server runs: checkpoints, and writing pages before
//! somebody needs their place in the cache.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Database = @import("database.zig").Database;
const Diagnostics = @import("diag.zig").Diagnostics;
const Logger = @import("log.zig").Logger;

const write_interval: Io.Duration = .fromMilliseconds(50);
const check_interval: Io.Duration = .fromMilliseconds(100);
/// How long to wait after a checkpoint that failed, for example because the disk is full.
const retry_interval: Io.Duration = .fromSeconds(5);
const max_writes = 1000;

/// Must not move while it runs.
pub const Maintenance = struct {
    io: Io,
    gpa: Allocator,
    database: *Database,
    logger: *Logger,
    stopping: Io.Event,
    group: Io.Group,

    pub fn start(m: *Maintenance, io: Io, gpa: Allocator, database: *Database, logger: *Logger) Io.ConcurrentError!void {
        m.* = .{ .io = io, .gpa = gpa, .database = database, .logger = logger, .stopping = .unset, .group = .init };
        errdefer m.stop();
        try m.group.concurrent(io, runCheckpoints, .{m});
        try m.group.concurrent(io, runWrites, .{m});
    }

    pub fn stop(m: *Maintenance) void {
        m.stopping.set(m.io);
        // Canceling could interrupt a write, and that would count as a failure of the disk.
        m.group.await(m.io) catch {};
    }

    /// Returns true when it is time to stop.
    fn sleep(m: *Maintenance, duration: Io.Duration) bool {
        m.stopping.waitTimeout(m.io, .{ .duration = .{ .raw = duration, .clock = .awake } }) catch {};
        return m.stopping.isSet();
    }

    fn runCheckpoints(m: *Maintenance) void {
        var diag: Diagnostics = .init(m.gpa);
        defer diag.deinit();
        var interval = check_interval;
        while (!m.sleep(interval)) {
            if (m.database.hasFailed()) return;
            if (!m.database.isCheckpointDue()) continue;
            diag.clear();
            if (m.database.checkpoint(&diag)) {
                m.logger.log(.debug, "checkpoint complete", .{ .position = m.database.control.checkpoint });
                interval = check_interval;
            } else |_| {
                m.logger.log(.err, "checkpoint failed", .{ .reason = diag.report.?.message });
                interval = retry_interval;
            }
        }
    }

    fn runWrites(m: *Maintenance) void {
        while (!m.sleep(write_interval)) {
            if (m.database.hasFailed()) return;
            // Whoever needs the place will try again, and tell the client.
            _ = m.database.pool.writeAhead(max_writes) catch 0;
        }
    }
};
