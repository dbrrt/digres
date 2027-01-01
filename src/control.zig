//! The control file: what the server must know before it can read anything else.

const std = @import("std");
const Io = std.Io;
const encoding = @import("encoding.zig");
const files_mod = @import("files.zig");
const Files = files_mod.Files;
const first_xid = @import("transactions.zig").first_xid;
const Lsn = @import("page.zig").Lsn;
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;

pub const path = "digres.control";

/// Raised when any persistent format changes.
pub const format_version = 4;

const magic = "DIGRES\x00\x01";
const max_len = 512;

pub const Control = struct {
    /// Tells databases apart, for example when a WAL file turns up in the wrong place.
    system_id: u64,
    /// Where recovery starts.
    checkpoint: Lsn = 0,
    /// No transaction before the checkpoint has this id or a higher one.
    next_xid: u64 = first_xid,

    pub fn create(io: Io) Control {
        var id: [8]u8 = undefined;
        io.random(&id);
        return .{ .system_id = std.mem.readInt(u64, &id, .little) };
    }

    /// Durable on return. A crash leaves the old or the new content.
    pub fn save(control: Control, diag: *Diagnostics, files: Files) SqlError!void {
        var buffer: [max_len]u8 = undefined;
        files.replace(path, control.encode(&buffer)) catch |err|
            return diag.fail(.io_error, "could not write \"{s}\": {t}", .{ path, err });
    }

    /// Returns null if there is no control file.
    pub fn load(diag: *Diagnostics, files: Files) SqlError!?Control {
        const file = files.open(path, .never) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return readFailure(diag, err),
        };
        defer file.close();
        var buffer: [max_len]u8 = undefined;
        const len = file.read(&buffer, 0) catch |err| return readFailure(diag, err);
        return try decode(diag, buffer[0..len]);
    }

    fn readFailure(diag: *Diagnostics, err: files_mod.Error) SqlError {
        return diag.fail(.io_error, "could not read \"{s}\": {t}", .{ path, err });
    }

    fn encode(control: Control, buffer: *[max_len]u8) []const u8 {
        var e: encoding.Encoder = .{ .buffer = buffer };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, control.system_id);
        e.int(u64, control.checkpoint);
        e.int(u64, control.next_xid);
        e.int(u32, encoding.crc32c(e.written()));
        return e.written();
    }

    fn decode(diag: *Diagnostics, bytes: []const u8) SqlError!Control {
        // The version comes first, since another version may have another length and checksum.
        const start = magic.len + 4;
        if (bytes.len < start or !std.mem.startsWith(u8, bytes, magic)) return corrupt(diag);
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) {
            return diag.fail(
                .feature_not_supported,
                "data directory has format version {d}, but this server needs {d}",
                .{ version, format_version },
            );
        }
        return decodeFields(bytes, start) catch corrupt(diag);
    }

    fn decodeFields(bytes: []const u8, start: usize) encoding.Decoder.Error!Control {
        var d: encoding.Decoder = .{ .buffer = bytes, .pos = start };
        const control: Control = .{
            .system_id = try d.int(u64),
            .checkpoint = try d.int(u64),
            .next_xid = try d.int(u64),
        };
        const expected = encoding.crc32c(bytes[0..d.pos]);
        if (try d.int(u32) != expected or d.remaining() != 0) return error.Corrupt;
        return control;
    }

    fn corrupt(diag: *Diagnostics) SqlError {
        return diag.fail(.data_corrupted, "control file \"{s}\" is damaged", .{path});
    }
};

test "damage and other versions are refused" {
    const testing = std.testing;
    var sim: @import("sim.zig").Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const files = sim.files();

    try testing.expectEqual(null, try Control.load(&diag, files));
    var control: Control = .create(sim.io());
    control.checkpoint = 1234;
    control.next_xid = 99;
    try control.save(&diag, files);
    try testing.expectEqual(control, (try Control.load(&diag, files)).?);

    const file = try files.open(path, .never);
    defer file.close();
    const len = try file.length();
    for (0..@intCast(len)) |at| {
        var byte: [1]u8 = undefined;
        _ = try file.read(&byte, at);
        try file.write(&.{byte[0] ^ 2}, at);
        try testing.expectError(error.SqlError, Control.load(&diag, files));
        const is_version = at >= magic.len and at < magic.len + 4;
        try testing.expectEqualStrings(if (is_version) "0A000" else "XX001", diag.report.?.state.code());
        try file.write(&byte, at);
    }
    try file.setLength(len - 1);
    try testing.expectError(error.SqlError, Control.load(&diag, files));
}
