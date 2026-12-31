//! Creating a data directory, and starting and stopping the server that owns it.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;

const version_file = "DIGRES_VERSION";
const config_file = "digres.conf";
const lock_file = "digres.lock";

/// Raised when the layout of the data directory changes.
const layout_version = "1";

const default_config =
    \\# Digres settings. Changes take effect when the server starts.
    \\#listen_address = '127.0.0.1'
    \\#port = 5432
    \\#max_connections = 100
    \\#shared_buffers = 128MB
    \\#log_level = info
    \\
;

const poll_interval: Io.Duration = .fromMilliseconds(50);

pub fn initDirectory(io: Io, diag: *Diagnostics, path: []const u8) SqlError!void {
    const dir = Io.Dir.cwd().createDirPathOpen(io, path, .{
        .open_options = .{ .iterate = true },
        .permissions = .fromMode(0o700),
    }) catch |err| return ioFailure(diag, "create directory", path, err);
    defer dir.close(io);

    var entries = dir.iterate();
    const first = entries.next(io) catch |err| return ioFailure(diag, "read directory", path, err);
    if (first != null) {
        const err = diag.fail(.io_error, "directory \"{s}\" is not empty", .{path});
        diag.setHint("Choose a new or an empty directory.", .{});
        return err;
    }

    dir.writeFile(io, .{ .sub_path = config_file, .data = default_config }) catch |err|
        return ioFailure(diag, "write", config_file, err);
    // The version file is last: a directory without it was not fully created.
    dir.writeFile(io, .{ .sub_path = version_file, .data = layout_version ++ "\n" }) catch |err|
        return ioFailure(diag, "write", version_file, err);
}

/// Proof that this process is the only server on a data directory.
pub const Owned = struct {
    dir: Io.Dir,
    lock: Io.File,

    pub fn release(owned: Owned, io: Io) void {
        // The system frees the lock on close, or when the process dies.
        owned.lock.close(io);
        owned.dir.close(io);
    }

    /// Text of the settings file, or empty if there is none.
    pub fn readConfig(owned: Owned, io: Io, diag: *Diagnostics, gpa: std.mem.Allocator) SqlError![]const u8 {
        return owned.dir.readFileAlloc(io, config_file, gpa, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => "",
            error.OutOfMemory => diag.outOfMemory(),
            else => ioFailure(diag, "read", config_file, err),
        };
    }
};

pub fn own(io: Io, diag: *Diagnostics, path: []const u8) SqlError!Owned {
    const dir = try openDirectory(io, diag, path);
    errdefer dir.close(io);

    const lock = dir.createFile(io, lock_file, .{
        .read = true,
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => {
            const failure = diag.fail(.io_error, "data directory \"{s}\" is in use", .{path});
            diag.setHint("Another digres server is running. Stop it first.", .{});
            return failure;
        },
        else => return ioFailure(diag, "lock", path, err),
    };
    errdefer lock.close(io);

    var buffer: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&buffer, "{d}\n", .{posix.system.getpid()}) catch unreachable;
    lock.setLength(io, 0) catch |err| return ioFailure(diag, "write", lock_file, err);
    lock.writePositionalAll(io, pid, 0) catch |err| return ioFailure(diag, "write", lock_file, err);
    return .{ .dir = dir, .lock = lock };
}

/// Process id of the server on a data directory, or null if none is running.
pub fn runningPid(io: Io, diag: *Diagnostics, path: []const u8) SqlError!?posix.pid_t {
    const dir = try openDirectory(io, diag, path);
    defer dir.close(io);

    if (dir.openFile(io, lock_file, .{ .lock = .shared, .lock_nonblocking = true })) |file| {
        file.close(io);
        return null;
    } else |err| switch (err) {
        error.FileNotFound => return null,
        error.WouldBlock => {},
        else => return ioFailure(diag, "open", lock_file, err),
    }
    var buffer: [32]u8 = undefined;
    const text = dir.readFile(io, lock_file, &buffer) catch |err|
        return ioFailure(diag, "read", lock_file, err);
    return std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, text, " \n"), 10) catch
        diag.fail(.data_corrupted, "\"{s}\" holds no process id", .{lock_file});
}

pub fn stop(io: Io, diag: *Diagnostics, path: []const u8, timeout: Io.Duration) SqlError!void {
    const pid = try runningPid(io, diag, path) orelse
        return diag.fail(.io_error, "no server is running on \"{s}\"", .{path});
    posix.kill(pid, .TERM) catch |err| return ioFailure(diag, "signal the server on", path, err);

    const start = Io.Clock.awake.now(io);
    while (try runningPid(io, diag, path) != null) {
        if (start.durationTo(Io.Clock.awake.now(io)).nanoseconds > timeout.nanoseconds) {
            return diag.fail(.io_error, "the server did not stop in time", .{});
        }
        io.sleep(poll_interval, .awake) catch {};
    }
}

var stop_requested: std.atomic.Value(bool) = .init(false);

pub fn installSignalHandlers() void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.TERM, &action, null);
    posix.sigaction(.INT, &action, null);
}

fn onStopSignal(_: posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

pub fn waitForStop(io: Io) void {
    while (!stop_requested.load(.acquire)) io.sleep(poll_interval, .awake) catch return;
}

fn openDirectory(io: Io, diag: *Diagnostics, path: []const u8) SqlError!Io.Dir {
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err|
        return ioFailure(diag, "open directory", path, err);
    errdefer dir.close(io);

    var buffer: [32]u8 = undefined;
    const text = dir.readFile(io, version_file, &buffer) catch |err| switch (err) {
        error.FileNotFound => {
            const failure = diag.fail(.io_error, "\"{s}\" is not a digres data directory", .{path});
            diag.setHint("Create one with \"digres init\".", .{});
            return failure;
        },
        else => return ioFailure(diag, "read", version_file, err),
    };
    const found = std.mem.trim(u8, text, " \n");
    if (!std.mem.eql(u8, found, layout_version)) {
        return diag.fail(
            .feature_not_supported,
            "data directory has layout version {s}, but this server needs " ++ layout_version,
            .{found},
        );
    }
    return dir;
}

fn ioFailure(diag: *Diagnostics, action: []const u8, path: []const u8, err: anyerror) SqlError {
    return diag.fail(.io_error, "could not {s} \"{s}\": {t}", .{ action, path, err });
}

test "a data directory has one owner at a time" {
    const io = std.testing.io;
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];

    try std.testing.expectError(error.SqlError, own(io, &diag, path));
    try initDirectory(io, &diag, path);
    try std.testing.expectError(error.SqlError, initDirectory(io, &diag, path));
    try std.testing.expectEqual(null, try runningPid(io, &diag, path));

    const owned = try own(io, &diag, path);
    try std.testing.expectError(error.SqlError, own(io, &diag, path));
    try std.testing.expectEqual(posix.system.getpid(), try runningPid(io, &diag, path));
    owned.release(io);
    try std.testing.expectEqual(null, try runningPid(io, &diag, path));

    try tmp.dir.writeFile(io, .{ .sub_path = version_file, .data = "99\n" });
    try std.testing.expectError(error.SqlError, own(io, &diag, path));
    try std.testing.expectEqualStrings("0A000", diag.report.?.state.code());
}
