//! The file operations storage code may use, on a real directory or in a simulation.
//!
//! Paths are relative to the data directory and use `/`. A new, renamed, or deleted name is
//! durable only after `syncDir` on its directory.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = error{
    FileNotFound,
    PathAlreadyExists,
    NoSpaceLeft,
    InputOutput,
    AccessDenied,
    OutOfMemory,
};

pub const Create = enum {
    /// The file must exist.
    never,
    if_missing,
    /// The file must not exist.
    exclusive,
};

pub const Handle = i32;

pub const Files = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        open: *const fn (*anyopaque, path: []const u8, create: Create) Error!Handle,
        close: *const fn (*anyopaque, Handle) void,
        read: *const fn (*anyopaque, Handle, buffer: []u8, offset: u64) Error!usize,
        write: *const fn (*anyopaque, Handle, bytes: []const u8, offset: u64) Error!void,
        sync: *const fn (*anyopaque, Handle) Error!void,
        length: *const fn (*anyopaque, Handle) Error!u64,
        setLength: *const fn (*anyopaque, Handle, u64) Error!void,
        delete: *const fn (*anyopaque, path: []const u8) Error!void,
        rename: *const fn (*anyopaque, old: []const u8, new: []const u8) Error!void,
        makePath: *const fn (*anyopaque, path: []const u8) Error!void,
        syncDir: *const fn (*anyopaque, path: []const u8) Error!void,
        list: *const fn (*anyopaque, gpa: Allocator, path: []const u8) Error![][]const u8,
    };

    pub fn open(files: Files, path: []const u8, create: Create) Error!File {
        return .{ .files = files, .handle = try files.vtable.open(files.ptr, path, create) };
    }

    pub fn delete(files: Files, path: []const u8) Error!void {
        return files.vtable.delete(files.ptr, path);
    }

    /// Replaces `new` if it exists.
    pub fn rename(files: Files, old: []const u8, new: []const u8) Error!void {
        return files.vtable.rename(files.ptr, old, new);
    }

    pub fn makePath(files: Files, path: []const u8) Error!void {
        return files.vtable.makePath(files.ptr, path);
    }

    pub fn syncDir(files: Files, path: []const u8) Error!void {
        return files.vtable.syncDir(files.ptr, path);
    }

    /// Names of the files directly in a directory, sorted. Free with `freeList`.
    pub fn list(files: Files, gpa: Allocator, path: []const u8) Error![][]const u8 {
        const names = try files.vtable.list(files.ptr, gpa, path);
        std.mem.sort([]const u8, names, {}, lessThan);
        return names;
    }

    pub fn freeList(gpa: Allocator, names: [][]const u8) void {
        for (names) |name| gpa.free(name);
        gpa.free(names);
    }

    pub fn readAlloc(files: Files, gpa: Allocator, path: []const u8) Error![]u8 {
        const file = try files.open(path, .never);
        defer file.close();
        const bytes = try gpa.alloc(u8, @intCast(try file.length()));
        errdefer gpa.free(bytes);
        if (try file.read(bytes, 0) != bytes.len) return error.InputOutput;
        return bytes;
    }

    /// Writes a whole file so that a crash leaves either the old or the new content.
    pub fn replace(files: Files, path: []const u8, bytes: []const u8) Error!void {
        var buffer: [512]u8 = undefined;
        const temporary = std.fmt.bufPrint(&buffer, "{s}.tmp", .{path}) catch return error.AccessDenied;
        {
            const file = try files.open(temporary, .if_missing);
            defer file.close();
            try file.setLength(0);
            try file.write(bytes, 0);
            try file.sync();
        }
        try files.rename(temporary, path);
        try files.syncDir(dirName(path));
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};

pub const File = struct {
    files: Files,
    handle: Handle,

    pub fn close(file: File) void {
        file.files.vtable.close(file.files.ptr, file.handle);
    }

    /// Returns fewer bytes than asked only at the end of the file.
    pub fn read(file: File, buffer: []u8, offset: u64) Error!usize {
        return file.files.vtable.read(file.files.ptr, file.handle, buffer, offset);
    }

    pub fn write(file: File, bytes: []const u8, offset: u64) Error!void {
        return file.files.vtable.write(file.files.ptr, file.handle, bytes, offset);
    }

    /// Makes earlier writes durable. After a failure, they may be lost even if a later sync works.
    pub fn sync(file: File) Error!void {
        return file.files.vtable.sync(file.files.ptr, file.handle);
    }

    pub fn length(file: File) Error!u64 {
        return file.files.vtable.length(file.files.ptr, file.handle);
    }

    pub fn setLength(file: File, len: u64) Error!void {
        return file.files.vtable.setLength(file.files.ptr, file.handle, len);
    }
};

pub fn dirName(path: []const u8) []const u8 {
    return std.fs.path.dirnamePosix(path) orelse ".";
}

/// Files in a real directory.
pub const DirFiles = struct {
    io: Io,
    dir: Io.Dir,
    /// Without syncs, a crash of the system can destroy everything.
    has_sync: bool = true,

    pub fn files(d: *DirFiles) Files {
        return .{ .ptr = d, .vtable = &vtable };
    }

    const vtable: Files.VTable = .{
        .open = open,
        .close = close,
        .read = read,
        .write = write,
        .sync = sync,
        .length = length,
        .setLength = setLength,
        .delete = delete,
        .rename = rename,
        .makePath = makePath,
        .syncDir = syncDir,
        .list = list,
    };

    fn self(ctx: *anyopaque) *DirFiles {
        return @ptrCast(@alignCast(ctx));
    }

    fn toFile(handle: Handle) Io.File {
        return .{ .handle = handle, .flags = .{ .nonblocking = false } };
    }

    fn mapError(err: anyerror) Error {
        return switch (err) {
            error.FileNotFound, error.NotDir => error.FileNotFound,
            error.PathAlreadyExists => error.PathAlreadyExists,
            error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => error.NoSpaceLeft,
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
    }

    fn open(ctx: *anyopaque, path: []const u8, create: Create) Error!Handle {
        const d = self(ctx);
        const file = switch (create) {
            .never => d.dir.openFile(d.io, path, .{ .mode = .read_write }),
            .if_missing, .exclusive => d.dir.createFile(d.io, path, .{
                .read = true,
                .truncate = false,
                .exclusive = create == .exclusive,
            }),
        } catch |err| return mapError(err);
        return file.handle;
    }

    fn close(ctx: *anyopaque, handle: Handle) void {
        toFile(handle).close(self(ctx).io);
    }

    fn read(ctx: *anyopaque, handle: Handle, buffer: []u8, offset: u64) Error!usize {
        return toFile(handle).readPositionalAll(self(ctx).io, buffer, offset) catch |err| mapError(err);
    }

    fn write(ctx: *anyopaque, handle: Handle, bytes: []const u8, offset: u64) Error!void {
        toFile(handle).writePositionalAll(self(ctx).io, bytes, offset) catch |err| return mapError(err);
    }

    fn sync(ctx: *anyopaque, handle: Handle) Error!void {
        if (!self(ctx).has_sync) return;
        // On Darwin, fsync leaves data in the drive's cache. Some file systems lack F_FULLFSYNC.
        if (comptime builtin.os.tag.isDarwin()) {
            if (std.c.fcntl(handle, std.c.F.FULLFSYNC, @as(c_int, 0)) != -1) return;
        }
        toFile(handle).sync(self(ctx).io) catch |err| return mapError(err);
    }

    fn length(ctx: *anyopaque, handle: Handle) Error!u64 {
        return toFile(handle).length(self(ctx).io) catch |err| mapError(err);
    }

    fn setLength(ctx: *anyopaque, handle: Handle, len: u64) Error!void {
        toFile(handle).setLength(self(ctx).io, len) catch |err| return mapError(err);
    }

    fn delete(ctx: *anyopaque, path: []const u8) Error!void {
        const d = self(ctx);
        d.dir.deleteFile(d.io, path) catch |err| return mapError(err);
    }

    fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) Error!void {
        const d = self(ctx);
        d.dir.rename(old, d.dir, new, d.io) catch |err| return mapError(err);
    }

    fn makePath(ctx: *anyopaque, path: []const u8) Error!void {
        const d = self(ctx);
        d.dir.createDirPath(d.io, path) catch |err| return mapError(err);
        try syncDir(ctx, dirName(path));
    }

    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const d = self(ctx);
        // Without `iterate`, the handle may not allow syncing.
        const dir = d.dir.openDir(d.io, path, .{ .iterate = true }) catch |err| return mapError(err);
        defer dir.close(d.io);
        try sync(ctx, dir.handle);
    }

    fn list(ctx: *anyopaque, gpa: Allocator, path: []const u8) Error![][]const u8 {
        const d = self(ctx);
        const dir = d.dir.openDir(d.io, path, .{ .iterate = true }) catch |err| return mapError(err);
        defer dir.close(d.io);

        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| gpa.free(name);
            names.deinit(gpa);
        }
        var entries = dir.iterate();
        while (entries.next(d.io) catch |err| return mapError(err)) |entry| {
            if (entry.kind != .file) continue;
            const name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(name);
            try names.append(gpa, name);
        }
        return names.toOwnedSlice(gpa);
    }
};

/// Checks that every version of `Files` must pass. The directory must be empty.
pub fn testConformance(files: Files) !void {
    const testing = std.testing;
    const gpa = testing.allocator;

    try testing.expectError(error.FileNotFound, files.open("a", .never));
    try files.makePath("d");
    const file = try files.open("d/a", .exclusive);
    try testing.expectError(error.PathAlreadyExists, files.open("d/a", .exclusive));

    // A write past the end leaves zeros in the gap.
    try file.write("hello", 3);
    var buffer: [16]u8 = undefined;
    try testing.expectEqual(8, try file.read(&buffer, 0));
    try testing.expectEqualStrings("\x00\x00\x00hello", buffer[0..8]);
    try testing.expectEqual(0, try file.read(&buffer, 100));
    try file.setLength(5);
    try file.setLength(7);
    try testing.expectEqual(7, try file.length());
    try testing.expectEqual(4, try file.read(&buffer, 3));
    try testing.expectEqualStrings("he\x00\x00", buffer[0..4]);
    try file.sync();
    file.close();

    try files.replace("d/b", "one");
    try files.replace("d/b", "two");
    const content = try files.readAlloc(gpa, "d/b");
    defer gpa.free(content);
    try testing.expectEqualStrings("two", content);

    const names = try files.list(gpa, "d");
    defer Files.freeList(gpa, names);
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings("a", names[0]);
    try testing.expectEqualStrings("b", names[1]);

    try files.delete("d/a");
    try testing.expectError(error.FileNotFound, files.delete("d/a"));
    try files.syncDir("d");
}

test "real directory" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir_files: DirFiles = .{ .io = std.testing.io, .dir = tmp.dir };
    try testConformance(dir_files.files());
}
