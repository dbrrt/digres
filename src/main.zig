const std = @import("std");
const digres = @import("digres");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdin_buffer: [1024]u8 = undefined;
    var stdin: std.Io.File.Reader = .init(.stdin(), init.io, &stdin_buffer);
    var stdout_buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);

    const user_args = if (args.len > 0) args[1..] else args;
    const exit_code = try digres.cli.run(.{
        .io = init.io,
        .gpa = init.gpa,
        .stdin = &stdin.interface,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
        .environ = init.environ_map,
    }, user_args);

    try stdout.interface.flush();
    try stderr.interface.flush();
    return exit_code;
}
