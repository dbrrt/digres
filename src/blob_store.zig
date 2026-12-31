//! Whole objects under string keys, as in S3. Conditional writes are what makes it safe to have
//! more than one process look at the same bucket.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const files_mod = @import("files.zig");
const Files = files_mod.Files;

pub const Error = error{
    NotFound,
    /// The condition of a write was not met. Nothing was written.
    PreconditionFailed,
    /// The store did not answer. A write may or may not have happened.
    Unavailable,
    AccessDenied,
    InvalidKey,
    OutOfMemory,
};

/// Identifies the content of an object at one moment.
pub const Etag = struct {
    buffer: [max_len]u8 = undefined,
    len: u8 = 0,

    pub const max_len = 72;

    pub fn init(text: []const u8) error{InvalidEtag}!Etag {
        if (text.len == 0 or text.len > max_len) return error.InvalidEtag;
        var etag: Etag = .{ .len = @intCast(text.len) };
        @memcpy(etag.buffer[0..text.len], text);
        return etag;
    }

    pub fn slice(etag: *const Etag) []const u8 {
        return etag.buffer[0..etag.len];
    }

    pub fn eql(a: Etag, b: Etag) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }

    fn ofContent(bytes: []const u8) Etag {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return init(&std.fmt.bytesToHex(digest, .lower)) catch unreachable;
    }
};

pub const Condition = union(enum) {
    none,
    /// No object may exist under the key.
    absent,
    /// The object must still have this content.
    matches: Etag,
};

pub const Info = struct { size: u64, etag: Etag };

pub const Listed = struct { key: []const u8, size: u64 };

pub const max_key_len = 1024;

pub const BlobStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        head: *const fn (*anyopaque, key: []const u8) Error!Info,
        /// Returns the number of bytes read, less than asked only at the end of the object.
        read: *const fn (*anyopaque, key: []const u8, offset: u64, buffer: []u8) Error!usize,
        get: *const fn (*anyopaque, gpa: Allocator, key: []const u8) Error!Object,
        put: *const fn (*anyopaque, key: []const u8, bytes: []const u8, Condition) Error!Etag,
        delete: *const fn (*anyopaque, key: []const u8) Error!void,
        list: *const fn (*anyopaque, gpa: Allocator, prefix: []const u8) Error![]Listed,
    };

    pub const Object = struct { bytes: []u8, etag: Etag };

    pub fn head(store: BlobStore, key: []const u8) Error!Info {
        try checkKey(key);
        return store.vtable.head(store.ptr, key);
    }

    pub fn read(store: BlobStore, key: []const u8, offset: u64, buffer: []u8) Error!usize {
        try checkKey(key);
        return store.vtable.read(store.ptr, key, offset, buffer);
    }

    /// The caller frees the bytes.
    pub fn get(store: BlobStore, gpa: Allocator, key: []const u8) Error!Object {
        try checkKey(key);
        return store.vtable.get(store.ptr, gpa, key);
    }

    /// Writes a whole object. When it returns, the object is durable.
    pub fn put(store: BlobStore, key: []const u8, bytes: []const u8, condition: Condition) Error!Etag {
        try checkKey(key);
        return store.vtable.put(store.ptr, key, bytes, condition);
    }

    /// Succeeds even if there is no such object.
    pub fn delete(store: BlobStore, key: []const u8) Error!void {
        try checkKey(key);
        return store.vtable.delete(store.ptr, key);
    }

    /// All objects whose key starts with `prefix`, sorted by key. Free with `freeList`.
    pub fn list(store: BlobStore, gpa: Allocator, prefix: []const u8) Error![]Listed {
        const objects = try store.vtable.list(store.ptr, gpa, prefix);
        std.mem.sort(Listed, objects, {}, lessThan);
        return objects;
    }

    pub fn freeList(gpa: Allocator, objects: []Listed) void {
        for (objects) |object| gpa.free(object.key);
        gpa.free(objects);
    }

    fn lessThan(_: void, a: Listed, b: Listed) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};

/// Keys are limited to what every backend can store: path-like, with no special characters.
fn checkKey(key: []const u8) Error!void {
    if (key.len == 0 or key.len > max_key_len) return error.InvalidKey;
    var parts = std.mem.splitScalar(u8, key, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidKey;
        for (part) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidKey;
        }
    }
}

fn freePartialList(gpa: Allocator, objects: *std.ArrayList(Listed)) void {
    for (objects.items) |object| gpa.free(object.key);
    objects.deinit(gpa);
}

/// Objects in memory.
pub const MemoryBlobStore = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    objects: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(gpa: Allocator, io: Io) MemoryBlobStore {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(m: *MemoryBlobStore) void {
        var objects = m.objects.iterator();
        while (objects.next()) |entry| {
            m.gpa.free(entry.key_ptr.*);
            m.gpa.free(entry.value_ptr.*);
        }
        m.objects.deinit(m.gpa);
        m.* = undefined;
    }

    pub fn store(m: *MemoryBlobStore) BlobStore {
        return .{ .ptr = m, .vtable = &.{
            .head = head,
            .read = read,
            .get = get,
            .put = put,
            .delete = delete,
            .list = list,
        } };
    }

    fn lock(ctx: *anyopaque) *MemoryBlobStore {
        const m: *MemoryBlobStore = @ptrCast(@alignCast(ctx));
        m.mutex.lockUncancelable(m.io);
        return m;
    }

    fn head(ctx: *anyopaque, key: []const u8) Error!Info {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const bytes = m.objects.get(key) orelse return error.NotFound;
        return .{ .size = bytes.len, .etag = .ofContent(bytes) };
    }

    fn read(ctx: *anyopaque, key: []const u8, offset: u64, buffer: []u8) Error!usize {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const bytes = m.objects.get(key) orelse return error.NotFound;
        if (offset >= bytes.len) return 0;
        const rest = bytes[@intCast(offset)..];
        const len = @min(rest.len, buffer.len);
        @memcpy(buffer[0..len], rest[0..len]);
        return len;
    }

    fn get(ctx: *anyopaque, gpa: Allocator, key: []const u8) Error!BlobStore.Object {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const bytes = m.objects.get(key) orelse return error.NotFound;
        return .{ .bytes = try gpa.dupe(u8, bytes), .etag = .ofContent(bytes) };
    }

    fn put(ctx: *anyopaque, key: []const u8, bytes: []const u8, condition: Condition) Error!Etag {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const current = m.objects.getPtr(key);
        switch (condition) {
            .none => {},
            .absent => if (current != null) return error.PreconditionFailed,
            .matches => |etag| {
                const content = current orelse return error.PreconditionFailed;
                if (!etag.eql(.ofContent(content.*))) return error.PreconditionFailed;
            },
        }
        const copy = try m.gpa.dupe(u8, bytes);
        errdefer m.gpa.free(copy);
        if (current) |content| {
            m.gpa.free(content.*);
            content.* = copy;
        } else {
            const key_copy = try m.gpa.dupe(u8, key);
            errdefer m.gpa.free(key_copy);
            try m.objects.put(m.gpa, key_copy, copy);
        }
        return .ofContent(bytes);
    }

    fn delete(ctx: *anyopaque, key: []const u8) Error!void {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        const removed = m.objects.fetchRemove(key) orelse return;
        m.gpa.free(removed.key);
        m.gpa.free(removed.value);
    }

    fn list(ctx: *anyopaque, gpa: Allocator, prefix: []const u8) Error![]Listed {
        const m = lock(ctx);
        defer m.mutex.unlock(m.io);
        var result: std.ArrayList(Listed) = .empty;
        errdefer freePartialList(gpa, &result);
        var objects = m.objects.iterator();
        while (objects.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key_ptr.*, prefix)) continue;
            try result.ensureUnusedCapacity(gpa, 1);
            result.appendAssumeCapacity(.{
                .key = try gpa.dupe(u8, entry.key_ptr.*),
                .size = entry.value_ptr.len,
            });
        }
        return result.toOwnedSlice(gpa);
    }
};

/// Objects as files in one directory, for tests and single-machine use. Conditions hold between
/// users of the same `DirectoryBlobStore`, not between processes.
pub const DirectoryBlobStore = struct {
    gpa: Allocator,
    io: Io,
    files: Files,
    mutex: Io.Mutex = .init,

    const directory = "objects";

    pub fn init(gpa: Allocator, io: Io, files: Files) Error!DirectoryBlobStore {
        files.makePath(directory) catch |err| return mapError(err);
        return .{ .gpa = gpa, .io = io, .files = files };
    }

    pub fn store(d: *DirectoryBlobStore) BlobStore {
        return .{ .ptr = d, .vtable = &.{
            .head = head,
            .read = read,
            .get = get,
            .put = put,
            .delete = delete,
            .list = list,
        } };
    }

    fn mapError(err: files_mod.Error) Error {
        return switch (err) {
            error.FileNotFound => error.NotFound,
            error.OutOfMemory => error.OutOfMemory,
            error.AccessDenied => error.AccessDenied,
            else => error.Unavailable,
        };
    }

    fn lock(ctx: *anyopaque) *DirectoryBlobStore {
        const d: *DirectoryBlobStore = @ptrCast(@alignCast(ctx));
        d.mutex.lockUncancelable(d.io);
        return d;
    }

    /// Keys become flat file names: `/` turns into `=`, which keys cannot contain.
    const PathBuffer = [directory.len + 1 + max_key_len]u8;

    fn pathOf(buffer: *PathBuffer, key: []const u8) Error![]const u8 {
        // Leave room for the suffix of a temporary file.
        if (key.len > 200) return error.InvalidKey;
        const path = std.fmt.bufPrint(buffer, directory ++ "/{s}", .{key}) catch unreachable;
        std.mem.replaceScalar(u8, path[directory.len + 1 ..], '/', '=');
        return path;
    }

    fn load(d: *DirectoryBlobStore, gpa: Allocator, key: []const u8) Error![]u8 {
        var buffer: PathBuffer = undefined;
        return d.files.readAlloc(gpa, try pathOf(&buffer, key)) catch |err| mapError(err);
    }

    fn head(ctx: *anyopaque, key: []const u8) Error!Info {
        const d = lock(ctx);
        defer d.mutex.unlock(d.io);
        const bytes = try d.load(d.gpa, key);
        defer d.gpa.free(bytes);
        return .{ .size = bytes.len, .etag = .ofContent(bytes) };
    }

    fn read(ctx: *anyopaque, key: []const u8, offset: u64, buffer: []u8) Error!usize {
        const d = lock(ctx);
        defer d.mutex.unlock(d.io);
        var path_buffer: PathBuffer = undefined;
        const file = d.files.open(try pathOf(&path_buffer, key), .never) catch |err| return mapError(err);
        defer file.close();
        return file.read(buffer, offset) catch |err| mapError(err);
    }

    fn get(ctx: *anyopaque, gpa: Allocator, key: []const u8) Error!BlobStore.Object {
        const d = lock(ctx);
        defer d.mutex.unlock(d.io);
        const bytes = try d.load(gpa, key);
        return .{ .bytes = bytes, .etag = .ofContent(bytes) };
    }

    fn put(ctx: *anyopaque, key: []const u8, bytes: []const u8, condition: Condition) Error!Etag {
        const d = lock(ctx);
        defer d.mutex.unlock(d.io);
        if (condition != .none) {
            const current: ?[]u8 = d.load(d.gpa, key) catch |err| switch (err) {
                error.NotFound => null,
                else => return err,
            };
            defer if (current) |content| d.gpa.free(content);
            const met = switch (condition) {
                .none => unreachable,
                .absent => current == null,
                .matches => |etag| if (current) |content| etag.eql(.ofContent(content)) else false,
            };
            if (!met) return error.PreconditionFailed;
        }
        var buffer: PathBuffer = undefined;
        d.files.replace(try pathOf(&buffer, key), bytes) catch |err| return mapError(err);
        return .ofContent(bytes);
    }

    fn delete(ctx: *anyopaque, key: []const u8) Error!void {
        const d = lock(ctx);
        defer d.mutex.unlock(d.io);
        var buffer: PathBuffer = undefined;
        d.files.delete(try pathOf(&buffer, key)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return mapError(err),
        };
        d.files.syncDir(directory) catch |err| return mapError(err);
    }

    fn list(ctx: *anyopaque, gpa: Allocator, prefix: []const u8) Error![]Listed {
        const d = lock(ctx);
        defer d.mutex.unlock(d.io);
        const names = d.files.list(gpa, directory) catch |err| return mapError(err);
        defer Files.freeList(gpa, names);

        var result: std.ArrayList(Listed) = .empty;
        errdefer freePartialList(gpa, &result);
        for (names) |name| {
            // Left behind by a crash during a write.
            if (std.mem.endsWith(u8, name, ".tmp")) continue;
            const key = try gpa.dupe(u8, name);
            std.mem.replaceScalar(u8, key, '=', '/');
            if (!std.mem.startsWith(u8, key, prefix)) {
                gpa.free(key);
                continue;
            }
            errdefer gpa.free(key);
            var buffer: PathBuffer = undefined;
            const file = d.files.open(try pathOf(&buffer, key), .never) catch |err| return mapError(err);
            defer file.close();
            const size = file.length() catch |err| return mapError(err);
            try result.append(gpa, .{ .key = key, .size = size });
        }
        return result.toOwnedSlice(gpa);
    }
};

const testing = std.testing;

/// Checks that every version of `BlobStore` must pass. The store must be empty.
pub fn testConformance(store: BlobStore) !void {
    const gpa = testing.allocator;
    var buffer: [8]u8 = undefined;

    try testing.expectError(error.NotFound, store.head("a/1"));
    try testing.expectError(error.NotFound, store.get(gpa, "a/1"));
    try testing.expectError(error.NotFound, store.read("a/1", 0, &buffer));
    try store.delete("a/1");
    for ([_][]const u8{ "", "/a", "a/", "a//b", "../a", "a b", "a=b" }) |key| {
        try testing.expectError(error.InvalidKey, store.put(key, "x", .none));
    }

    const first = try store.put("a/1", "0123456789", .absent);
    try testing.expectError(error.PreconditionFailed, store.put("a/1", "x", .absent));
    const info = try store.head("a/1");
    try testing.expectEqual(10, info.size);
    try testing.expect(info.etag.eql(first));

    try testing.expectEqual(8, try store.read("a/1", 0, &buffer));
    try testing.expectEqualStrings("01234567", &buffer);
    try testing.expectEqual(3, try store.read("a/1", 7, &buffer));
    try testing.expectEqualStrings("789", buffer[0..3]);
    try testing.expectEqual(0, try store.read("a/1", 10, &buffer));

    // Of two writers with the same view, one wins.
    const second = try store.put("a/1", "new", .{ .matches = first });
    try testing.expect(!second.eql(first));
    try testing.expectError(error.PreconditionFailed, store.put("a/1", "late", .{ .matches = first }));
    try testing.expectError(error.PreconditionFailed, store.put("none", "x", .{ .matches = first }));
    const object = try store.get(gpa, "a/1");
    defer gpa.free(object.bytes);
    try testing.expectEqualStrings("new", object.bytes);
    try testing.expect(object.etag.eql(second));

    _ = try store.put("a/2", "", .none);
    _ = try store.put("a/2", "ab", .none);
    _ = try store.put("b/1", "x", .none);
    const listed = try store.list(gpa, "a/");
    defer BlobStore.freeList(gpa, listed);
    try testing.expectEqual(2, listed.len);
    try testing.expectEqualStrings("a/1", listed[0].key);
    try testing.expectEqualStrings("a/2", listed[1].key);
    try testing.expectEqual(2, listed[1].size);

    try store.delete("a/1");
    try testing.expectError(error.NotFound, store.head("a/1"));
    const all = try store.list(gpa, "");
    defer BlobStore.freeList(gpa, all);
    try testing.expectEqual(2, all.len);
}

test "memory store" {
    var memory: MemoryBlobStore = .init(testing.allocator, testing.io);
    defer memory.deinit();
    try testConformance(memory.store());
}

test "directory store" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_files: files_mod.DirFiles = .{ .io = testing.io, .dir = tmp.dir };
    var directory: DirectoryBlobStore = try .init(testing.allocator, testing.io, dir_files.files());
    try testConformance(directory.store());

    var sim: @import("sim.zig").Sim = .init(testing.allocator, 5);
    defer sim.deinit();
    var simulated: DirectoryBlobStore = try .init(testing.allocator, sim.io(), sim.files());
    try testConformance(simulated.store());
}
