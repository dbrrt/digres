//! Uploads and restores commit-log (`xact`) segments as immutable `XactObject`s.

const std = @import("std");
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const files_mod = @import("../files.zig");
const Files = files_mod.Files;
const format = @import("format.zig");

pub const Error = blob_store_mod.Error || files_mod.Error || error{Corrupt};

pub const directory = "xact";

pub fn uploadXactSegment(
    gpa: Allocator,
    blob_store: BlobStore,
    system_id: u64,
    epoch: u64,
    seq: u64,
    index: u32,
    data: []const u8,
) (blob_store_mod.Error || error{OutOfMemory})!format.XactEntry {
    const obj: format.XactObject = .{
        .system_id = system_id,
        .index = index,
        .data = data,
    };
    const encoded = try obj.encode(gpa);
    defer gpa.free(encoded);

    var key_buf: [48]u8 = undefined;
    const key = format.xactKey(&key_buf, epoch, seq, index);
    _ = try blob_store.put(key, encoded, .none);
    return .{ .index = index, .epoch = epoch, .seq = seq };
}

pub fn restoreXact(
    gpa: Allocator,
    blob_store: BlobStore,
    files: Files,
    system_id: u64,
    entries: []const format.XactEntry,
) Error!void {
    try files.makePath(directory);
    for (entries) |entry| {
        var key_buf: [48]u8 = undefined;
        const key = format.xactKey(&key_buf, entry.epoch, entry.seq, entry.index);
        const blob = try blob_store.get(gpa, key);
        defer gpa.free(blob.bytes);

        const decoded = format.XactObject.decode(blob.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt, error.UnsupportedVersion => return error.Corrupt,
        };
        if (decoded.system_id != system_id or decoded.index != entry.index) return error.Corrupt;

        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, directory ++ "/{x:0>8}", .{entry.index}) catch unreachable;
        try files.replace(path, decoded.data);
    }
}

const testing = std.testing;
const MemoryBlobStore = blob_store_mod.MemoryBlobStore;
const Sim = @import("../sim.zig").Sim;

test "xact upload and restore round trip and reject corruption" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const blob_store = blobs.store();

    const payload = "xact-segment-data-1234567890";
    const entry = try uploadXactSegment(testing.allocator, blob_store, 55, 2, 7, 0, payload);
    try restoreXact(testing.allocator, blob_store, sim.files(), 55, &.{entry});

    const got = try sim.files().readAlloc(testing.allocator, directory ++ "/00000000");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(payload, got);

    try testing.expectError(error.Corrupt, restoreXact(testing.allocator, blob_store, sim.files(), 99, &.{entry}));
}
