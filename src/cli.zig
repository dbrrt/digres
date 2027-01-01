//! Command line parsing and output.

const std = @import("std");
const Io = std.Io;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const Database = @import("database.zig").Database;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;
const DirFiles = @import("files.zig").DirFiles;
const lifecycle = @import("lifecycle.zig");
const log = @import("log.zig");
const Maintenance = @import("maintenance.zig").Maintenance;
const Server = @import("server.zig").Server;

pub const version = @import("build_options").version;

const exit_ok = 0;
const exit_failure = 1;
const exit_usage = 2;

const stop_timeout: Io.Duration = .fromSeconds(60);

const usage =
    \\Digres is a lightweight, PostgreSQL-compatible database server.
    \\
    \\Usage:
    \\  digres COMMAND -D DIRECTORY [-c NAME=VALUE]...
    \\
    \\Commands:
    \\  init    create a data directory
    \\  start   run the server until it is stopped
    \\  stop    stop the server on a data directory
    \\  status  tell whether a server is running
    \\  password -U USER
    \\          set the password of a user, read from standard input
    \\
    \\Options:
    \\  -D DIRECTORY   data directory
    \\  -c NAME=VALUE  change a setting, for "start" only
    \\  -U USER        user, for "password" only
    \\  -V, --version  print the version, then exit
    \\  -h, --help     print this help, then exit
    \\
;

const Command = enum { init, start, stop, status, password };

/// What the process gives to the command line. The caller flushes both writers.
pub const Context = struct {
    io: Io,
    gpa: Allocator,
    stdin: *Io.Reader,
    stdout: *Writer,
    stderr: *Writer,
};

/// Runs the command line and returns the process exit code. `args` excludes the program name.
pub fn run(ctx: Context, args: []const [:0]const u8) Writer.Error!u8 {
    if (args.len == 0) {
        try ctx.stderr.writeAll(usage);
        return exit_usage;
    }

    const first = args[0];
    const wants_version = isOption(first, "-V", "--version");
    const wants_help = isOption(first, "-h", "--help");
    if (wants_version or wants_help) {
        if (args.len > 1) return unexpectedArgument(ctx, args[1]);
        if (wants_version) {
            try ctx.stdout.print("digres {s}\n", .{version});
        } else {
            try ctx.stdout.writeAll(usage);
        }
        return exit_ok;
    }
    const command = std.meta.stringToEnum(Command, first) orelse return unexpectedArgument(ctx, first);

    var diag: Diagnostics = .init(ctx.gpa);
    defer diag.deinit();
    var config: Config = .init(ctx.io, ctx.gpa);
    defer config.deinit();

    var directory: ?[]const u8 = null;
    var user: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const option = args[i];
        const is_directory = std.mem.eql(u8, option, "-D");
        const is_setting = std.mem.eql(u8, option, "-c") and command == .start;
        const is_user = std.mem.eql(u8, option, "-U") and command == .password;
        if (!is_directory and !is_setting and !is_user) return unexpectedArgument(ctx, option);
        if (i + 1 == args.len) return usageError(ctx, "option '{s}' needs a value", .{option});

        const value = args[i + 1];
        if (is_directory) {
            directory = value;
        } else if (is_user) {
            user = value;
        } else {
            const equals = std.mem.indexOfScalar(u8, value, '=') orelse
                return usageError(ctx, "expected NAME=VALUE, not '{s}'", .{value});
            config.set(&diag, value[0..equals], value[equals + 1 ..], .flag) catch
                return failure(ctx, &diag);
        }
    }
    const path = directory orelse return usageError(ctx, "option '-D' is required", .{});
    if (command == .password and user == null) return usageError(ctx, "option '-U' is required", .{});

    return runCommand(ctx, &diag, &config, command, path, user) catch |err| switch (err) {
        error.SqlError => failure(ctx, &diag),
        error.WriteFailed => error.WriteFailed,
    };
}

fn runCommand(
    ctx: Context,
    diag: *Diagnostics,
    config: *Config,
    command: Command,
    path: []const u8,
    user: ?[]const u8,
) (SqlError || Writer.Error)!u8 {
    switch (command) {
        .init => {
            try lifecycle.initDirectory(ctx.io, ctx.gpa, diag, path);
            try ctx.stdout.print("Created data directory \"{s}\".\n", .{path});
        },
        .start => {
            lifecycle.installSignalHandlers();
            const owned = try lifecycle.own(ctx.io, diag, path);
            defer owned.release(ctx.io);

            const text = try owned.readConfig(ctx.io, diag, ctx.gpa);
            defer ctx.gpa.free(text);
            try config.applyFile(diag, text);

            var logger: log.Logger = .{ .io = ctx.io, .writer = ctx.stderr, .min_level = logLevel(config) };
            const access_rules = try owned.readAccessRules(ctx.io, diag, ctx.gpa);
            defer ctx.gpa.free(access_rules);
            var dir_files: DirFiles = .{ .io = ctx.io, .dir = owned.dir, .has_sync = config.getBoolean("fsync") };
            var database: Database = undefined;
            try database.open(ctx.io, ctx.gpa, diag, dir_files.files(), .{
                .cache_size = @intCast(config.getInteger("shared_buffers")),
                .checkpoint_interval = .fromMilliseconds(config.getInteger("checkpoint_timeout")),
                .max_wal_size = @intCast(config.getInteger("max_wal_size")),
            });
            defer database.close();
            if (database.replayed_count > 0) {
                logger.log(.info, "recovered from a crash", .{ .changes = database.replayed_count });
            }
            var maintenance: Maintenance = undefined;
            maintenance.start(ctx.io, ctx.gpa, &database, &logger) catch |err|
                return diag.fail(.io_error, "could not start a thread: {t}", .{err});
            defer maintenance.stop();
            var server: Server = undefined;
            try server.start(diag, .{
                .io = ctx.io,
                .gpa = ctx.gpa,
                .config = config,
                .logger = &logger,
                .dir = owned.dir,
                .database = &database,
                .access_rules = access_rules,
            });
            logger.log(.info, "server started", .{
                .version = version,
                .directory = path,
                .address = config.getString("listen_address"),
                .port = config.getInteger("port"),
            });
            lifecycle.waitForStop(ctx.io, &database);
            if (database.hasFailed()) {
                logger.log(.err, "storage failed; restart the server to recover", .{});
            } else {
                logger.log(.info, "server is stopping", .{});
            }
            server.stop();
            try database.checkpoint(diag);
            logger.log(.info, "server stopped", .{});
        },
        .stop => {
            try lifecycle.stop(ctx.io, diag, path, stop_timeout);
            try ctx.stdout.writeAll("Server stopped.\n");
        },
        .status => {
            const pid = try lifecycle.runningPid(ctx.io, diag, path) orelse {
                try ctx.stdout.writeAll("No server is running.\n");
                return exit_failure;
            };
            try ctx.stdout.print("Server is running with process id {d}.\n", .{pid});
        },
        .password => {
            const line = ctx.stdin.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => return diag.fail(.invalid_parameter_value, "the password is too long", .{}),
                error.ReadFailed => return diag.fail(.io_error, "could not read the password", .{}),
            };
            const password = std.mem.trimEnd(u8, line orelse "", "\r");
            try lifecycle.setPassword(ctx.io, diag, ctx.gpa, path, user.?, password);
            try ctx.stdout.print("Password of user \"{s}\" set.\n", .{user.?});
        },
    }
    return exit_ok;
}

fn logLevel(config: *const Config) log.Level {
    const name = config.getString("log_level");
    if (std.mem.eql(u8, name, "error")) return .err;
    return std.meta.stringToEnum(log.Level, name).?;
}

fn isOption(arg: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
}

fn unexpectedArgument(ctx: Context, arg: []const u8) Writer.Error!u8 {
    return usageError(ctx, "unexpected argument '{s}'", .{arg});
}

fn usageError(ctx: Context, comptime fmt: []const u8, args: anytype) Writer.Error!u8 {
    try ctx.stderr.print("digres: " ++ fmt ++ "\n", args);
    try ctx.stderr.writeAll("Try 'digres --help' for more information.\n");
    return exit_usage;
}

fn failure(ctx: Context, diag: *const Diagnostics) Writer.Error!u8 {
    const report = diag.report.?;
    try ctx.stderr.print("digres: {s}\n", .{report.message});
    if (report.detail) |detail| try ctx.stderr.print("{s}\n", .{detail});
    if (report.hint) |hint| try ctx.stderr.print("Hint: {s}\n", .{hint});
    return exit_failure;
}

fn expectRun(
    args: []const [:0]const u8,
    exit_code: u8,
    expected_stdout: []const u8,
    expected_stderr: []const u8,
) !void {
    var stdout_buffer: [2048]u8 = undefined;
    var stdout: Writer = .fixed(&stdout_buffer);
    var stderr_buffer: [2048]u8 = undefined;
    var stderr: Writer = .fixed(&stderr_buffer);
    var stdin: Io.Reader = .fixed("");
    const ctx: Context = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .stdin = &stdin,
        .stdout = &stdout,
        .stderr = &stderr,
    };

    try std.testing.expectEqual(exit_code, try run(ctx, args));
    try std.testing.expectEqualStrings(expected_stdout, stdout.buffered());
    try std.testing.expectEqualStrings(expected_stderr, stderr.buffered());
}

const usage_hint = "Try 'digres --help' for more information.\n";

test "version goes to stdout" {
    const expected = "digres " ++ version ++ "\n";
    try expectRun(&.{"--version"}, exit_ok, expected, "");
    try expectRun(&.{"-V"}, exit_ok, expected, "");
}

test "help goes to stdout" {
    try expectRun(&.{"--help"}, exit_ok, usage, "");
    try expectRun(&.{"-h"}, exit_ok, usage, "");
}

test "no arguments is a usage error" {
    try expectRun(&.{}, exit_usage, "", usage);
}

test "usage errors name the argument" {
    try expectRun(&.{"--bogus"}, exit_usage, "", "digres: unexpected argument '--bogus'\n" ++ usage_hint);
    try expectRun(&.{ "--version", "extra" }, exit_usage, "", "digres: unexpected argument 'extra'\n" ++ usage_hint);
    try expectRun(&.{ "init", "-D" }, exit_usage, "", "digres: option '-D' needs a value\n" ++ usage_hint);
    try expectRun(&.{"init"}, exit_usage, "", "digres: option '-D' is required\n" ++ usage_hint);
    try expectRun(&.{ "init", "-c", "a=b" }, exit_usage, "", "digres: unexpected argument '-c'\n" ++ usage_hint);
    try expectRun(&.{ "password", "-D", "x" }, exit_usage, "", "digres: option '-U' is required\n" ++ usage_hint);
}

test "a bad setting is a failure" {
    try expectRun(
        &.{ "start", "-c", "port=0", "-D", "x" },
        exit_failure,
        "",
        "digres: 0 is outside the valid range for parameter \"port\" (1 .. 65535)\n",
    );
}
