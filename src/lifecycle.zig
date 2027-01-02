//! Creating a data directory, and starting and stopping the server that owns it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const access = @import("access.zig");
const Control = @import("control.zig").Control;
const credentials = @import("credentials.zig");
const database_mod = @import("database.zig");
const Database = database_mod.Database;
const DirFiles = @import("files.zig").DirFiles;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;

const config_file = "digres.conf";
const access_file = "digres.access";
const lock_file = "digres.lock";

pub const default_config =
    \\# Digres settings. Changes take effect when the server starts.
    \\#listen_address = '127.0.0.1'
    \\#port = 5432
    \\#unix_socket_directory = '/tmp'
    \\#max_connections = 100
    \\#shared_buffers = 128MB
    \\#checkpoint_timeout = 5min
    \\#max_wal_size = 1GB
    \\#log_level = info
    \\#s3_bucket = ''
    \\#s3_prefix = ''
    \\#s3_region = 'us-east-1'
    \\#s3_endpoint = ''
    \\#s3_path_style = 'auto'
    \\#commit_durability = 'remote'
    \\#disk_cache_size = 64MB
    \\#wal_upload_batch_size = 1MB
    \\#wal_upload_interval = 200ms
    \\#compaction_threshold = 8
    \\
;

const poll_interval: Io.Duration = .fromMilliseconds(50);

pub fn initDirectory(io: Io, gpa: Allocator, diag: *Diagnostics, path: []const u8) SqlError!void {
    return initDirectoryWithOptions(io, gpa, diag, path, default_config, .{});
}

pub fn initDirectoryWithOptions(
    io: Io,
    gpa: Allocator,
    diag: *Diagnostics,
    path: []const u8,
    config_text: []const u8,
    options: database_mod.Options,
) SqlError!void {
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

    dir.writeFile(io, .{ .sub_path = config_file, .data = config_text }) catch |err|
        return ioFailure(diag, "write", config_file, err);
    errdefer dir.deleteFile(io, config_file) catch {};
    dir.writeFile(io, .{ .sub_path = access_file, .data = access.default_file }) catch |err|
        return ioFailure(diag, "write", access_file, err);
    errdefer dir.deleteFile(io, access_file) catch {};
    // The control file comes last: a directory without it was not fully created.
    var dir_files: DirFiles = .{ .io = io, .dir = dir };
    try Database.create(io, gpa, diag, dir_files.files(), options);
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
    pub fn readConfig(owned: Owned, io: Io, diag: *Diagnostics, gpa: Allocator) SqlError![]const u8 {
        return readText(io, diag, owned.dir, config_file, gpa);
    }

    /// Text of the access rules. Without the file there are none, so nobody gets in.
    pub fn readAccessRules(owned: Owned, io: Io, diag: *Diagnostics, gpa: Allocator) SqlError![]const u8 {
        return readText(io, diag, owned.dir, access_file, gpa);
    }

    /// Reads access rules, writing the default rules if the file is missing (for cold-starting
    /// into an empty directory from S3).
    pub fn ensureAccessRules(owned: Owned, io: Io, diag: *Diagnostics, gpa: Allocator) SqlError![]const u8 {
        return owned.dir.readFileAlloc(io, access_file, gpa, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => {
                owned.dir.writeFile(io, .{ .sub_path = access_file, .data = access.default_file }) catch |werr|
                    return ioFailure(diag, "write", access_file, werr);
                return gpa.dupe(u8, access.default_file) catch return diag.outOfMemory();
            },
            error.OutOfMemory => diag.outOfMemory(),
            else => ioFailure(diag, "read", access_file, err),
        };
    }
};

/// A missing file counts as an empty one.
pub fn readText(io: Io, diag: *Diagnostics, dir: Io.Dir, name: []const u8, gpa: Allocator) SqlError![]const u8 {
    return dir.readFileAlloc(io, name, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => "",
        error.OutOfMemory => diag.outOfMemory(),
        else => ioFailure(diag, "read", name, err),
    };
}

/// Stores a password, also while a server runs: it reads the file at each login.
pub fn setPassword(io: Io, diag: *Diagnostics, gpa: Allocator, path: []const u8, user: []const u8, password: []const u8) SqlError!void {
    const dir = try openDirectory(io, diag, path);
    defer dir.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const name = credentials.file_name;
    const old = try readText(io, diag, dir, name, arena.allocator());
    const text = try credentials.withPassword(diag, io, arena.allocator(), old, user, password);
    // Through a rename, so that a login never sees half a file.
    var file = dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = true }) catch |err|
        return ioFailure(diag, "write", name, err);
    defer file.deinit(io);
    file.file.writePositionalAll(io, text, 0) catch |err| return ioFailure(diag, "write", name, err);
    file.file.sync(io) catch |err| return ioFailure(diag, "write", name, err);
    file.replace(io) catch |err| return ioFailure(diag, "write", name, err);
}

pub fn own(io: Io, diag: *Diagnostics, path: []const u8) SqlError!Owned {
    const dir = try openDirectory(io, diag, path);
    errdefer dir.close(io);
    return try acquireLock(io, diag, path, dir);
}

/// Opens `path` and acquires the exclusive directory lock without requiring `digres.control`
/// (used when starting from an empty directory backed by S3).
pub fn ownForStart(io: Io, diag: *Diagnostics, path: []const u8) SqlError!Owned {
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err|
        return ioFailure(diag, "open directory", path, err);
    errdefer dir.close(io);
    return try acquireLock(io, diag, path, dir);
}

fn acquireLock(io: Io, diag: *Diagnostics, path: []const u8, dir: Io.Dir) SqlError!Owned {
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

/// Returns when a signal arrives or the storage fails.
pub fn waitForStop(io: Io, database: *const Database) void {
    while (!stop_requested.load(.acquire) and !database.hasFailed()) io.sleep(poll_interval, .awake) catch return;
}

fn openDirectory(io: Io, diag: *Diagnostics, path: []const u8) SqlError!Io.Dir {
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err|
        return ioFailure(diag, "open directory", path, err);
    errdefer dir.close(io);

    var dir_files: DirFiles = .{ .io = io, .dir = dir };
    if (try Control.load(diag, dir_files.files()) == null) {
        const failure = diag.fail(.io_error, "\"{s}\" is not a digres data directory", .{path});
        diag.setHint("Create one with \"digres init\".", .{});
        return failure;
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
    try initDirectory(io, std.testing.allocator, &diag, path);
    try std.testing.expectError(error.SqlError, initDirectory(io, std.testing.allocator, &diag, path));
    try std.testing.expectEqual(null, try runningPid(io, &diag, path));

    try setPassword(io, &diag, std.testing.allocator, path, "ann", "secret");
    try setPassword(io, &diag, std.testing.allocator, path, "bob", "other");
    const stat = try tmp.dir.statFile(io, credentials.file_name, .{});
    try std.testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);

    const owned = try own(io, &diag, path);
    try std.testing.expectError(error.SqlError, own(io, &diag, path));
    try std.testing.expectEqual(posix.system.getpid(), try runningPid(io, &diag, path));
    owned.release(io);
    try std.testing.expectEqual(null, try runningPid(io, &diag, path));
}
