//! The file of password verifiers: on each line a verifier, a space, and the name of its user.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;
const Verifier = @import("scram.zig").Verifier;

pub const file_name = "digres.users";

/// Null if the user has no password.
pub fn find(diag: *Diagnostics, arena: Allocator, text: []const u8, user: []const u8) Error!?Verifier {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const verifier_text, const name = split(line) orelse continue;
        if (!std.mem.eql(u8, name, user)) continue;
        const verifier = Verifier.parse(arena, verifier_text) catch return diag.outOfMemory();
        return verifier orelse diag.fail(.data_corrupted, "invalid password verifier for user \"{s}\"", .{user});
    }
    return null;
}

fn split(line: []const u8) ?[2][]const u8 {
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    return .{ line[0..space], line[space + 1 ..] };
}

/// The text of the file with a new password for the user.
pub fn withPassword(
    diag: *Diagnostics,
    io: Io,
    arena: Allocator,
    text: []const u8,
    user: []const u8,
    password: []const u8,
) Error![]const u8 {
    if (user.len == 0 or std.mem.indexOfAny(u8, user, "\n\x00") != null) {
        return diag.fail(.invalid_parameter_value, "invalid user name", .{});
    }
    if (password.len == 0) return diag.fail(.invalid_parameter_value, "the password is empty", .{});
    return replaceLine(io, arena, text, user, password) catch diag.outOfMemory();
}

fn replaceLine(io: Io, arena: Allocator, text: []const u8, user: []const u8, password: []const u8) Allocator.Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const parts = split(line) orelse continue;
        if (!std.mem.eql(u8, parts[1], user)) try result.print(arena, "{s}\n", .{line});
    }
    const verifier = try Verifier.create(io, arena, password);
    try result.print(arena, "{s} {s}\n", .{ try verifier.toText(arena), user });
    return result.items;
}

test "a password is stored for one user and can be replaced" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    const one = try withPassword(&diag, testing.io, a, "", "ann b", "secret");
    const two = try withPassword(&diag, testing.io, a, one, "bob", "other");
    const ann = (try find(&diag, a, two, "ann b")).?;
    try testing.expectEqual(null, try find(&diag, a, two, "ann"));
    const three = try withPassword(&diag, testing.io, a, two, "ann b", "secret");
    try testing.expectEqual(2, std.mem.count(u8, three, "\n"));
    // Each password gets a salt of its own.
    try testing.expect(!std.mem.eql(u8, ann.salt, (try find(&diag, a, three, "ann b")).?.salt));
    try testing.expectError(error.SqlError, withPassword(&diag, testing.io, a, "", "a\nb", "x"));
    try testing.expectError(error.SqlError, withPassword(&diag, testing.io, a, "", "a", ""));
    try testing.expectError(error.SqlError, find(&diag, a, "junk ann", "ann"));
}
