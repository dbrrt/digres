//! Memory with a limit, and arenas that live as long as a session, a query, or a tuple.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Passes requests to another allocator until `limit` bytes are in use.
/// Safe to use from several threads when the backing allocator is.
pub const LimitedAllocator = struct {
    backing: Allocator,
    limit: usize,
    used: std.atomic.Value(usize) = .init(0),

    pub fn allocator(l: *LimitedAllocator) Allocator {
        return .{ .ptr = l, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn reserve(l: *LimitedAllocator, len: usize) bool {
        const before = l.used.fetchAdd(len, .monotonic);
        if (before <= l.limit and len <= l.limit - before) return true;
        l.release(len);
        return false;
    }

    fn release(l: *LimitedAllocator, len: usize) void {
        _ = l.used.fetchSub(len, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const l: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (!l.reserve(len)) return null;
        return l.backing.rawAlloc(len, alignment, ra) orelse {
            l.release(len);
            return null;
        };
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const l: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !l.reserve(new_len - memory.len)) return false;
        const done = l.backing.rawResize(memory, alignment, new_len, ra);
        l.settle(memory.len, new_len, done);
        return done;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const l: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !l.reserve(new_len - memory.len)) return null;
        const moved = l.backing.rawRemap(memory, alignment, new_len, ra);
        l.settle(memory.len, new_len, moved != null);
        return moved;
    }

    /// Corrects the count after a size change: growth was reserved before it, shrinking was not.
    fn settle(l: *LimitedAllocator, old_len: usize, new_len: usize, done: bool) void {
        if (new_len > old_len) {
            if (!done) l.release(new_len - old_len);
        } else {
            if (done) l.release(old_len - new_len);
        }
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const l: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        l.backing.rawFree(memory, alignment, ra);
        l.release(memory.len);
    }
};

/// The arenas of one session. Query and tuple memory count against the query limit.
/// Must not move after `init`, since the arenas point into it.
pub const SessionMemory = struct {
    session_arena: std.heap.ArenaAllocator,
    query_limit: LimitedAllocator,
    query_arena: std.heap.ArenaAllocator,
    tuple_arena: std.heap.ArenaAllocator,

    pub fn init(m: *SessionMemory, gpa: Allocator, query_limit: usize) void {
        m.session_arena = .init(gpa);
        m.query_limit = .{ .backing = gpa, .limit = query_limit };
        m.query_arena = .init(m.query_limit.allocator());
        m.tuple_arena = .init(m.query_limit.allocator());
    }

    pub fn deinit(m: *SessionMemory) void {
        m.tuple_arena.deinit();
        m.query_arena.deinit();
        m.session_arena.deinit();
        m.* = undefined;
    }

    pub fn session(m: *SessionMemory) Allocator {
        return m.session_arena.allocator();
    }

    pub fn query(m: *SessionMemory) Allocator {
        return m.query_arena.allocator();
    }

    pub fn tuple(m: *SessionMemory) Allocator {
        return m.tuple_arena.allocator();
    }

    /// Keeps the capacity, since the next tuple usually needs as much.
    pub fn endTuple(m: *SessionMemory) void {
        _ = m.tuple_arena.reset(.retain_capacity);
    }

    pub fn endQuery(m: *SessionMemory) void {
        _ = m.tuple_arena.reset(.free_all);
        _ = m.query_arena.reset(.free_all);
        std.debug.assert(m.query_limit.used.load(.monotonic) == 0);
    }
};

test "a query over its limit fails and the next one can run" {
    var memory: SessionMemory = undefined;
    memory.init(std.testing.allocator, 64 * 1024);
    defer memory.deinit();

    const kept = try memory.session().dupe(u8, "session");
    for (0..3) |_| {
        _ = try memory.query().alloc(u8, 16 * 1024);
        for (0..1000) |_| {
            _ = try memory.tuple().alloc(u8, 1024);
            memory.endTuple();
        }
        try std.testing.expectError(error.OutOfMemory, memory.query().alloc(u8, 64 * 1024));
        memory.endQuery();
    }
    try std.testing.expectEqualStrings("session", kept);
}

test "size changes are counted" {
    var limited: LimitedAllocator = .{ .backing = std.testing.allocator, .limit = 1000 };
    const gpa = limited.allocator();
    var bytes = try gpa.alloc(u8, 100);
    bytes = try gpa.realloc(bytes, 400);
    try std.testing.expectEqual(400, limited.used.load(.monotonic));
    try std.testing.expectError(error.OutOfMemory, gpa.realloc(bytes, 1001));
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, std.math.maxInt(usize) / 2));
    bytes = try gpa.realloc(bytes, 50);
    try std.testing.expectEqual(50, limited.used.load(.monotonic));
    gpa.free(bytes);
    try std.testing.expectEqual(0, limited.used.load(.monotonic));
}

test "the limit maps to the PostgreSQL out of memory code" {
    var diag: @import("diag.zig").Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    var limited: LimitedAllocator = .{ .backing = std.testing.allocator, .limit = 1 };
    _ = limited.allocator().alloc(u8, 2) catch diag.outOfMemory() catch {};
    try std.testing.expectEqualStrings("53200", diag.report.?.state.code());
}
