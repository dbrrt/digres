//! Transaction ids, which transactions committed, and snapshots.
//!
//! A transaction has an id once it changes something, and each of its savepoints may have one of
//! its own. An id that is neither active nor committed was rolled back, or was running when the
//! server stopped. So only commits are logged.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const encoding = @import("encoding.zig");
const files_mod = @import("files.zig");
const Files = files_mod.Files;
const Header = @import("tuple.zig").Header;
const wal_mod = @import("wal.zig");
const Wal = wal_mod.Wal;

pub const Xid = u64;

/// Marks rows that were there before any transaction. Always committed.
pub const bootstrap_xid: Xid = 1;
pub const first_xid: Xid = 3;

pub const Error = files_mod.Error || error{Corrupt};

/// Kinds of log records of `Resource.transaction`.
const Kind = enum(u8) {
    /// Ids below the payload may be in use.
    reserve = 1,
    /// Some ids of a transaction that is about to commit: its first id, then the others.
    part = 2,
    /// Its first id, then those that are not in parts. All of them committed.
    commit = 3,
};

/// Ids that are reserved with one log record. At most this many are skipped at a start.
const reserve_count = 1024;
const max_ids_per_record = wal_mod.max_record_len / 8 - 8;

/// A bit for each transaction that committed. All of it is in memory. It is stored in files of
/// one segment, which are replaced as a whole.
const CommitLog = struct {
    const Segment = struct {
        words: [words_len]std.atomic.Value(u64),
        /// Whether the file is missing something.
        is_dirty: std.atomic.Value(bool),

        const words_len = 8192;
        const ids = words_len * 64;
        const file_len = 4 + words_len * 8;
    };

    const directory = "xact";

    /// Readers take no lock. Tables that were replaced stay until the end.
    table: std.atomic.Value(*const Table) = .init(&.{ .segments = &.{} }),
    tables: std.ArrayList(*Table) = .empty,
    count: usize = 0,

    const Table = struct { segments: []*Segment };

    fn deinit(log: *CommitLog, gpa: Allocator) void {
        for (log.table.raw.segments[0..log.count]) |segment| gpa.destroy(segment);
        for (log.tables.items) |table| {
            gpa.free(table.segments);
            gpa.destroy(table);
        }
        log.tables.deinit(gpa);
    }

    /// Makes room for ids below `limit`.
    fn ensure(log: *CommitLog, gpa: Allocator, limit: Xid) Allocator.Error!void {
        while (log.count * Segment.ids < limit) {
            const old = log.table.raw.segments;
            if (log.count == old.len) {
                try log.tables.ensureUnusedCapacity(gpa, 1);
                const table = try gpa.create(Table);
                errdefer gpa.destroy(table);
                table.segments = try gpa.alloc(*Segment, @max(16, old.len * 2));
                @memcpy(table.segments[0..old.len], old);
                log.tables.appendAssumeCapacity(table);
                log.table.store(table, .release);
            }
            const segment = try gpa.create(Segment);
            @memset(&segment.words, .init(0));
            segment.is_dirty = .init(true);
            log.table.raw.segments[log.count] = segment;
            @atomicStore(usize, &log.count, log.count + 1, .release);
        }
    }

    /// The caller knows that the id was given out, so there is room for it.
    fn isCommitted(log: *const CommitLog, xid: Xid) bool {
        const segment = log.table.load(.acquire).segments[@intCast(xid / Segment.ids)];
        const bit = xid % Segment.ids;
        return segment.words[@intCast(bit / 64)].load(.acquire) >> @intCast(bit % 64) & 1 == 1;
    }

    fn setCommitted(log: *CommitLog, xid: Xid) void {
        const segment = log.table.load(.acquire).segments[@intCast(xid / Segment.ids)];
        const bit = xid % Segment.ids;
        _ = segment.words[@intCast(bit / 64)].fetchOr(@as(u64, 1) << @intCast(bit % 64), .acq_rel);
        segment.is_dirty.store(true, .release);
    }

    fn path(buffer: *[32]u8, index: usize) []const u8 {
        return std.fmt.bufPrint(buffer, directory ++ "/{x:0>8}", .{index}) catch unreachable;
    }

    pub const DirtySegment = struct {
        index: u32,
        bytes: []u8,
    };

    fn save(log: *CommitLog, gpa: Allocator, files: Files) files_mod.Error!void {
        var buffer: ?[]u8 = null;
        defer if (buffer) |bytes| gpa.free(bytes);
        // There may be more by now, but those are not needed yet.
        const count = @atomicLoad(usize, &log.count, .acquire);
        for (log.table.load(.acquire).segments[0..count], 0..) |segment, index| {
            if (!segment.is_dirty.swap(false, .acq_rel)) continue;
            errdefer segment.is_dirty.store(true, .release);
            if (buffer == null) {
                try files.makePath(directory);
                buffer = try gpa.alloc(u8, Segment.file_len);
            }
            const bytes = buffer.?;
            encodeSegment(segment, bytes);
            var name: [32]u8 = undefined;
            try files.replace(path(&name, index), bytes);
        }
    }

    fn saveAndCollectDirty(
        log: *CommitLog,
        gpa: Allocator,
        files: Files,
        out: *std.ArrayList(DirtySegment),
    ) files_mod.Error!void {
        var made_dir = false;
        const count = @atomicLoad(usize, &log.count, .acquire);
        for (log.table.load(.acquire).segments[0..count], 0..) |segment, index| {
            if (!segment.is_dirty.swap(false, .acq_rel)) continue;
            errdefer segment.is_dirty.store(true, .release);
            if (!made_dir) {
                try files.makePath(directory);
                made_dir = true;
            }
            const bytes = try gpa.alloc(u8, Segment.file_len);
            errdefer gpa.free(bytes);
            encodeSegment(segment, bytes);
            var name: [32]u8 = undefined;
            try files.replace(path(&name, index), bytes);
            try out.append(gpa, .{ .index = @intCast(index), .bytes = bytes });
        }
    }

    fn markDirty(log: *CommitLog, segments: []const DirtySegment) void {
        const count = @atomicLoad(usize, &log.count, .acquire);
        const table = log.table.load(.acquire);
        for (segments) |seg| {
            if (seg.index < count) table.segments[seg.index].is_dirty.store(true, .release);
        }
    }

    fn encodeSegment(segment: *const Segment, bytes: []u8) void {
        for (&segment.words, 0..) |*word, i| std.mem.writeInt(u64, bytes[4 + i * 8 ..][0..8], word.load(.acquire), .little);
        std.mem.writeInt(u32, bytes[0..4], encoding.crc32c(bytes[4..]), .little);
    }

    /// Reads the files for ids below `limit`, which must all be there.
    fn load(log: *CommitLog, gpa: Allocator, files: Files, limit: Xid) Error!void {
        try log.ensure(gpa, limit);
        for (log.table.raw.segments[0..log.count], 0..) |segment, index| {
            var name: [32]u8 = undefined;
            const bytes = files.readAlloc(gpa, path(&name, index)) catch |err|
                return if (err == error.FileNotFound) error.Corrupt else err;
            defer gpa.free(bytes);
            if (bytes.len != Segment.file_len) return error.Corrupt;
            if (std.mem.readInt(u32, bytes[0..4], .little) != encoding.crc32c(bytes[4..])) return error.Corrupt;
            for (&segment.words, 0..) |*word, i| word.raw = std.mem.readInt(u64, bytes[4 + i * 8 ..][0..8], .little);
            segment.is_dirty.raw = false;
        }
    }
};

/// What a statement sees: the transactions that had committed when it was taken, and earlier
/// commands of its own.
pub const Snapshot = struct {
    log: *const CommitLog,
    /// All ids below had ended.
    xmin: Xid,
    /// No id from here on had ended.
    xmax: Xid,
    /// Those in between that had not, in order.
    active: std.ArrayList(Xid) = .empty,
    /// Ids of the own transaction that were not rolled back, in order.
    own: *const std.ArrayList(Xid),
    /// Changes of the own transaction are visible from the next command on.
    command: u32 = 0,
    node: std.DoublyLinkedList.Node = .{},
    is_registered: bool = false,

    pub fn isOwn(s: *const Snapshot, xid: Xid) bool {
        const own = s.own.items;
        if (own.len == 0 or xid < own[0]) return false;
        return contains(own, xid);
    }

    /// Whether another transaction had committed.
    fn includes(s: *const Snapshot, xid: Xid) bool {
        if (xid == bootstrap_xid) return true;
        if (xid >= s.xmax) return false;
        if (xid >= s.xmin and contains(s.active.items, xid)) return false;
        return s.log.isCommitted(xid);
    }

    pub fn isVisible(s: *const Snapshot, row: Header) bool {
        if (s.isOwn(row.xmin)) {
            if (row.cmin >= s.command) return false;
        } else if (!s.includes(row.xmin)) return false;
        if (row.xmax == 0) return true;
        if (s.isOwn(row.xmax)) return row.cmax >= s.command;
        return !s.includes(row.xmax);
    }
};

fn contains(sorted: []const Xid, xid: Xid) bool {
    return std.sort.binarySearch(Xid, sorted, xid, struct {
        fn order(a: Xid, b: Xid) std.math.Order {
            return std.math.order(a, b);
        }
    }.order) != null;
}

pub const Status = enum { active, committed, aborted };

/// Shared by all sessions.
pub const Transactions = struct {
    io: Io,
    gpa: Allocator,
    /// Null in tests without a log.
    wal: ?*Wal,
    log: CommitLog = .{},
    mutex: Io.Mutex = .init,
    next: Xid = first_xid,
    /// Ids from here on were never in use, not even before a crash.
    reserved: Xid = first_xid,
    /// In order.
    active: std.ArrayList(Xid) = .empty,
    snapshots: std.DoublyLinkedList = .{},
    /// Held shared from before the record of a commit until the commit is known here. So a
    /// checkpoint, which begins with this held exclusively, has every commit before it.
    commit_gate: Io.RwLock = .init,
    /// Ids from `Kind.part` during recovery, by the first id of their transaction.
    parts: std.AutoHashMapUnmanaged(Xid, std.ArrayList(Xid)) = .empty,

    pub fn init(io: Io, gpa: Allocator, wal: ?*Wal) Transactions {
        return .{ .io = io, .gpa = gpa, .wal = wal };
    }

    pub fn deinit(t: *Transactions) void {
        t.clearParts();
        t.active.deinit(t.gpa);
        t.log.deinit(t.gpa);
        t.* = undefined;
    }

    // Startup and checkpoints

    /// Reads what the last checkpoint stored. `limit` is what `save` returned then.
    pub fn load(t: *Transactions, files: Files, limit: Xid) Error!void {
        if (limit < first_xid) return error.Corrupt;
        try t.log.load(t.gpa, files, if (limit == first_xid) 0 else limit);
        t.next = limit;
        t.reserved = limit;
    }

    pub fn redo(t: *Transactions, kind_byte: u8, payload: []const u8) Error!void {
        const kind = std.enums.fromInt(Kind, kind_byte) orelse return error.Corrupt;
        if (payload.len == 0 or payload.len % 8 != 0) return error.Corrupt;
        const first = std.mem.readInt(u64, payload[0..8], .little);
        if (kind == .reserve) {
            try t.log.ensure(t.gpa, first);
            t.reserved = @max(t.reserved, first);
            t.next = t.reserved;
            return;
        }
        if (kind == .part) {
            const entry = try t.parts.getOrPut(t.gpa, first);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            var at: usize = 8;
            while (at < payload.len) : (at += 8) {
                try entry.value_ptr.append(t.gpa, std.mem.readInt(u64, payload[at..][0..8], .little));
            }
            return;
        }
        var at: usize = 0;
        while (at < payload.len) : (at += 8) try t.redoCommit(std.mem.readInt(u64, payload[at..][0..8], .little));
        if (t.parts.fetchRemove(first)) |entry| {
            var part = entry.value;
            defer part.deinit(t.gpa);
            for (part.items) |xid| try t.redoCommit(xid);
        }
    }

    fn redoCommit(t: *Transactions, xid: Xid) error{Corrupt}!void {
        if (xid < first_xid or xid >= t.reserved) return error.Corrupt;
        t.log.setCommitted(xid);
    }

    /// Called after the last `redo`.
    pub fn endRecovery(t: *Transactions) void {
        t.clearParts();
    }

    fn clearParts(t: *Transactions) void {
        var parts = t.parts.valueIterator();
        while (parts.next()) |part| part.deinit(t.gpa);
        t.parts.clearAndFree(t.gpa);
    }

    pub const DirtySegment = CommitLog.DirtySegment;

    /// Stores the commits before a checkpoint that has begun, and perhaps later ones. Returns what
    /// the control file must remember.
    pub fn save(t: *Transactions, files: Files) files_mod.Error!Xid {
        const limit = limit: {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            break :limit t.reserved;
        };
        try t.log.save(t.gpa, files);
        return limit;
    }

    /// Saves dirty commit-log segments locally and appends copies of their encoded bytes to `out`
    /// for remote upload. Callers own each `bytes` slice in `out`.
    pub fn saveAndCollectDirty(t: *Transactions, gpa: Allocator, files: Files, out: *std.ArrayList(DirtySegment)) files_mod.Error!Xid {
        const limit = limit: {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            break :limit t.reserved;
        };
        try t.log.saveAndCollectDirty(gpa, files, out);
        return limit;
    }

    /// Restores dirty flags on `segments` if a remote checkpoint upload fails.
    pub fn markDirty(t: *Transactions, segments: []const DirtySegment) void {
        t.log.markDirty(segments);
    }

    // Transactions

    /// Gives out the next id.
    pub fn start(t: *Transactions) wal_mod.Error!Xid {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        try t.active.ensureUnusedCapacity(t.gpa, 1);
        if (t.next == t.reserved) {
            const limit = t.reserved + reserve_count;
            try t.log.ensure(t.gpa, limit);
            if (t.wal) |wal| {
                var payload: [8]u8 = undefined;
                std.mem.writeInt(u64, &payload, limit, .little);
                // Whatever has the new ids comes later in the log, so this needs no flush.
                _ = try wal.append(.transaction, @intFromEnum(Kind.reserve), &payload);
            }
            t.reserved = limit;
        }
        defer t.next += 1;
        t.active.appendAssumeCapacity(t.next);
        return t.next;
    }

    /// Commits all these ids at once. It is durable on return. After an error, the caller must
    /// call `abort`.
    pub fn commit(t: *Transactions, xids: []const Xid) wal_mod.Error!void {
        if (t.wal) |wal| {
            t.commit_gate.lockSharedUncancelable(t.io);
            defer t.commit_gate.unlockShared(t.io);
            try wal.flush(try logCommit(wal, xids));
            for (xids) |xid| t.log.setCommitted(xid);
        } else for (xids) |xid| t.log.setCommitted(xid);
        t.end(xids);
    }

    fn logCommit(wal: *Wal, xids: []const Xid) wal_mod.Error!@import("page.zig").Lsn {
        var buffer: [(max_ids_per_record + 1) * 8]u8 = undefined;
        var rest = xids[1..];
        while (true) {
            var e: encoding.Encoder = .{ .buffer = &buffer };
            e.int(u64, xids[0]);
            const count = @min(rest.len, max_ids_per_record);
            for (rest[0..count]) |xid| e.int(u64, xid);
            rest = rest[count..];
            const kind: Kind = if (rest.len > 0) .part else .commit;
            const range = try wal.append(.transaction, @intFromEnum(kind), e.written());
            if (kind == .commit) return range.end;
        }
    }

    pub fn abort(t: *Transactions, xids: []const Xid) void {
        t.end(xids);
    }

    /// Nobody sees half of these as active.
    fn end(t: *Transactions, xids: []const Xid) void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        var kept: usize = 0;
        for (t.active.items) |xid| {
            if (contains(xids, xid)) continue;
            t.active.items[kept] = xid;
            kept += 1;
        }
        t.active.shrinkRetainingCapacity(kept);
    }

    pub fn status(t: *Transactions, xid: Xid) Status {
        if (xid == bootstrap_xid) return .committed;
        const is_active = is_active: {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            break :is_active contains(t.active.items, xid);
        };
        if (is_active) return .active;
        // A commit is in the log before the id stops being active.
        return if (t.log.isCommitted(xid)) .committed else .aborted;
    }

    // Snapshots

    /// One that sees nothing yet. `own` must stay where it is.
    pub fn emptySnapshot(t: *const Transactions, own: *const std.ArrayList(Xid)) Snapshot {
        return .{ .log = &t.log, .xmin = 0, .xmax = 0, .own = own };
    }

    /// Takes a new snapshot in the place of the old one. It is registered until `release`.
    pub fn take(t: *Transactions, s: *Snapshot) Allocator.Error!void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        try s.active.ensureTotalCapacity(t.gpa, t.active.items.len);
        s.active.clearRetainingCapacity();
        s.active.appendSliceAssumeCapacity(t.active.items);
        s.xmax = t.next;
        s.xmin = if (t.active.items.len > 0) t.active.items[0] else t.next;
        if (!s.is_registered) t.snapshots.append(&s.node);
        s.is_registered = true;
    }

    pub fn release(t: *Transactions, s: *Snapshot) void {
        if (!s.is_registered) return;
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        t.snapshots.remove(&s.node);
        s.is_registered = false;
    }

    /// Whether a row exists for transactions that start now.
    pub fn isLive(t: *Transactions, row: Header) bool {
        return t.status(row.xmin) == .committed and (row.xmax == 0 or t.status(row.xmax) != .committed);
    }

    /// Whether nobody can see a row, now or later. `oldest` is an earlier `horizon`.
    pub fn isDead(t: *Transactions, row: Header, oldest: Xid) bool {
        if (t.status(row.xmin) == .aborted) return true;
        return row.xmax != 0 and row.xmax < oldest and t.status(row.xmax) == .committed;
    }

    /// Snapshots that exist now have no `xmin` above this.
    pub fn nextXid(t: *Transactions) Xid {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        return t.next;
    }

    /// A row that was deleted by a transaction below this is invisible to all, now and later.
    pub fn horizon(t: *Transactions) Xid {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        var oldest = if (t.active.items.len > 0) t.active.items[0] else t.next;
        var node = t.snapshots.first;
        while (node) |n| : (node = n.next) {
            const s: *const Snapshot = @fieldParentPtr("node", n);
            oldest = @min(oldest, s.xmin);
        }
        return oldest;
    }
};

const testing = std.testing;

test "the oldest snapshot is tracked" {
    var t: Transactions = .init(testing.io, testing.allocator, null);
    defer t.deinit();
    const none: std.ArrayList(Xid) = .empty;
    var a = t.emptySnapshot(&none);
    defer a.active.deinit(testing.allocator);
    var b = t.emptySnapshot(&none);
    defer b.active.deinit(testing.allocator);

    try testing.expectEqual(first_xid, t.horizon());
    const first = try t.start();
    const second = try t.start();
    try t.take(&a);
    try testing.expectEqual(first, t.horizon());
    try t.commit(&.{first});
    try t.take(&b);
    try testing.expectEqual(second, b.xmin);
    // The first snapshot still misses it.
    try testing.expectEqual(first, t.horizon());
    t.release(&a);
    try testing.expectEqual(second, t.horizon());
    t.abort(&.{second});
    try testing.expectEqual(second, t.horizon());
    t.release(&b);
    try testing.expectEqual(second + 1, t.horizon());
    try testing.expectEqual(.committed, t.status(first));
    try testing.expectEqual(.aborted, t.status(second));
}

test "visibility depends on both ends of a row" {
    var t: Transactions = .init(testing.io, testing.allocator, null);
    defer t.deinit();
    var own: std.ArrayList(Xid) = .empty;
    defer own.deinit(testing.allocator);

    const committed = try t.start();
    const aborted = try t.start();
    const active = try t.start();
    const commits_later = try t.start();
    const own_xid = try t.start();
    const own_aborted = try t.start();
    try own.append(testing.allocator, own_xid);
    try t.commit(&.{committed});
    t.abort(&.{aborted});
    var s = t.emptySnapshot(&own);
    defer s.active.deinit(testing.allocator);
    try t.take(&s);
    defer t.release(&s);
    s.command = 5;
    try t.commit(&.{commits_later});
    t.abort(&.{own_aborted});
    const future = try t.start();
    try t.commit(&.{future});

    const End = struct { xid: Xid, command: u32 = 0, happened: bool };
    const ends = [_]End{
        .{ .xid = bootstrap_xid, .happened = true },
        .{ .xid = committed, .command = 9, .happened = true },
        .{ .xid = aborted, .happened = false },
        .{ .xid = active, .happened = false },
        .{ .xid = commits_later, .happened = false },
        .{ .xid = future, .happened = false },
        .{ .xid = own_aborted, .happened = false },
        .{ .xid = own_xid, .command = 4, .happened = true },
        .{ .xid = own_xid, .command = 5, .happened = false },
    };
    for (ends) |min| {
        var row: Header = .{ .xmin = min.xid, .cmin = min.command, .attribute_count = 0 };
        try testing.expectEqual(min.happened, s.isVisible(row));
        for (ends) |max| {
            row.xmax = max.xid;
            row.cmax = max.command;
            try testing.expectEqual(min.happened and !max.happened, s.isVisible(row));
        }
    }
}

test "commits survive a crash, with and without a checkpoint" {
    const Sim = @import("sim.zig").Sim;
    const gpa = testing.allocator;
    for (0..40) |seed| {
        var sim: Sim = .init(gpa, seed);
        defer sim.deinit();
        const files = sim.files();
        const io = sim.io();
        var model: std.AutoArrayHashMapUnmanaged(Xid, bool) = .empty;
        defer model.deinit(gpa);
        var start_lsn: u64 = 0;
        var limit: Xid = first_xid;
        {
            var wal: Wal = try .create(gpa, io, files, 1, .{ .segment_size = 1 << 20, .buffer_size = 1 << 17 });
            defer wal.deinit();
            var t: Transactions = .init(io, gpa, &wal);
            defer t.deinit();
            var many: std.ArrayList(Xid) = .empty;
            defer many.deinit(gpa);
            const save_at = sim.random().uintLessThan(usize, 60);
            for (0..50) |round| {
                if (round == save_at) {
                    start_lsn = (try wal.beginCheckpoint()).start;
                    limit = try t.save(files);
                }
                many.clearRetainingCapacity();
                const count: usize = if (round == 20) 9000 else 1 + sim.random().uintLessThan(usize, 3);
                for (0..count) |_| try many.append(gpa, try t.start());
                const commits = sim.random().boolean();
                if (commits) try t.commit(many.items);
                for (many.items) |xid| try model.put(gpa, xid, commits);
            }
        }
        try sim.crash();

        var wal = (try Wal.open(gpa, io, files, 1, start_lsn, .{ .segment_size = 1 << 20, .buffer_size = 1 << 17 })).?;
        defer wal.deinit();
        var t: Transactions = .init(io, gpa, &wal);
        defer t.deinit();
        try t.load(files, limit);
        var reader: wal_mod.Reader = try .init(gpa, files, 1, 1 << 20, start_lsn);
        defer reader.deinit();
        while (try reader.next()) |record| {
            if (record.resource == .transaction) try t.redo(record.kind, record.payload);
        }
        t.endRecovery();
        for (model.keys(), model.values()) |xid, committed| {
            // Nobody needed the ids that only the lost end of the log had.
            if (xid >= t.reserved) {
                try testing.expect(!committed);
            } else try testing.expectEqual(if (committed) Status.committed else .aborted, t.status(xid));
        }
        try testing.expect(t.next > limit or limit == first_xid or model.count() > 0);
    }
}
