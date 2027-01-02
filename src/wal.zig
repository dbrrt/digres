//! The write-ahead log: every change is described here before the changed page may be written.
//!
//! The log is one endless stream of records, cut into segment files `wal/<number>`. An LSN is a
//! position in that stream. A record is
//!
//!     length u32 | checksum u32 | resource u8 | kind u8 | payload
//!
//! The checksum also covers the LSN and the system id. So what an earlier use of a segment left
//! behind, or a file from another database, does not look like a record.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const encoding = @import("encoding.zig");
const files_mod = @import("files.zig");
const File = files_mod.File;
const Files = files_mod.Files;
const Lsn = @import("page.zig").Lsn;

pub const Error = error{ InputOutput, NoSpaceLeft, OutOfMemory };

/// Who replays a record.
pub const Resource = enum(u8) {
    wal = 1,
    relation = 2,
    heap = 3,
    transaction = 4,
    _,
};

/// Kinds of records of the log itself.
pub const Kind = enum(u8) {
    /// Recovery can start here.
    checkpoint = 1,
};

pub const Record = struct {
    start: Lsn,
    /// Where the next record starts. A page that has this change has at least this LSN.
    end: Lsn,
    resource: Resource,
    kind: u8,
    /// Valid until the next record is read.
    payload: []const u8,

    pub fn isCheckpoint(record: Record) bool {
        return record.resource == .wal and record.kind == @intFromEnum(Kind.checkpoint);
    }
};

pub const Range = struct { start: Lsn, end: Lsn };

pub const RemoteSync = struct {
    ptr: *anyopaque,
    syncFn: *const fn (*anyopaque, lsn: Lsn) Error!void,
};

pub const Backpressure = struct {
    ptr: *anyopaque,
    acquireFn: *const fn (*anyopaque, current_lsn: Lsn, record_len: usize) Error!void,
};

const header_len = 10;
/// Enough for the image of a page and more. Longer lengths are damage.
pub const max_record_len = 32 * 1024;

pub const directory = "wal";

pub const Options = struct {
    segment_size: u32 = 16 << 20,
    /// At least `max_record_len`.
    buffer_size: u32 = 4 << 20,
};

const PathBuffer = [32]u8;

fn pathOf(buffer: *PathBuffer, number: u64) []const u8 {
    return std.fmt.bufPrint(buffer, directory ++ "/{x:0>16}", .{number}) catch unreachable;
}

fn mapError(err: files_mod.Error) Error {
    return switch (err) {
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.OutOfMemory => error.OutOfMemory,
        error.InputOutput, error.AccessDenied, error.FileNotFound, error.PathAlreadyExists => error.InputOutput,
    };
}

/// The checksum of a record, up to its LSN.
fn beginChecksum(system_id: u64, header: *const [header_len]u8) encoding.Crc32c {
    var crc: encoding.Crc32c = .init();
    crc.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, system_id)));
    crc.update(header[0..4]);
    crc.update(header[8..]);
    return crc;
}

fn endChecksum(crc: *encoding.Crc32c, start: Lsn) u32 {
    crc.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, start)));
    return crc.final();
}

/// Reads records in order. A record that is not whole ends the log.
pub const Reader = struct {
    gpa: Allocator,
    files: Files,
    system_id: u64,
    segment_size: u32,
    /// Where the next record starts.
    position: Lsn,
    buffer: []u8,
    /// The part of the log that `buffer[0..len]` holds.
    buffer_start: Lsn,
    len: usize = 0,
    file: ?File = null,
    file_number: u64 = 0,

    pub fn init(gpa: Allocator, files: Files, system_id: u64, segment_size: u32, position: Lsn) Error!Reader {
        return .{
            .gpa = gpa,
            .files = files,
            .system_id = system_id,
            .segment_size = segment_size,
            .position = position,
            .buffer = try gpa.alloc(u8, 8 * max_record_len),
            .buffer_start = position,
        };
    }

    pub fn deinit(r: *Reader) void {
        if (r.file) |file| file.close();
        r.gpa.free(r.buffer);
        r.* = undefined;
    }

    /// Returns null at the end of the log, which is then at `position`.
    pub fn next(r: *Reader) Error!?Record {
        const header = (try r.peek(header_len) orelse return null)[0..header_len];
        const len = std.mem.readInt(u32, header[0..4], .little);
        if (len < header_len or len > max_record_len) return null;
        const bytes = try r.peek(len) orelse return null;

        var crc = beginChecksum(r.system_id, bytes[0..header_len]);
        crc.update(bytes[header_len..]);
        if (std.mem.readInt(u32, bytes[4..8], .little) != endChecksum(&crc, r.position)) return null;
        const start = r.position;
        r.position += len;
        return .{
            .start = start,
            .end = r.position,
            .resource = @enumFromInt(bytes[8]),
            .kind = bytes[9],
            .payload = bytes[header_len..],
        };
    }

    /// The next bytes of the log, or null if there are not that many.
    fn peek(r: *Reader, len: usize) Error!?[]const u8 {
        var at: usize = @intCast(r.position - r.buffer_start);
        if (at + len > r.len) {
            std.mem.copyForwards(u8, r.buffer, r.buffer[at..r.len]);
            r.buffer_start = r.position;
            r.len -= at;
            at = 0;
            while (r.len < len) {
                const count = try r.readSome(r.buffer_start + r.len, r.buffer[r.len..]);
                if (count == 0) return null;
                r.len += count;
            }
        }
        return r.buffer[at..][0..len];
    }

    /// Reads up to the end of a segment. Returns 0 at the end of the log.
    fn readSome(r: *Reader, lsn: Lsn, buffer: []u8) Error!usize {
        const number = lsn / r.segment_size;
        const offset = lsn % r.segment_size;
        if (r.file == null or r.file_number != number) {
            if (r.file) |file| file.close();
            r.file = null;
            var path: PathBuffer = undefined;
            r.file = r.files.open(pathOf(&path, number), .never) catch |err| {
                return if (err == error.FileNotFound) 0 else mapError(err);
            };
            r.file_number = number;
        }
        const wanted: usize = @intCast(@min(buffer.len, r.segment_size - offset));
        return r.file.?.read(buffer[0..wanted], offset) catch |err| return mapError(err);
    }
};

/// Adds records. After any failure the state of the disk is unknown, so nothing more is written
/// until the log is opened again.
pub const Wal = struct {
    gpa: Allocator,
    io: Io,
    files: Files,
    system_id: u64,
    segment_size: u32,
    /// Byte `p` of the log is at `p % buffer.len` until it was written.
    buffer: []u8,

    insert_mutex: Io.Mutex = .init,
    /// The end of the log. Guarded by `insert_mutex`.
    inserted: Lsn,
    /// Where recovery will start. Changed with `insert_mutex`.
    redo: std.atomic.Value(Lsn),

    /// Taken before `insert_mutex`. Whoever waits for it may find that the work is done.
    write_mutex: Io.Mutex = .init,
    /// Changed with `write_mutex`.
    written: std.atomic.Value(Lsn),
    flushed: std.atomic.Value(Lsn),
    /// The segment that is being written.
    file: ?File = null,
    failed: std.atomic.Value(bool) = .init(false),

    /// Guards `is_flushing`. Commits wait here and not for `write_mutex`: whoever holds that could
    /// take it again and again before the others learn that their part is durable.
    flush_mutex: Io.Mutex = .init,
    flush_done: Io.Condition = .init,
    is_flushing: bool = false,
    flush_count: std.atomic.Value(u64) = .init(0),
    remote_sync: ?RemoteSync = null,
    backpressure: ?Backpressure = null,
    local_sync: bool = true,

    /// Starts the log of a new database.
    pub fn create(gpa: Allocator, io: Io, files: Files, system_id: u64, options: Options) Error!Wal {
        files.makePath(directory) catch |err| return mapError(err);
        var w = try initAt(gpa, io, files, system_id, options, 0, 0);
        errdefer w.deinit();
        _ = try w.beginCheckpoint();
        try w.flush(w.end());
        return w;
    }

    /// Finds the end of the log and removes what a crash left after it. Returns null if the log
    /// has no checkpoint at `redo`, so it is not the log of this database.
    pub fn open(gpa: Allocator, io: Io, files: Files, system_id: u64, redo: Lsn, options: Options) Error!?Wal {
        files.makePath(directory) catch |err| return mapError(err);
        const log_end = end: {
            var reader: Reader = try .init(gpa, files, system_id, options.segment_size, redo);
            defer reader.deinit();
            const first = try reader.next() orelse return null;
            if (!first.isCheckpoint()) return null;
            while (try reader.next()) |_| {}
            break :end reader.position;
        };
        try cutAt(gpa, files, options.segment_size, log_end);
        return try initAt(gpa, io, files, system_id, options, log_end, redo);
    }

    fn initAt(gpa: Allocator, io: Io, files: Files, system_id: u64, options: Options, at: Lsn, redo: Lsn) Error!Wal {
        std.debug.assert(options.buffer_size >= max_record_len);
        return .{
            .gpa = gpa,
            .io = io,
            .files = files,
            .system_id = system_id,
            .segment_size = options.segment_size,
            .buffer = try gpa.alloc(u8, options.buffer_size),
            .inserted = at,
            .redo = .init(redo),
            .written = .init(at),
            .flushed = .init(at),
        };
    }

    pub fn deinit(w: *Wal) void {
        if (w.file) |file| file.close();
        w.gpa.free(w.buffer);
        w.* = undefined;
    }

    /// Old bytes after the end must go: once new records lead up to them, they could look valid.
    ///
    /// The last segment is written again, since its sync may have failed before the restart. Then
    /// the system shows its content but may not have stored it, and would not report that again.
    fn cutAt(gpa: Allocator, files: Files, segment_size: u32, at: Lsn) Error!void {
        const last = at / segment_size;
        const names = files.list(gpa, directory) catch |err| return mapError(err);
        defer Files.freeList(gpa, names);
        var path: PathBuffer = undefined;
        for (names) |name| {
            const number = std.fmt.parseInt(u64, name, 16) catch continue;
            if (number > last) files.delete(pathOf(&path, number)) catch |err| return mapError(err);
        }
        files.syncDir(directory) catch |err| return mapError(err);

        const bytes = try gpa.alloc(u8, @intCast(at % segment_size));
        defer gpa.free(bytes);
        if (bytes.len > 0) {
            const file = files.open(pathOf(&path, last), .never) catch |err| return mapError(err);
            defer file.close();
            if ((file.read(bytes, 0) catch |err| return mapError(err)) != bytes.len) return error.InputOutput;
        }
        files.replace(pathOf(&path, last), bytes) catch |err| return mapError(err);
    }

    /// Nothing more may reach the disk until the next start.
    pub fn fail(w: *Wal) void {
        w.failed.store(true, .release);
    }

    pub fn hasFailed(w: *const Wal) bool {
        return w.failed.load(.acquire);
    }

    pub fn end(w: *Wal) Lsn {
        w.insert_mutex.lockUncancelable(w.io);
        defer w.insert_mutex.unlock(w.io);
        return w.inserted;
    }

    /// Bytes of log that recovery has to read, apart from the checkpoint record.
    pub fn sizeSinceCheckpoint(w: *Wal) u64 {
        return w.end() - w.redo.load(.acquire) - header_len;
    }

    /// Adds a record. It is durable after `flush` of its end.
    pub fn append(w: *Wal, resource: Resource, kind: u8, payload: []const u8) Error!Range {
        return (try w.insert(resource, kind, &.{payload}, .always)).?;
    }

    /// Like `append`, but returns null if a checkpoint has begun since `redo` was read.
    pub fn appendSince(w: *Wal, redo: Lsn, resource: Resource, kind: u8, parts: []const []const u8) Error!?Range {
        return w.insert(resource, kind, parts, .{ .since = redo });
    }

    /// Adds a checkpoint record and lets recovery start at it, once the control file says so.
    pub fn beginCheckpoint(w: *Wal) Error!Range {
        return (try w.insert(.wal, @intFromEnum(Kind.checkpoint), &.{}, .starts_checkpoint)).?;
    }

    const Mode = union(enum) { always, since: Lsn, starts_checkpoint };

    fn insert(w: *Wal, resource: Resource, kind: u8, parts: []const []const u8, mode: Mode) Error!?Range {
        var len: usize = header_len;
        for (parts) |part| len += part.len;
        std.debug.assert(len <= max_record_len);
        var header: [header_len]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @intCast(len), .little);
        header[8] = @intFromEnum(resource);
        header[9] = kind;
        var crc = beginChecksum(w.system_id, &header);
        for (parts) |part| crc.update(part);

        if (mode != .starts_checkpoint) {
            if (w.backpressure) |bp| try bp.acquireFn(bp.ptr, w.end(), len);
        }

        w.insert_mutex.lockUncancelable(w.io);
        while (w.inserted + len - w.written.load(.acquire) > w.buffer.len) {
            w.insert_mutex.unlock(w.io);
            try w.writeOut();
            w.insert_mutex.lockUncancelable(w.io);
        }
        defer w.insert_mutex.unlock(w.io);
        if (w.hasFailed()) return error.InputOutput;
        const start = w.inserted;
        switch (mode) {
            .always => {},
            .since => |redo| if (w.redo.load(.monotonic) != redo) return null,
            .starts_checkpoint => w.redo.store(start, .release),
        }
        std.mem.writeInt(u32, header[4..8], endChecksum(&crc, start), .little);
        w.put(&header);
        for (parts) |part| w.put(part);
        return .{ .start = start, .end = w.inserted };
    }

    fn put(w: *Wal, bytes: []const u8) void {
        const at: usize = @intCast(w.inserted % w.buffer.len);
        const first = @min(bytes.len, w.buffer.len - at);
        @memcpy(w.buffer[at..][0..first], bytes[0..first]);
        @memcpy(w.buffer[0 .. bytes.len - first], bytes[first..]);
        w.inserted += bytes.len;
    }

    /// Makes the log durable up to an LSN. Commits that arrive while another is being flushed
    /// wait for it, and then share the next flush.
    pub fn flush(w: *Wal, lsn: Lsn) Error!void {
        if (w.hasFailed()) return error.InputOutput;
        if (w.flushed.load(.acquire) >= lsn) return;
        w.flush_mutex.lockUncancelable(w.io);
        defer w.flush_mutex.unlock(w.io);
        while (true) {
            if (w.hasFailed()) return error.InputOutput;
            if (w.flushed.load(.acquire) >= lsn) return;
            if (!w.is_flushing) break;
            w.flush_done.waitUncancelable(w.io, &w.flush_mutex);
        }
        w.is_flushing = true;
        w.flush_mutex.unlock(w.io);
        defer {
            w.flush_mutex.lockUncancelable(w.io);
            w.is_flushing = false;
            w.flush_done.broadcast(w.io);
        }
        try w.flushPending();
    }

    fn flushPending(w: *Wal) Error!void {
        if (w.hasFailed()) return error.InputOutput;
        errdefer w.fail();
        const target = target: {
            w.write_mutex.lockUncancelable(w.io);
            defer w.write_mutex.unlock(w.io);
            try w.writePending();
            const written = w.written.load(.acquire);
            if (w.remote_sync == null) {
                if (w.flushed.load(.acquire) == written) return;
                w.file.?.sync() catch |err| return mapError(err);
                w.flushed.store(written, .release);
                _ = w.flush_count.fetchAdd(1, .monotonic);
                return;
            }
            if (w.local_sync) {
                if (w.file) |file| file.sync() catch |err| return mapError(err);
            }
            break :target written;
        };
        if (w.flushed.load(.acquire) >= target) return;
        try w.remote_sync.?.syncFn(w.remote_sync.?.ptr, target);
        w.flushed.store(target, .release);
        _ = w.flush_count.fetchAdd(1, .monotonic);
    }

    /// Frees the buffer without waiting for the disk.
    fn writeOut(w: *Wal) Error!void {
        w.write_mutex.lockUncancelable(w.io);
        defer w.write_mutex.unlock(w.io);
        if (w.hasFailed()) return error.InputOutput;
        errdefer w.fail();
        try w.writePending();
    }

    /// Writes buffered records up to `end_lsn` to local segments if needed, and returns the raw
    /// bytes in `[start, end_lsn)`.
    pub fn readRange(w: *Wal, gpa: Allocator, start: Lsn, end_lsn: Lsn) Error![]u8 {
        if (end_lsn <= start) return try gpa.alloc(u8, 0);
        const bytes = try gpa.alloc(u8, @intCast(end_lsn - start));
        errdefer gpa.free(bytes);

        w.write_mutex.lockUncancelable(w.io);
        defer w.write_mutex.unlock(w.io);
        if (w.hasFailed()) return error.InputOutput;
        try w.writePending();
        if (end_lsn > w.written.load(.acquire)) return error.InputOutput;

        var pos = start;
        var out_at: usize = 0;
        while (pos < end_lsn) {
            const number = pos / w.segment_size;
            const offset = pos % w.segment_size;
            const chunk_len: usize = @intCast(@min(end_lsn - pos, w.segment_size - offset));
            var path: PathBuffer = undefined;
            const file = w.files.open(pathOf(&path, number), .never) catch |err| return mapError(err);
            defer file.close();
            const got = file.read(bytes[out_at..][0..chunk_len], offset) catch |err| return mapError(err);
            if (got != chunk_len) return error.InputOutput;
            pos += chunk_len;
            out_at += chunk_len;
        }
        return bytes;
    }

    fn writePending(w: *Wal) Error!void {
        const target = w.end();
        var at = w.written.load(.acquire);
        while (at < target) {
            const offset = at % w.segment_size;
            if (w.file == null) w.file = try w.openSegment(at / w.segment_size);
            const buffer_at: usize = @intCast(at % w.buffer.len);
            const len: usize = @intCast(@min(target - at, w.segment_size - offset, w.buffer.len - buffer_at));
            w.file.?.write(w.buffer[buffer_at..][0..len], offset) catch |err| return mapError(err);
            at += len;
            if (at % w.segment_size == 0) {
                // Only the last segment ever holds bytes that are not durable.
                if (w.local_sync or w.remote_sync == null) w.file.?.sync() catch |err| return mapError(err);
                w.file.?.close();
                w.file = null;
                if (w.remote_sync == null) w.flushed.store(at, .release);
            }
            w.written.store(at, .release);
        }
    }

    fn openSegment(w: *Wal, number: u64) Error!File {
        var buffer: PathBuffer = undefined;
        const path = pathOf(&buffer, number);
        return w.files.open(path, .never) catch |err| {
            if (err != error.FileNotFound) return mapError(err);
            const file = w.files.open(path, .exclusive) catch |create_err| return mapError(create_err);
            errdefer file.close();
            w.files.syncDir(directory) catch |sync_err| return mapError(sync_err);
            return file;
        };
    }

    /// Gives segments before `redo` a new place ahead of the log, up to `spare_count`, and deletes
    /// the others. The control file must already say that recovery starts at `redo`.
    pub fn recycle(w: *Wal, redo: Lsn, spare_count: u32) Error!void {
        // No segment may be created in the meantime.
        w.write_mutex.lockUncancelable(w.io);
        defer w.write_mutex.unlock(w.io);
        const names = w.files.list(w.gpa, directory) catch |err| return mapError(err);
        defer Files.freeList(w.gpa, names);
        // Otherwise the log could go on in a segment whose new name is not durable.
        errdefer w.fail();

        const first_needed = redo / w.segment_size;
        const current = w.written.load(.acquire) / w.segment_size;
        var last = current;
        for (names) |name| last = @max(last, std.fmt.parseInt(u64, name, 16) catch continue);
        for (names) |name| {
            const number = std.fmt.parseInt(u64, name, 16) catch continue;
            if (number >= first_needed) continue;
            var old: PathBuffer = undefined;
            var new: PathBuffer = undefined;
            const result = if (last < current + spare_count) renamed: {
                last += 1;
                break :renamed w.files.rename(pathOf(&old, number), pathOf(&new, last));
            } else w.files.delete(pathOf(&old, number));
            result catch |err| return mapError(err);
        }
        w.files.syncDir(directory) catch |err| return mapError(err);
    }
};

const testing = std.testing;
const Sim = @import("sim.zig").Sim;
const test_options: Options = .{ .segment_size = 1000, .buffer_size = max_record_len };

/// Record `i` of a test: different lengths and contents.
fn testPayload(buffer: *[3000]u8, i: u64) []const u8 {
    var prng: std.Random.DefaultPrng = .init(i);
    const len = prng.random().uintLessThan(usize, if (i % 10 == 0) 3000 else 60);
    prng.random().bytes(buffer[0..len]);
    return buffer[0..len];
}

fn expectRecords(files: Files, first: u64, count: u64, redo: Lsn) !Lsn {
    var reader: Reader = try .init(testing.allocator, files, 7, test_options.segment_size, redo);
    defer reader.deinit();
    try testing.expect((try reader.next()).?.isCheckpoint());
    var buffer: [3000]u8 = undefined;
    for (first..first + count) |i| {
        const record = (try reader.next()).?;
        try testing.expectEqual(.heap, record.resource);
        try testing.expectEqual(@as(u8, @truncate(i)), record.kind);
        try testing.expectEqualSlices(u8, testPayload(&buffer, i), record.payload);
    }
    try testing.expectEqual(null, try reader.next());
    return reader.position;
}

test "records read back in order across segments" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    const files = sim.files();
    var end: Lsn = undefined;
    {
        var w: Wal = try .create(testing.allocator, testing.io, files, 7, test_options);
        defer w.deinit();
        var buffer: [3000]u8 = undefined;
        for (0..500) |i| {
            const range = try w.append(.heap, @truncate(i), testPayload(&buffer, i));
            end = range.end;
            if (i % 50 == 0) try w.flush(range.end);
        }
        try w.flush(end);
        try testing.expectEqual(end, w.end());
    }
    try testing.expectEqual(end, try expectRecords(files, 0, 500, 0));
    try testing.expectEqual(null, try Wal.open(testing.allocator, testing.io, files, 8, 0, test_options));
    try testing.expectEqual(null, try Wal.open(testing.allocator, testing.io, files, 7, 10, test_options));
    var w = (try Wal.open(testing.allocator, testing.io, files, 7, 0, test_options)).?;
    defer w.deinit();
    try testing.expectEqual(end, w.end());
}

test "a damaged tail is detected exactly" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    const files = sim.files();
    var ends: [31]Lsn = undefined;
    {
        var w: Wal = try .create(testing.allocator, testing.io, files, 7, .{ .buffer_size = max_record_len });
        defer w.deinit();
        ends[0] = w.end();
        var buffer: [3000]u8 = undefined;
        for (1..ends.len) |i| {
            const payload = testPayload(&buffer, i);
            ends[i] = (try w.append(.heap, @intCast(i), payload[0..@min(payload.len, 20)])).end;
        }
        try w.flush(ends[ends.len - 1]);
    }
    var path: PathBuffer = undefined;
    const file = try files.open(pathOf(&path, 0), .never);
    defer file.close();

    const len: usize = @intCast(ends[ends.len - 1]);
    const original = try files.readAlloc(testing.allocator, pathOf(&path, 0));
    defer testing.allocator.free(original);
    try testing.expectEqual(len, original.len);
    for (0..len) |at| {
        for ([_]enum { flip, cut }{ .flip, .cut }) |damage| {
            switch (damage) {
                .flip => try file.write(&.{original[at] ^ 0x10}, at),
                .cut => try file.setLength(at),
            }
            // Everything before the damaged record, and nothing else.
            var expected: Lsn = 0;
            for (ends) |end| if (end <= at) {
                expected = end;
            };
            var reader: Reader = try .init(testing.allocator, files, 7, 16 << 20, 0);
            defer reader.deinit();
            while (try reader.next()) |_| {}
            try testing.expectEqual(expected, reader.position);
            try file.write(original, 0);
        }
    }
}

test "flushed records survive crashes, and nothing old comes back" {
    for (0..300) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var sim: Sim = .init(testing.allocator, seed);
        defer sim.deinit();
        const files = sim.files();
        var created: Wal = try .create(testing.allocator, testing.io, files, 7, test_options);
        created.deinit();

        // What each record held, as far as it may be in the log.
        var written: std.ArrayList(u64) = .empty;
        defer written.deinit(testing.allocator);
        var flushed: usize = 0;
        var next: u64 = 1;
        for (0..6) |_| {
            {
                var w = (try Wal.open(testing.allocator, testing.io, files, 7, 0, test_options)).?;
                defer w.deinit();
                sim.crash_after = sim.random().uintLessThan(u64, 60);
                while (true) : (next += 1) {
                    var buffer: [8]u8 = undefined;
                    std.mem.writeInt(u64, &buffer, next, .little);
                    const range = w.append(.heap, 0, &buffer) catch break;
                    try written.append(testing.allocator, next);
                    if (sim.random().uintLessThan(u8, 3) > 0) continue;
                    w.flush(range.end) catch break;
                    flushed = written.items.len;
                }
                try testing.expect(w.hasFailed());
                try testing.expectError(error.InputOutput, w.append(.heap, 0, ""));
                try testing.expectError(error.InputOutput, w.flush(0));
            }
            try sim.crash();

            var reader: Reader = try .init(testing.allocator, files, 7, test_options.segment_size, 0);
            defer reader.deinit();
            try testing.expect((try reader.next()).?.isCheckpoint());
            var count: usize = 0;
            while (try reader.next()) |record| : (count += 1) {
                try testing.expect(count < written.items.len);
                try testing.expectEqual(written.items[count], std.mem.readInt(u64, record.payload[0..8], .little));
            }
            try testing.expect(count >= flushed);
            written.shrinkRetainingCapacity(count);
            flushed = count;
        }
    }
}

test "a restart after a failed sync does not trust what the system shows" {
    for (0..100) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var sim: Sim = .init(testing.allocator, seed);
        defer sim.deinit();
        const files = sim.files();
        var first: u64 = 0;
        {
            var w: Wal = try .create(testing.allocator, testing.io, files, 7, test_options);
            defer w.deinit();
            sim.faults.sync = 300;
            var buffer: [3000]u8 = undefined;
            while (true) : (first += 1) {
                const range = w.append(.heap, @truncate(first), testPayload(&buffer, first)) catch break;
                w.flush(range.end) catch {
                    first += 1;
                    break;
                };
            }
            sim.faults.sync = 0;
        }
        // The process starts again, but the system does not.
        var w = (try Wal.open(testing.allocator, testing.io, files, 7, 0, test_options)).?;
        defer w.deinit();
        const found = count: {
            var reader: Reader = try .init(testing.allocator, files, 7, test_options.segment_size, 0);
            defer reader.deinit();
            var count: u64 = 0;
            while (try reader.next()) |_| count += 1;
            break :count count - 1;
        };
        try testing.expect(found <= first);
        var buffer: [3000]u8 = undefined;
        try w.flush((try w.append(.heap, @truncate(found), testPayload(&buffer, found))).end);
        try sim.crash();
        _ = try expectRecords(files, 0, found + 1, 0);
    }
}

test "old segments are used again" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    const files = sim.files();
    var w: Wal = try .create(testing.allocator, testing.io, files, 7, test_options);
    defer w.deinit();
    var buffer: [3000]u8 = undefined;
    for (0..20) |round| {
        const redo = (try w.beginCheckpoint()).start;
        try w.flush(w.end());
        try w.recycle(redo, 3);
        for (0..30) |i| _ = try w.append(.heap, @intCast(i), testPayload(&buffer, i));
        try w.flush(w.end());
        const end = try expectRecords(files, 0, 30, redo);
        try testing.expectEqual(w.end(), end);

        const names = try files.list(testing.allocator, directory);
        defer Files.freeList(testing.allocator, names);
        errdefer std.debug.print("round {d}: {d} segments\n", .{ round, names.len });
        try testing.expect(names.len <= (end - redo) / test_options.segment_size + 2 + 3);
    }
}

test "concurrent records are whole" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_files: files_mod.DirFiles = .{ .io = io, .dir = tmp.dir };
    const files = dir_files.files();
    const thread_count = 8;
    const per_thread = 2000;
    var w: Wal = try .create(testing.allocator, io, files, 7, .{ .segment_size = 100_000, .buffer_size = max_record_len });
    defer w.deinit();
    const Worker = struct {
        fn run(wal: *Wal, id: u8, failures: *std.atomic.Value(u32)) void {
            for (0..per_thread) |i| {
                var bytes: [70]u8 = @splat(id);
                std.mem.writeInt(u32, bytes[0..4], @intCast(i), .little);
                _ = wal.append(.heap, id, bytes[0 .. 4 + i % 66]) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                };
            }
        }
    };
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    for (0..thread_count) |id| try group.concurrent(io, Worker.run, .{ &w, @as(u8, @intCast(id)), &failures });
    try group.await(io);
    try testing.expectEqual(0, failures.load(.monotonic));
    try w.flush(w.end());

    var reader: Reader = try .init(testing.allocator, files, 7, 100_000, 0);
    defer reader.deinit();
    _ = try reader.next();
    var counts: [thread_count]u32 = @splat(0);
    while (try reader.next()) |record| {
        const count = &counts[record.kind];
        try testing.expectEqual(count.*, std.mem.readInt(u32, record.payload[0..4], .little));
        try testing.expect(std.mem.allEqual(u8, record.payload[4..], record.kind));
        count.* += 1;
    }
    for (counts) |count| try testing.expectEqual(per_thread, count);
}

const SlowSync = struct {
    var inner: *const Files.VTable = undefined;

    fn sync(ctx: *anyopaque, handle: files_mod.Handle) files_mod.Error!void {
        testing.io.sleep(.fromMilliseconds(2), .awake) catch {};
        return inner.sync(ctx, handle);
    }

    fn commit(w: *Wal, count: usize, failures: *std.atomic.Value(u32)) void {
        for (0..count) |_| {
            const range = w.append(.heap, 1, "row") catch {
                _ = failures.fetchAdd(1, .monotonic);
                return;
            };
            w.flush(range.end) catch {
                _ = failures.fetchAdd(1, .monotonic);
            };
        }
    }
};

test "more clients need fewer flushes per commit" {
    var flushes: [3]u64 = undefined;
    const commits = 64;
    for ([_]usize{ 1, 4, 16 }, &flushes) |clients, *count| {
        // Only whoever writes the log uses the files, so one thread at a time.
        var sim: Sim = .init(testing.allocator, 1);
        defer sim.deinit();
        var files = sim.files();
        SlowSync.inner = files.vtable;
        var vtable = files.vtable.*;
        vtable.sync = SlowSync.sync;
        files.vtable = &vtable;

        var w: Wal = try .create(testing.allocator, testing.io, files, 7, .{ .buffer_size = max_record_len });
        defer w.deinit();
        const before = w.flush_count.load(.monotonic);
        var failures: std.atomic.Value(u32) = .init(0);
        var group: Io.Group = .init;
        for (0..clients) |_| try group.concurrent(testing.io, SlowSync.commit, .{ &w, commits / clients, &failures });
        try group.await(testing.io);
        try testing.expectEqual(0, failures.load(.monotonic));
        count.* = w.flush_count.load(.monotonic) - before;
    }
    try testing.expectEqual(commits, flushes[0]);
    try testing.expect(flushes[1] < commits * 3 / 4);
    try testing.expect(flushes[2] < flushes[1]);
}
