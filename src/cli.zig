//! Command line parsing and output.

const std = @import("std");
const Writer = std.Io.Writer;

pub const version = @import("build_options").version;

const exit_ok = 0;
const exit_usage = 2;

const usage =
    \\Digres is a lightweight, PostgreSQL-compatible database server.
    \\
    \\Usage:
    \\  digres [OPTION]
    \\
    \\Options:
    \\  -V, --version  print the version, then exit
    \\  -h, --help     print this help, then exit
    \\
;

/// Runs the command line and returns the process exit code. `args` excludes the program name.
/// The caller flushes both writers.
pub fn run(args: []const [:0]const u8, stdout: *Writer, stderr: *Writer) Writer.Error!u8 {
    if (args.len == 0) {
        try stderr.writeAll(usage);
        return exit_usage;
    }

    const option = args[0];
    const wants_version = isOption(option, "-V", "--version");
    const wants_help = isOption(option, "-h", "--help");
    if (!wants_version and !wants_help) return unexpectedArgument(option, stderr);
    if (args.len > 1) return unexpectedArgument(args[1], stderr);

    if (wants_version) {
        try stdout.print("digres {s}\n", .{version});
    } else {
        try stdout.writeAll(usage);
    }
    return exit_ok;
}

fn isOption(arg: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
}

fn unexpectedArgument(arg: []const u8, stderr: *Writer) Writer.Error!u8 {
    try stderr.print("digres: unexpected argument '{s}'\n", .{arg});
    try stderr.writeAll("Try 'digres --help' for more information.\n");
    return exit_usage;
}

fn expectRun(
    args: []const [:0]const u8,
    exit_code: u8,
    expected_stdout: []const u8,
    expected_stderr: []const u8,
) !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout: Writer = .fixed(&stdout_buffer);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr: Writer = .fixed(&stderr_buffer);

    try std.testing.expectEqual(exit_code, try run(args, &stdout, &stderr));
    try std.testing.expectEqualStrings(expected_stdout, stdout.buffered());
    try std.testing.expectEqualStrings(expected_stderr, stderr.buffered());
}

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

test "unknown and extra arguments are named" {
    const hint = "Try 'digres --help' for more information.\n";
    try expectRun(&.{"--bogus"}, exit_usage, "", "digres: unexpected argument '--bogus'\n" ++ hint);
    try expectRun(&.{ "--version", "extra" }, exit_usage, "", "digres: unexpected argument 'extra'\n" ++ hint);
}
