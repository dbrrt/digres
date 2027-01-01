//! Where pages live when they are not in memory. The rest of the server knows only `PageStore`.
//!
//! Stores may be used from several threads. Calls for the same page must not overlap; the buffer
//! pool makes sure of that.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const files_mod = @import("files.zig");
const Files = files_mod.Files;
const Page = @import("page.zig").Page;
const page_size = @import("page.zig").size;

pub const Error = error{
    /// The relation or the block does not exist.
    NotFound,
    AlreadyExists,
    Corrupt,
    NoSpaceLeft,
    InputOutput,
    OutOfMemory,
};

pub const Fork = enum(u8) {
    main = 0,
    free_space = 1,
    visibility = 2,
};

pub const Relation = struct {
    id: u32,
    fork: Fork = .main,
};

pub const PageId = struct {
    relation: Relation,
    block: u32,
};

pub const PageStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        create: *const fn (*anyopaque, Relation) Error!void,
        drop: *const fn (*anyopaque, Relation) Error!void,
        exists: *const fn (*anyopaque, Relation) Error!bool,
        blockCount: *const fn (*anyopaque, Relation) Error!u32,
        resize: *const fn (*anyopaque, Relation, blocks: u32) Error!void,
        read: *const fn (*anyopaque, PageId, *Page) Error!void,
        write: *const fn (*anyopaque, PageId, *const Page) Error!void,
        sync: *const fn (*anyopaque) Error!void,
    };

    pub fn create(store: PageStore, relation: Relation) Error!void {
        return store.vtable.create(store.ptr, relation);
    }

    pub fn drop(store: PageStore, relation: Relation) Error!void {
        return store.vtable.drop(store.ptr, relation);
    }

    pub fn exists(store: PageStore, relation: Relation) Error!bool {
        return store.vtable.exists(store.ptr, relation);
    }

    pub fn blockCount(store: PageStore, relation: Relation) Error!u32 {
        return store.vtable.blockCount(store.ptr, relation);
    }

    /// Adds zeroed blocks at the end, or removes blocks from it.
    pub fn resize(store: PageStore, relation: Relation, blocks: u32) Error!void {
        return store.vtable.resize(store.ptr, relation, blocks);
    }

    /// Reads and verifies a page.
    pub fn read(store: PageStore, id: PageId, page: *Page) Error!void {
        try store.vtable.read(store.ptr, id, page);
        try page.verify(id.block);
    }

    /// Writes a page that the caller has sealed. Durable after `sync`.
    pub fn write(store: PageStore, id: PageId, page: *const Page) Error!void {
        return store.vtable.write(store.ptr, id, page);
    }

    /// Makes all earlier changes durable.
    pub fn sync(store: PageStore) Error!void {
        return store.vtable.sync(store.ptr);
    }
};

/// Pages in memory, for tests and temporary data.
pub const MemoryPageStore = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    relations: std.AutoHashMapUnmanaged(Relation, std.ArrayList(*Page)) = .empty,

    pub fn init(gpa: Allocator, io: Io) MemoryPageStore {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(m: *MemoryPageStore) void {
        var relations = m.relations.valueIterator();
        while (relations.next()) |pages| m.freePages(pages);
        m.relations.deinit(m.gpa);
        m.* = undefined;
    }

    pub fn store(m: *MemoryPageStore) PageStore {
        return .{ .ptr = m, .vtable = &.{
            .create = create,
            .drop = drop,
            .exists = exists,
            .blockCount = blockCount,
            .resize = resize,
            .read = read,
            .write = write,
            .sync = sync,
        } };
    }

    fn freePages(m: *MemoryPageStore, pages: *std.ArrayList(*Page)) void {
        for (pages.items) |page| m.gpa.destroy(page);
        pages.deinit(m.gpa);
    }

    fn lock(ctx: *anyopaque) *MemoryPageStore {
        const m: *MemoryPageStore = @ptrCast(@alignCast(ctx));
        m.mutex.lockUncancelable(m.io);
        return m;
    }

    fn create(ctx: *anyopaque, relation: Relation) Error!void {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const entry = try m.relations.getOrPut(m.gpa, relation);
        if (entry.found_existing) return error.AlreadyExists;
        entry.value_ptr.* = .empty;
    }

    fn drop(ctx: *anyopaque, relation: Relation) Error!void {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        var removed = m.relations.fetchRemove(relation) orelse return error.NotFound;
        m.freePages(&removed.value);
    }

    fn exists(ctx: *anyopaque, relation: Relation) Error!bool {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        return m.relations.contains(relation);
    }

    fn blockCount(ctx: *anyopaque, relation: Relation) Error!u32 {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        return @intCast((m.relations.get(relation) orelse return error.NotFound).items.len);
    }

    fn resize(ctx: *anyopaque, relation: Relation, blocks: u32) Error!void {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const pages = m.relations.getPtr(relation) orelse return error.NotFound;
        while (pages.items.len > blocks) m.gpa.destroy(pages.pop().?);
        try pages.ensureTotalCapacity(m.gpa, blocks);
        while (pages.items.len < blocks) {
            const page = try m.gpa.create(Page);
            @memset(&page.bytes, 0);
            pages.appendAssumeCapacity(page);
        }
    }

    fn find(m: *MemoryPageStore, id: PageId) Error!*Page {
        const pages = m.relations.get(id.relation) orelse return error.NotFound;
        return if (id.block < pages.items.len) pages.items[id.block] else error.NotFound;
    }

    fn read(ctx: *anyopaque, id: PageId, page: *Page) Error!void {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        page.* = (try m.find(id)).*;
    }

    fn write(ctx: *anyopaque, id: PageId, page: *const Page) Error!void {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        (try m.find(id)).* = page.*;
    }

    fn sync(_: *anyopaque) Error!void {}
};

/// Pages in files, split into segments: `base/<relation>[_<fork>][.<segment>]`.
pub const LocalPageStore = struct {
    gpa: Allocator,
    io: Io,
    files: Files,
    segment_blocks: u32,
    /// Keeps files open while they are synced. Taken before `mutex`.
    sync_mutex: Io.Mutex = .init,
    /// Guards the maps. Not held during page I/O and syncs.
    mutex: Io.Mutex = .init,
    segments: std.AutoHashMapUnmanaged(SegmentId, Segment) = .empty,
    /// At first, there may be names that an earlier process did not sync before it was killed.
    names_changed: bool = true,

    pub const default_segment_blocks = (1 << 30) / page_size;
    const directory = "base";

    const SegmentId = struct { relation: Relation, number: u32 };
    const Segment = struct {
        file: files_mod.File,
        dirty: bool = false,
        /// Only `setLength` changes it, so there is no need to ask the system each time.
        len: ?u64 = null,

        fn length(segment: *Segment) Error!u64 {
            if (segment.len == null) segment.len = segment.file.length() catch |err| return mapError(err);
            return segment.len.?;
        }

        fn setLength(segment: *Segment, len: u64) Error!void {
            segment.len = null;
            segment.dirty = true;
            segment.file.setLength(len) catch |err| return mapError(err);
            segment.len = len;
        }
    };

    pub fn init(gpa: Allocator, io: Io, files: Files) Error!LocalPageStore {
        return initWithSegments(gpa, io, files, default_segment_blocks);
    }

    pub fn initWithSegments(gpa: Allocator, io: Io, files: Files, segment_blocks: u32) Error!LocalPageStore {
        files.makePath(directory) catch |err| return mapError(err);
        return .{ .gpa = gpa, .io = io, .files = files, .segment_blocks = segment_blocks };
    }

    pub fn deinit(l: *LocalPageStore) void {
        var segments = l.segments.valueIterator();
        while (segments.next()) |segment| segment.file.close();
        l.segments.deinit(l.gpa);
        l.* = undefined;
    }

    pub fn store(l: *LocalPageStore) PageStore {
        return .{ .ptr = l, .vtable = &.{
            .create = create,
            .drop = drop,
            .exists = exists,
            .blockCount = blockCount,
            .resize = resize,
            .read = read,
            .write = write,
            .sync = sync,
        } };
    }

    fn mapError(err: files_mod.Error) Error {
        return switch (err) {
            error.FileNotFound => error.NotFound,
            error.PathAlreadyExists => error.AlreadyExists,
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.OutOfMemory => error.OutOfMemory,
            error.InputOutput, error.AccessDenied => error.InputOutput,
        };
    }

    fn lock(ctx: *anyopaque) *LocalPageStore {
        const l: *LocalPageStore = @ptrCast(@alignCast(ctx));
        l.mutex.lockUncancelable(l.io);
        return l;
    }

    const PathBuffer = [64]u8;

    fn pathOf(buffer: *PathBuffer, id: SegmentId) []const u8 {
        const fork = switch (id.relation.fork) {
            .main => "",
            .free_space => "_fsm",
            .visibility => "_vm",
        };
        const name = std.fmt.bufPrint(buffer, directory ++ "/{d}{s}", .{ id.relation.id, fork }) catch unreachable;
        if (id.number == 0) return name;
        const suffix = std.fmt.bufPrint(buffer[name.len..], ".{d}", .{id.number}) catch unreachable;
        return buffer[0 .. name.len + suffix.len];
    }

    fn openSegment(l: *LocalPageStore, id: SegmentId, create_mode: files_mod.Create) Error!*Segment {
        const entry = try l.segments.getOrPut(l.gpa, id);
        if (entry.found_existing) {
            if (create_mode == .exclusive) return error.AlreadyExists;
            return entry.value_ptr;
        }
        errdefer _ = l.segments.remove(id);
        var buffer: PathBuffer = undefined;
        const file = l.files.open(pathOf(&buffer, id), create_mode) catch |err| return mapError(err);
        entry.value_ptr.* = .{ .file = file };
        if (create_mode != .never) l.names_changed = true;
        return entry.value_ptr;
    }

    fn create(ctx: *anyopaque, relation: Relation) Error!void {
        const l = lock(ctx);
        defer l.mutex.unlock(l.io);
        _ = try l.openSegment(.{ .relation = relation, .number = 0 }, .exclusive);
    }

    fn deleteSegment(l: *LocalPageStore, id: SegmentId) Error!void {
        if (l.segments.fetchRemove(id)) |removed| removed.value.file.close();
        var buffer: PathBuffer = undefined;
        l.files.delete(pathOf(&buffer, id)) catch |err| return mapError(err);
        l.names_changed = true;
    }

    fn drop(ctx: *anyopaque, relation: Relation) Error!void {
        const self: *LocalPageStore = @ptrCast(@alignCast(ctx));
        self.sync_mutex.lockUncancelable(self.io);
        defer self.sync_mutex.unlock(self.io);
        const l = lock(ctx);
        defer l.mutex.unlock(l.io);
        // After a crash there may be gaps between the segments, so look for all of them.
        const names = l.files.list(l.gpa, directory) catch |err| return mapError(err);
        defer Files.freeList(l.gpa, names);
        var buffer: PathBuffer = undefined;
        const first = pathOf(&buffer, .{ .relation = relation, .number = 0 })[directory.len + 1 ..];
        var was_found = false;
        for (names) |name| {
            if (!std.mem.startsWith(u8, name, first)) continue;
            const rest = name[first.len..];
            const number = if (rest.len == 0) 0 else number: {
                if (rest[0] != '.') continue;
                break :number std.fmt.parseInt(u32, rest[1..], 10) catch continue;
            };
            try l.deleteSegment(.{ .relation = relation, .number = number });
            was_found = true;
        }
        if (!was_found) return error.NotFound;
    }

    fn exists(ctx: *anyopaque, relation: Relation) Error!bool {
        const l = lock(ctx);
        defer l.mutex.unlock(l.io);
        _ = l.openSegment(.{ .relation = relation, .number = 0 }, .never) catch |err| switch (err) {
            error.NotFound => return false,
            else => return err,
        };
        return true;
    }

    fn countBlocks(l: *LocalPageStore, relation: Relation) Error!u32 {
        var number: u32 = 0;
        while (true) : (number += 1) {
            const segment = l.openSegment(.{ .relation = relation, .number = number }, .never) catch |err| {
                if (err == error.NotFound and number > 0) return number * l.segment_blocks;
                return err;
            };
            const len = try segment.length();
            const blocks: u32 = @intCast(@min(len / page_size, l.segment_blocks));
            if (blocks < l.segment_blocks) return number * l.segment_blocks + blocks;
        }
    }

    fn blockCount(ctx: *anyopaque, relation: Relation) Error!u32 {
        const l = lock(ctx);
        defer l.mutex.unlock(l.io);
        return l.countBlocks(relation);
    }

    fn resize(ctx: *anyopaque, relation: Relation, blocks: u32) Error!void {
        const self: *LocalPageStore = @ptrCast(@alignCast(ctx));
        {
            const l = lock(ctx);
            defer l.mutex.unlock(l.io);
            const old = try l.countBlocks(relation);
            if (blocks >= old) return l.setBlocks(relation, old, blocks);
        }
        self.sync_mutex.lockUncancelable(self.io);
        defer self.sync_mutex.unlock(self.io);
        const l = lock(ctx);
        defer l.mutex.unlock(l.io);
        return l.setBlocks(relation, try l.countBlocks(relation), blocks);
    }

    fn setBlocks(l: *LocalPageStore, relation: Relation, old: u32, blocks: u32) Error!void {
        const last = blocks / l.segment_blocks;

        // Each step leaves full segments before a partial one, so the size is always readable.
        var number = old / l.segment_blocks;
        while (number > last) : (number -= 1) {
            l.deleteSegment(.{ .relation = relation, .number = number }) catch |err| {
                if (err != error.NotFound) return err;
            };
        }
        while (true) : (number += 1) {
            const segment = try l.openSegment(.{ .relation = relation, .number = number }, .if_missing);
            const segment_len = if (number == last) blocks - number * l.segment_blocks else l.segment_blocks;
            try segment.setLength(@as(u64, segment_len) * page_size);
            if (number == last) return;
        }
    }

    fn locate(l: *LocalPageStore, id: PageId, for_write: bool) Error!struct { files_mod.File, u64 } {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        const number = id.block / l.segment_blocks;
        const segment = try l.openSegment(.{ .relation = id.relation, .number = number }, .never);
        const offset = @as(u64, id.block % l.segment_blocks) * page_size;
        if (for_write) {
            if (offset + page_size > try segment.length()) return error.NotFound;
            segment.dirty = true;
        }
        return .{ segment.file, offset };
    }

    fn read(ctx: *anyopaque, id: PageId, page: *Page) Error!void {
        const l: *LocalPageStore = @ptrCast(@alignCast(ctx));
        const file, const offset = try l.locate(id, false);
        const len = file.read(&page.bytes, offset) catch |err| return mapError(err);
        if (len != page_size) return error.NotFound;
    }

    fn write(ctx: *anyopaque, id: PageId, page: *const Page) Error!void {
        const l: *LocalPageStore = @ptrCast(@alignCast(ctx));
        const file, const offset = try l.locate(id, true);
        file.write(&page.bytes, offset) catch |err| return mapError(err);
    }

    fn sync(ctx: *anyopaque) Error!void {
        const self: *LocalPageStore = @ptrCast(@alignCast(ctx));
        self.sync_mutex.lockUncancelable(self.io);
        defer self.sync_mutex.unlock(self.io);

        var dirty: std.ArrayList(SegmentId) = .empty;
        defer dirty.deinit(self.gpa);
        var names_changed = false;
        {
            const l = lock(ctx);
            defer l.mutex.unlock(l.io);
            var segments = l.segments.iterator();
            while (segments.next()) |entry| if (entry.value_ptr.dirty) try dirty.append(l.gpa, entry.key_ptr.*);
            names_changed = l.names_changed;
            l.names_changed = false;
        }
        errdefer if (names_changed) {
            const l = lock(ctx);
            defer l.mutex.unlock(l.io);
            l.names_changed = true;
        };
        for (dirty.items) |id| {
            const file = self.setDirty(id, false);
            file.sync() catch |err| {
                _ = self.setDirty(id, true);
                return mapError(err);
            };
        }
        if (names_changed) self.files.syncDir(directory) catch |err| return mapError(err);
    }

    /// The segment must be open.
    fn setDirty(l: *LocalPageStore, id: SegmentId, dirty: bool) files_mod.File {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        const segment = l.segments.getPtr(id).?;
        segment.dirty = dirty;
        return segment.file;
    }
};

const testing = std.testing;

fn testPage(block: u32, text: []const u8) Page {
    var page: Page = undefined;
    page.init(1);
    _ = page.insert(text);
    page.seal(block);
    return page;
}

/// Checks that every version of `PageStore` must pass.
pub fn testConformance(store: PageStore) !void {
    const a: Relation = .{ .id = 1 };
    const a_fsm: Relation = .{ .id = 1, .fork = .free_space };
    var page: Page = undefined;

    try testing.expect(!try store.exists(a));
    try testing.expectError(error.NotFound, store.blockCount(a));
    try testing.expectError(error.NotFound, store.drop(a));
    try store.create(a);
    try testing.expectError(error.AlreadyExists, store.create(a));
    try testing.expect(try store.exists(a));
    try testing.expect(!try store.exists(a_fsm));
    try store.create(a_fsm);
    try testing.expectEqual(0, try store.blockCount(a));

    try store.resize(a, 20);
    try testing.expectEqual(20, try store.blockCount(a));
    try testing.expectEqual(0, try store.blockCount(a_fsm));
    try store.read(.{ .relation = a, .block = 19 }, &page);
    try testing.expect(page.isNew());
    try testing.expectError(error.NotFound, store.read(.{ .relation = a, .block = 20 }, &page));
    const beyond = testPage(20, "x");
    try testing.expectError(error.NotFound, store.write(.{ .relation = a, .block = 20 }, &beyond));

    for (0..20) |i| {
        const block: u32 = @intCast(i);
        const written = testPage(block, &.{@intCast(i)});
        try store.write(.{ .relation = a, .block = block }, &written);
    }
    try store.sync();
    for (0..20) |i| {
        try store.read(.{ .relation = a, .block = @intCast(i) }, &page);
        try testing.expectEqualSlices(u8, &.{@intCast(i)}, page.item(0).?);
    }

    // Blocks that were cut off come back empty.
    try store.resize(a, 3);
    try testing.expectError(error.NotFound, store.read(.{ .relation = a, .block = 3 }, &page));
    try store.resize(a, 10);
    try store.read(.{ .relation = a, .block = 2 }, &page);
    try testing.expectEqualSlices(u8, &.{2}, page.item(0).?);
    for (3..10) |block| {
        try store.read(.{ .relation = a, .block = @intCast(block) }, &page);
        try testing.expect(page.isNew());
    }

    const misplaced = testPage(1, "x");
    try store.write(.{ .relation = a, .block = 0 }, &misplaced);
    try testing.expectError(error.Corrupt, store.read(.{ .relation = a, .block = 0 }, &page));

    try store.drop(a);
    try testing.expect(!try store.exists(a));
    try testing.expect(try store.exists(a_fsm));
    try store.create(a);
    try testing.expectEqual(0, try store.blockCount(a));
    try store.sync();
}

test "memory store" {
    var memory: MemoryPageStore = .init(testing.allocator, testing.io);
    defer memory.deinit();
    try testConformance(memory.store());
}

test "local store on real files, across segments" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_files: files_mod.DirFiles = .{ .io = testing.io, .dir = tmp.dir };
    for ([_]u32{ 4, 5, 1000 }, 0..) |segment_blocks, i| {
        if (i > 0) try tmp.dir.deleteTree(testing.io, "base");
        var local: LocalPageStore = try .initWithSegments(testing.allocator, testing.io, dir_files.files(), segment_blocks);
        defer local.deinit();
        try testConformance(local.store());
    }
}

test "synced pages survive reopening and a crash" {
    for (0..50) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var sim: @import("sim.zig").Sim = .init(testing.allocator, seed);
        defer sim.deinit();
        const relation: Relation = .{ .id = 7 };
        {
            var local: LocalPageStore = try .initWithSegments(testing.allocator, sim.io(), sim.files(), 4);
            defer local.deinit();
            const store = local.store();
            try store.create(relation);
            try store.resize(relation, 9);
            for (0..9) |block| {
                const page = testPage(@intCast(block), "kept");
                try store.write(.{ .relation = relation, .block = @intCast(block) }, &page);
            }
            try store.sync();
            try sim.crash();
        }
        var local: LocalPageStore = try .initWithSegments(testing.allocator, sim.io(), sim.files(), 4);
        defer local.deinit();
        try testing.expectEqual(9, try local.store().blockCount(relation));
        var page: Page = undefined;
        for (0..9) |block| {
            try local.store().read(.{ .relation = relation, .block = @intCast(block) }, &page);
            try testing.expectEqualStrings("kept", page.item(0).?);
        }
    }
}
