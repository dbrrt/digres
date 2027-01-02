//! Uploads WAL ranges to immutable `WalObject`s and restores them into local WAL segments.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const files_mod = @import("../files.zig");
const Files = files_mod.Files;
const format = @import("format.zig");
const Lsn = @import("../page.zig").Lsn;
const wal_mod = @import("../wal.zig");
const Wal = wal_mod.Wal;

pub const Error = blob_store_mod.Error || wal_mod.Error || error{Corrupt};

pub const Options = struct {
    max_batch_bytes: usize = 1 << 20,
    max_batch_age: Io.Duration = .fromMilliseconds(200),
};

/// Batches WAL records by size and time into `WalObject`s in a `BlobStore`.
pub const WalUploader = struct {
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    system_id: u64,
    epoch: u64,
    uploaded_lsn: Lsn,
    last_upload: Io.Timestamp,
    options: Options,
    mutex: Io.Mutex = .init,

    pub fn init(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        system_id: u64,
        epoch: u64,
        uploaded_lsn: Lsn,
        options: Options,
    ) WalUploader {
        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .system_id = system_id,
            .epoch = epoch,
            .uploaded_lsn = uploaded_lsn,
            .last_upload = Io.Clock.awake.now(io),
            .options = options,
        };
    }

    /// Whether enough bytes have accumulated or enough time has passed since the last upload.
    pub fn shouldUpload(u: *WalUploader, available_lsn: Lsn) bool {
        u.mutex.lockUncancelable(u.io);
        defer u.mutex.unlock(u.io);
        return u.shouldUploadLocked(available_lsn);
    }

    fn shouldUploadLocked(u: *const WalUploader, available_lsn: Lsn) bool {
        if (available_lsn <= u.uploaded_lsn) return false;
        if (available_lsn - u.uploaded_lsn >= u.options.max_batch_bytes) return true;
        const age = u.last_upload.durationTo(Io.Clock.awake.now(u.io));
        return age.nanoseconds >= u.options.max_batch_age.nanoseconds;
    }

    /// Uploads a batch if size or age threshold is met. Returns the uploaded `WalEntry`, or null.
    pub fn uploadIfDue(u: *WalUploader, wal: *Wal) Error!?format.WalEntry {
        const target = wal.end();
        if (!u.shouldUpload(target)) return null;
        return try u.uploadUpTo(wal, target);
    }

    /// Uploads all WAL bytes in `[uploaded_lsn, target_lsn)` as one `WalObject`.
    /// Returns null if `target_lsn <= uploaded_lsn`.
    pub fn uploadUpTo(u: *WalUploader, wal: *Wal, target_lsn: Lsn) Error!?format.WalEntry {
        u.mutex.lockUncancelable(u.io);
        defer u.mutex.unlock(u.io);

        if (target_lsn <= u.uploaded_lsn) return null;
        const start_lsn = u.uploaded_lsn;
        const raw = try wal.readRange(u.gpa, start_lsn, target_lsn);
        defer u.gpa.free(raw);

        const obj: format.WalObject = .{
            .system_id = u.system_id,
            .epoch = u.epoch,
            .start_lsn = start_lsn,
            .end_lsn = target_lsn,
            .data = raw,
        };
        const encoded = try obj.encode(u.gpa);
        defer u.gpa.free(encoded);

        var key_buf: [64]u8 = undefined;
        const key = format.walKey(&key_buf, u.epoch, start_lsn, target_lsn);
        _ = try u.blob_store.put(key, encoded, .none);

        u.uploaded_lsn = target_lsn;
        u.last_upload = Io.Clock.awake.now(u.io);
        return .{ .epoch = u.epoch, .start_lsn = start_lsn, .end_lsn = target_lsn };
    }

    pub fn uploadedLsn(u: *WalUploader) Lsn {
        u.mutex.lockUncancelable(u.io);
        defer u.mutex.unlock(u.io);
        return u.uploaded_lsn;
    }

    pub fn setUploadedLsn(u: *WalUploader, lsn: Lsn) void {
        u.mutex.lockUncancelable(u.io);
        defer u.mutex.unlock(u.io);
        u.uploaded_lsn = lsn;
    }
};

/// Downloads `WalObject`s and writes their WAL bytes into local `wal/` segment files.
pub fn restoreWal(
    gpa: Allocator,
    blob_store: BlobStore,
    files: Files,
    system_id: u64,
    segment_size: u32,
    entries: []const format.WalEntry,
) (blob_store_mod.Error || files_mod.Error || error{Corrupt})!void {
    try files.makePath(wal_mod.directory);
    if (entries.len == 0) return;

    const sorted = try gpa.dupe(format.WalEntry, entries);
    defer gpa.free(sorted);
    std.mem.sort(format.WalEntry, sorted, {}, struct {
        fn lessThan(_: void, a: format.WalEntry, b: format.WalEntry) bool {
            if (a.start_lsn != b.start_lsn) return a.start_lsn < b.start_lsn;
            return a.end_lsn < b.end_lsn;
        }
    }.lessThan);

    var open_number: ?u64 = null;
    var open_file: ?files_mod.File = null;
    defer if (open_file) |f| f.close();

    var prev_end: ?Lsn = null;
    for (sorted) |entry| {
        if (entry.end_lsn < entry.start_lsn) return error.Corrupt;
        if (prev_end) |expected| if (entry.start_lsn > expected) return error.Corrupt;

        var key_buf: [64]u8 = undefined;
        const key = format.walKey(&key_buf, entry.epoch, entry.start_lsn, entry.end_lsn);
        const blob = try blob_store.get(gpa, key);
        defer gpa.free(blob.bytes);

        const decoded = format.WalObject.decode(blob.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt, error.UnsupportedVersion => return error.Corrupt,
        };
        if (decoded.system_id != system_id or
            decoded.epoch != entry.epoch or
            decoded.start_lsn != entry.start_lsn or
            decoded.end_lsn != entry.end_lsn)
        {
            return error.Corrupt;
        }

        var pos = decoded.start_lsn;
        var src_at: usize = 0;
        while (pos < decoded.end_lsn) {
            const number = pos / segment_size;
            const offset = pos % segment_size;
            const chunk_len: usize = @intCast(@min(decoded.end_lsn - pos, segment_size - offset));
            if (open_number == null or open_number.? != number) {
                if (open_file) |f| {
                    try f.sync();
                    f.close();
                }
                open_file = null;
                var path_buf: [32]u8 = undefined;
                const path = std.fmt.bufPrint(&path_buf, wal_mod.directory ++ "/{x:0>16}", .{number}) catch unreachable;
                open_file = try files.open(path, .if_missing);
                open_number = number;
            }
            try open_file.?.write(decoded.data[src_at..][0..chunk_len], offset);
            pos += chunk_len;
            src_at += chunk_len;
        }
        prev_end = @max(prev_end orelse 0, decoded.end_lsn);
    }
    if (open_file) |f| {
        try f.sync();
        f.close();
        open_file = null;
    }
    try files.syncDir(wal_mod.directory);
}

const testing = std.testing;
const MemoryBlobStore = blob_store_mod.MemoryBlobStore;
const Sim = @import("../sim.zig").Sim;

test "wal uploads batch by size and time and replay to the same state" {
    var src_sim: Sim = .init(testing.allocator, 1);
    defer src_sim.deinit();
    var dst_sim: Sim = .init(testing.allocator, 2);
    defer dst_sim.deinit();

    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const blob_store = blobs.store();

    const wal_opts: wal_mod.Options = .{ .segment_size = 512, .buffer_size = wal_mod.max_record_len };
    var wal: Wal = try .create(testing.allocator, src_sim.io(), src_sim.files(), 99, wal_opts);
    defer wal.deinit();

    var uploader: WalUploader = .init(testing.allocator, src_sim.io(), blob_store, 99, 1, 0, .{
        .max_batch_bytes = 300,
        .max_batch_age = .fromMilliseconds(100),
    });

    var uploaded: std.ArrayList(format.WalEntry) = .empty;
    defer uploaded.deinit(testing.allocator);

    // A tiny record does not trigger size batching yet, nor time batching immediately.
    const r1 = try wal.append(.heap, 1, "first-small");
    try testing.expectEqual(null, try uploader.uploadIfDue(&wal));

    // Once max_batch_age elapses, uploadIfDue uploads it.
    try src_sim.io().sleep(.fromMilliseconds(110), .awake);
    const e1 = (try uploader.uploadIfDue(&wal)).?;
    try testing.expectEqual(0, e1.start_lsn);
    try testing.expectEqual(r1.end, e1.end_lsn);
    try uploaded.append(testing.allocator, e1);

    // Enough records to exceed max_batch_bytes trigger immediate upload across WAL segments.
    var payload: [120]u8 = undefined;
    @memset(&payload, 'k');
    var expected_end = r1.end;
    for (0..10) |i| {
        const range = try wal.append(.heap, @intCast(i + 2), &payload);
        expected_end = range.end;
        if (try uploader.uploadIfDue(&wal)) |entry| {
            try uploaded.append(testing.allocator, entry);
        }
    }
    if (try uploader.uploadUpTo(&wal, expected_end)) |entry| {
        try uploaded.append(testing.allocator, entry);
    }

    // Restore on an empty machine and compare every WAL record.
    try restoreWal(testing.allocator, blob_store, dst_sim.files(), 99, wal_opts.segment_size, uploaded.items);
    var restored_wal = (try Wal.open(testing.allocator, dst_sim.io(), dst_sim.files(), 99, 0, wal_opts)).?;
    defer restored_wal.deinit();
    try testing.expectEqual(expected_end, restored_wal.end());

    var src_reader: wal_mod.Reader = try .init(testing.allocator, src_sim.files(), 99, wal_opts.segment_size, 0);
    defer src_reader.deinit();
    var dst_reader: wal_mod.Reader = try .init(testing.allocator, dst_sim.files(), 99, wal_opts.segment_size, 0);
    defer dst_reader.deinit();

    while (try src_reader.next()) |a| {
        const b = (try dst_reader.next()).?;
        try testing.expectEqual(a.start, b.start);
        try testing.expectEqual(a.end, b.end);
        try testing.expectEqual(a.resource, b.resource);
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqualSlices(u8, a.payload, b.payload);
    }
    try testing.expectEqual(null, try dst_reader.next());
}

test "restoreWal rejects damaged or mismatched wal objects" {
    var sim: Sim = .init(testing.allocator, 3);
    defer sim.deinit();
    var blobs: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const blob_store = blobs.store();

    const obj: format.WalObject = .{ .system_id = 7, .epoch = 1, .start_lsn = 0, .end_lsn = 4, .data = "abcd" };
    const encoded = try obj.encode(testing.allocator);
    defer testing.allocator.free(encoded);
    encoded[encoded.len - 1] ^= 0xff;

    var key_buf: [64]u8 = undefined;
    _ = try blob_store.put(format.walKey(&key_buf, 1, 0, 4), encoded, .none);

    const entries = [_]format.WalEntry{.{ .epoch = 1, .start_lsn = 0, .end_lsn = 4 }};
    try testing.expectError(error.Corrupt, restoreWal(testing.allocator, blob_store, sim.files(), 7, 1024, &entries));
}
