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
        if (database.options.s3) |s3| {
            if (s3.commit_durability == .local) {
                try m.group.concurrent(io, runWalUploads, .{m});
            }
        }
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
                if (m.database.compactIfNeeded()) |res| {
                    if (res.compacted) {
                        m.logger.log(.debug, "compaction complete", .{
                            .layers_removed = res.layers_removed,
                            .pages_kept = res.pages_kept,
                            .objects_deleted = res.objects_deleted,
                        });
                    }
                } else |err| {
                    m.logger.log(.err, "compaction failed", .{ .reason = @errorName(err) });
                }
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

    fn runWalUploads(m: *Maintenance) void {
        const wal_interval = if (m.database.options.s3) |s3| s3.wal_upload_interval else check_interval;
        const poll = if (wal_interval.nanoseconds > 0)
            Io.Duration.fromNanoseconds(@min(wal_interval.nanoseconds, check_interval.nanoseconds))
        else
            check_interval;
        while (!m.sleep(poll)) {
            if (m.database.hasFailed()) return;
            _ = m.database.uploadWalIfDue() catch |err| {
                if (err == error.Fenced) {
                    m.logger.log(.err, "writer fenced during WAL upload", .{});
                    return;
                }
                m.logger.log(.err, "WAL upload failed", .{ .reason = @errorName(err) });
            };
        }
    }
};
