//! A simulated machine: files, clock, and randomness that all follow from one seed.
//!
//! Files lose unsynced data in a crash the way real disks do: any subset of the unsynced sectors
//! may have been written. Tests print their seed, and the same seed gives the same run.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const files_mod = @import("files.zig");
const Files = files_mod.Files;
const Handle = files_mod.Handle;
const Error = files_mod.Error;

const sector_size = 512;

pub const Faults = struct {
    /// Chances, out of 1000, that an operation fails with `InputOutput`.
    read: u16 = 0,
    write: u16 = 0,
    sync: u16 = 0,
    /// Only files that were created below this path fail like that.
    below: []const u8 = "",
    /// Total size of all files, after which writes fail with `NoSpaceLeft`.
    capacity: u64 = std.math.maxInt(u64),
};

const Inode = struct {
    first_name: []const u8,
    /// What readers see.
    live: std.ArrayList(u8) = .empty,
    /// What is certain to survive a crash.
    durable: std.ArrayList(u8) = .empty,
    /// Sectors that differ between the two.
    dirty: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
};

const Names = std.StringArrayHashMapUnmanaged(*Inode);

pub const Sim = struct {
    gpa: Allocator,
    /// Holds names and inodes. They are small and live until the end of the simulation.
    arena: std.heap.ArenaAllocator,
    prng: std.Random.DefaultPrng,
    now_ns: i96 = 1_700_000_000 * std.time.ns_per_s,
    faults: Faults = .{},
    live_names: Names = .empty,
    durable_names: Names = .empty,
    open_files: std.ArrayList(?*Inode) = .empty,
    inodes: std.ArrayList(*Inode) = .empty,
    used: u64 = 0,
    /// Stops the machine after this many more changes to the disk.
    crash_after: ?u64 = null,
    crashed: bool = false,

    pub fn init(gpa: Allocator, seed: u64) Sim {
        return .{ .gpa = gpa, .arena = .init(gpa), .prng = .init(seed) };
    }

    pub fn deinit(s: *Sim) void {
        for (s.inodes.items) |inode| {
            inode.live.deinit(s.gpa);
            inode.durable.deinit(s.gpa);
            inode.dirty.deinit(s.gpa);
        }
        s.inodes.deinit(s.gpa);
        s.open_files.deinit(s.gpa);
        s.live_names.deinit(s.gpa);
        s.durable_names.deinit(s.gpa);
        s.arena.deinit();
        s.* = undefined;
    }

    pub fn random(s: *Sim) std.Random {
        return s.prng.random();
    }

    pub fn advance(s: *Sim, duration: Io.Duration) void {
        s.now_ns += duration.nanoseconds;
    }

    /// An `Io` with simulated time and randomness. All other operations fail, except locks that
    /// are free. Sleeping advances the clock and returns at once.
    pub fn io(s: *Sim) Io {
        return .{ .userdata = s, .vtable = &io_vtable };
    }

    pub fn files(s: *Sim) Files {
        return .{ .ptr = s, .vtable = &files_vtable };
    }

    /// Loses power and starts again. All open files are gone.
    pub fn crash(s: *Sim) Allocator.Error!void {
        for (s.inodes.items) |inode| {
            for (inode.dirty.keys()) |sector| {
                if (s.random().boolean()) try s.persistSector(inode, sector);
            }
            inode.dirty.clearRetainingCapacity();
            inode.live.clearRetainingCapacity();
            try inode.live.appendSlice(s.gpa, inode.durable.items);
        }

        // Unsynced names: each change may or may not have been written.
        var changed: Names = .empty;
        defer changed.deinit(s.gpa);
        for ([_]Names{ s.live_names, s.durable_names }) |names| {
            for (names.keys()) |name| {
                if (s.live_names.get(name) != s.durable_names.get(name)) try changed.put(s.gpa, name, undefined);
            }
        }
        for (changed.keys()) |name| {
            if (s.random().boolean()) try s.persistName(name);
        }
        s.live_names.clearRetainingCapacity();
        for (s.durable_names.keys(), s.durable_names.values()) |name, inode| {
            try s.live_names.put(s.gpa, name, inode);
        }

        s.open_files.clearRetainingCapacity();
        s.recount();
        s.crash_after = null;
        s.crashed = false;
    }

    /// Only the process ends. What it wrote is there, but not safe from the next crash.
    pub fn kill(s: *Sim) void {
        s.open_files.clearRetainingCapacity();
        s.crash_after = null;
        s.crashed = false;
    }

    fn persistSector(s: *Sim, inode: *Inode, sector: u64) Allocator.Error!void {
        const start: usize = @intCast(sector * sector_size);
        const end = @min(start + sector_size, inode.live.items.len);
        if (start >= end) {
            // The file was cut before this sector.
            inode.durable.shrinkRetainingCapacity(@min(inode.durable.items.len, @max(start, inode.live.items.len)));
            return;
        }
        if (inode.durable.items.len < end) {
            try inode.durable.appendNTimes(s.gpa, 0, end - inode.durable.items.len);
        }
        @memcpy(inode.durable.items[start..end], inode.live.items[start..end]);
    }

    fn persistName(s: *Sim, name: []const u8) Allocator.Error!void {
        if (s.live_names.get(name)) |inode| {
            try s.durable_names.put(s.gpa, name, inode);
        } else {
            _ = s.durable_names.swapRemove(name);
        }
    }

    fn recount(s: *Sim) void {
        s.used = 0;
        for (s.live_names.values()) |inode| s.used += inode.live.items.len;
    }

    fn fails(s: *Sim, path: []const u8, per_mille: u16) bool {
        return per_mille != 0 and std.mem.startsWith(u8, path, s.faults.below) and s.random().uintLessThan(u16, 1000) < per_mille;
    }

    /// Counts a change to the disk and fails if the machine stops here.
    fn step(s: *Sim) Error!void {
        if (s.crashed) return error.InputOutput;
        const left = s.crash_after orelse return;
        if (left == 0) {
            s.crashed = true;
            return error.InputOutput;
        }
        s.crash_after = left - 1;
    }

    const files_vtable: Files.VTable = .{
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

    fn self(ctx: *anyopaque) *Sim {
        return @ptrCast(@alignCast(ctx));
    }

    fn inodeOf(s: *Sim, handle: Handle) Error!*Inode {
        // Handles from before a crash fail, as they would in a dead process.
        const index: usize = @intCast(handle);
        if (s.crashed or index >= s.open_files.items.len) return error.InputOutput;
        return s.open_files.items[index] orelse error.InputOutput;
    }

    fn open(ctx: *anyopaque, path: []const u8, create: files_mod.Create) Error!Handle {
        const s = self(ctx);
        if (s.crashed) return error.InputOutput;
        const inode = if (s.live_names.get(path)) |inode| found: {
            if (create == .exclusive) return error.PathAlreadyExists;
            break :found inode;
        } else created: {
            if (create == .never) return error.FileNotFound;
            try s.step();
            const inode = try s.arena.allocator().create(Inode);
            inode.* = .{ .first_name = try s.arena.allocator().dupe(u8, path) };
            try s.inodes.append(s.gpa, inode);
            try s.live_names.put(s.gpa, inode.first_name, inode);
            break :created inode;
        };
        for (s.open_files.items, 0..) |*slot, i| {
            if (slot.* == null) {
                slot.* = inode;
                return @intCast(i);
            }
        }
        try s.open_files.append(s.gpa, inode);
        return @intCast(s.open_files.items.len - 1);
    }

    fn close(ctx: *anyopaque, handle: Handle) void {
        const s = self(ctx);
        const index: usize = @intCast(handle);
        if (index < s.open_files.items.len) s.open_files.items[index] = null;
    }

    fn read(ctx: *anyopaque, handle: Handle, buffer: []u8, offset: u64) Error!usize {
        const s = self(ctx);
        const inode = try s.inodeOf(handle);
        if (s.fails(inode.first_name, s.faults.read)) return error.InputOutput;
        if (offset >= inode.live.items.len) return 0;
        const bytes = inode.live.items[@intCast(offset)..];
        const len = @min(bytes.len, buffer.len);
        @memcpy(buffer[0..len], bytes[0..len]);
        return len;
    }

    fn write(ctx: *anyopaque, handle: Handle, bytes: []const u8, offset: u64) Error!void {
        const s = self(ctx);
        const inode = try s.inodeOf(handle);
        if (bytes.len == 0) return;

        var len = bytes.len;
        var result: Error!void = {};
        if (s.step()) {
            if (s.fails(inode.first_name, s.faults.write)) result = error.InputOutput;
        } else |err| result = err;
        // A failed write may have written some of its bytes.
        if (std.meta.isError(result)) len = s.random().uintLessThan(usize, bytes.len + 1);

        const start: usize = @intCast(offset);
        const old_len = inode.live.items.len;
        if (start + len > old_len) {
            const growth = start + len - old_len;
            if (growth > s.faults.capacity -| s.used) return error.NoSpaceLeft;
            try inode.live.appendNTimes(s.gpa, 0, growth);
            s.used += growth;
        }
        @memcpy(inode.live.items[start..][0..len], bytes[0..len]);
        try s.markDirty(inode, @min(start, old_len), start + len);
        return result;
    }

    fn markDirty(s: *Sim, inode: *Inode, start: usize, end: usize) Error!void {
        var sector: u64 = start / sector_size;
        while (sector * sector_size < end) : (sector += 1) try inode.dirty.put(s.gpa, sector, {});
    }

    fn sync(ctx: *anyopaque, handle: Handle) Error!void {
        const s = self(ctx);
        const inode = try s.inodeOf(handle);
        try s.step();
        if (s.fails(inode.first_name, s.faults.sync)) {
            // As on Linux, the kernel forgets the writes that failed: a retry does not help.
            // Readers still see them, but they are gone after a crash.
            for (inode.dirty.keys()) |sector| {
                if (s.random().boolean()) try s.persistSector(inode, sector);
            }
            inode.dirty.clearRetainingCapacity();
            return error.InputOutput;
        }
        for (inode.dirty.keys()) |sector| try s.persistSector(inode, sector);
        inode.dirty.clearRetainingCapacity();
    }

    fn length(ctx: *anyopaque, handle: Handle) Error!u64 {
        return (try self(ctx).inodeOf(handle)).live.items.len;
    }

    fn setLength(ctx: *anyopaque, handle: Handle, new_len: u64) Error!void {
        const s = self(ctx);
        const inode = try s.inodeOf(handle);
        try s.step();
        const len: usize = @intCast(new_len);
        const old_len = inode.live.items.len;
        if (len > old_len) {
            if (len - old_len > s.faults.capacity -| s.used) return error.NoSpaceLeft;
            try inode.live.appendNTimes(s.gpa, 0, len - old_len);
        } else {
            inode.live.shrinkRetainingCapacity(len);
        }
        s.used = s.used - old_len + len;
        try s.markDirty(inode, @min(len, old_len), @max(len, old_len));
    }

    fn delete(ctx: *anyopaque, path: []const u8) Error!void {
        const s = self(ctx);
        try s.step();
        const removed = s.live_names.fetchSwapRemove(path) orelse return error.FileNotFound;
        s.used -= removed.value.live.items.len;
    }

    fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) Error!void {
        const s = self(ctx);
        try s.step();
        const inode = s.live_names.get(old) orelse return error.FileNotFound;
        const name = try s.arena.allocator().dupe(u8, new);
        try s.live_names.put(s.gpa, name, inode);
        _ = s.live_names.swapRemove(old);
        s.recount();
    }

    fn makePath(ctx: *anyopaque, _: []const u8) Error!void {
        // Directories exist when they are named.
        try self(ctx).step();
    }

    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const s = self(ctx);
        try s.step();
        if (s.fails(path, s.faults.sync)) return error.InputOutput;
        for (s.live_names.keys()) |name| {
            if (std.mem.eql(u8, files_mod.dirName(name), path)) try s.persistName(name);
        }
        var i: usize = 0;
        while (i < s.durable_names.count()) {
            const name = s.durable_names.keys()[i];
            if (std.mem.eql(u8, files_mod.dirName(name), path) and !s.live_names.contains(name)) {
                s.durable_names.swapRemoveAt(i);
            } else i += 1;
        }
    }

    fn list(ctx: *anyopaque, gpa: Allocator, path: []const u8) Error![][]const u8 {
        const s = self(ctx);
        if (s.crashed) return error.InputOutput;
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| gpa.free(name);
            names.deinit(gpa);
        }
        for (s.live_names.keys()) |name| {
            if (!std.mem.eql(u8, files_mod.dirName(name), path)) continue;
            const base = try gpa.dupe(u8, std.fs.path.basenamePosix(name));
            errdefer gpa.free(base);
            try names.append(gpa, base);
        }
        return names.toOwnedSlice(gpa);
    }

    const io_vtable: Io.VTable = vtable: {
        var vtable = Io.failing.vtable.*;
        vtable.now = ioNow;
        vtable.sleep = ioSleep;
        vtable.random = ioRandom;
        vtable.randomSecure = ioRandomSecure;
        vtable.swapCancelProtection = ioSwapCancelProtection;
        break :vtable vtable;
    };

    fn ioNow(userdata: ?*anyopaque, _: Io.Clock) Io.Timestamp {
        return .{ .nanoseconds = self(userdata.?).now_ns };
    }

    fn ioSleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const s = self(userdata.?);
        switch (timeout) {
            .none => {},
            .duration => |duration| s.now_ns += duration.raw.nanoseconds,
            .deadline => |deadline| s.now_ns = @max(s.now_ns, deadline.raw.nanoseconds),
        }
    }

    fn ioRandom(userdata: ?*anyopaque, buffer: []u8) void {
        self(userdata.?).random().bytes(buffer);
    }

    /// Nothing is ever canceled here.
    fn ioSwapCancelProtection(_: ?*anyopaque, _: Io.CancelProtection) Io.CancelProtection {
        return .unblocked;
    }

    fn ioRandomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
        self(userdata.?).random().bytes(buffer);
    }
};

const testing = std.testing;

test "simulated files behave like real ones" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    try files_mod.testConformance(sim.files());
}

test "synced data survives a crash and the same seed gives the same result" {
    var results: [2][4096]u8 = undefined;
    for (&results) |*result| {
        var sim: Sim = .init(testing.allocator, 42);
        defer sim.deinit();
        var file = try sim.files().open("f", .exclusive);
        try file.write(&@as([4096]u8, @splat('a')), 0);
        try file.sync();
        try sim.files().syncDir(".");
        try file.write(&@as([4096]u8, @splat('b')), 0);
        try sim.crash();

        try testing.expectError(error.InputOutput, file.length());
        file = try sim.files().open("f", .never);
        try testing.expectEqual(4096, try file.read(result, 0));
        const old = std.mem.count(u8, result, "a");
        try testing.expectEqual(4096, old + std.mem.count(u8, result, "b"));
        // A torn write: some sectors are old and some are new.
        try testing.expect(old > 0 and old < 4096 and old % sector_size == 0);
    }
    try testing.expectEqualSlices(u8, &results[0], &results[1]);
}

test "replacing a file is atomic at every crash point" {
    for (0..200) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var sim: Sim = .init(testing.allocator, seed);
        defer sim.deinit();
        try sim.files().replace("f", "old content");
        sim.crash_after = seed % 8;
        const finished = if (sim.files().replace("f", "new content")) true else |_| false;
        try sim.crash();

        const content = try sim.files().readAlloc(testing.allocator, "f");
        defer testing.allocator.free(content);
        const is_new = std.mem.eql(u8, content, "new content");
        try testing.expect(is_new or (!finished and std.mem.eql(u8, content, "old content")));
    }
}

test "faults" {
    var sim: Sim = .init(testing.allocator, 3);
    defer sim.deinit();
    const file = try sim.files().open("f", .exclusive);
    sim.faults = .{ .capacity = 10 };
    try file.write("12345", 0);
    try testing.expectError(error.NoSpaceLeft, file.write("123456", 5));
    sim.faults = .{ .read = 1000, .sync = 1000 };
    var buffer: [1]u8 = undefined;
    try testing.expectError(error.InputOutput, file.read(&buffer, 0));
    try testing.expectError(error.InputOutput, file.sync());
}

test "simulated time" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    const start = Io.Clock.awake.now(sim.io());
    try sim.io().sleep(.fromSeconds(3600), .awake);
    try testing.expectEqual(3600, start.durationTo(Io.Clock.awake.now(sim.io())).toSeconds());
}
