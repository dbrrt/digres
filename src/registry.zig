//! All connections of the server, so that other threads can cancel their queries or end them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Stream = std.Io.net.Stream;
const CancelKey = @import("protocol.zig").CancelKey;
const Interrupt = @import("interrupt.zig").Interrupt;

/// The part of a session that other threads may use.
pub const Peer = struct {
    stream: Stream,
    interrupt: Interrupt,
    key: CancelKey = .{ .process_id = 0, .secret = 0 },
    /// The session ends as soon as it waits for its client.
    is_draining: std.atomic.Value(bool) = .init(false),
    is_session: bool = false,
};

pub const Registry = struct {
    io: Io,
    gpa: Allocator,
    max_sessions: usize,
    mutex: Io.Mutex = .init,
    peers: std.ArrayList(*Peer) = .empty,
    session_count: usize = 0,
    last_id: u32 = 0,
    is_draining: bool = false,

    pub fn deinit(r: *Registry) void {
        std.debug.assert(r.peers.items.len == 0);
        r.peers.deinit(r.gpa);
        r.* = undefined;
    }

    /// Gives the connection its key. Before `remove`, its socket must stay open.
    pub fn add(r: *Registry, peer: *Peer) error{ TooMany, OutOfMemory }!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        // Some more than sessions: a full server still takes requests to cancel.
        if (r.peers.items.len >= 2 * r.max_sessions + 10) return error.TooMany;
        try r.peers.append(r.gpa, peer);

        r.last_id = nextId(r.last_id);
        while (r.find(r.last_id) != null) r.last_id = nextId(r.last_id);
        var secret: [4]u8 = undefined;
        r.io.random(&secret);
        peer.key = .{ .process_id = r.last_id, .secret = @bitCast(secret) };
        if (r.is_draining) drainPeer(r.io, peer);
    }

    /// Clients take the id for a positive 32-bit number.
    fn nextId(id: u32) u32 {
        return if (id == std.math.maxInt(i32)) 1 else id + 1;
    }

    pub fn remove(r: *Registry, peer: *Peer) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        _ = r.peers.swapRemove(std.mem.indexOfScalar(*Peer, r.peers.items, peer).?);
        if (peer.is_session) r.session_count -= 1;
    }

    /// Counts the connection as a session, unless there are too many.
    pub fn startSession(r: *Registry, peer: *Peer) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.session_count >= r.max_sessions) return false;
        r.session_count += 1;
        peer.is_session = true;
        return true;
    }

    /// Cancels the running query of a session. A wrong key does nothing.
    pub fn cancel(r: *Registry, key: CancelKey) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const peer = r.find(key.process_id) orelse return;
        const expected = std.mem.toBytes(peer.key.secret);
        if (std.crypto.timing_safe.eql([4]u8, expected, std.mem.toBytes(key.secret))) peer.interrupt.cancel();
    }

    fn find(r: *Registry, process_id: u32) ?*Peer {
        for (r.peers.items) |peer| if (peer.key.process_id == process_id) return peer;
        return null;
    }

    /// Ends all sessions: first the idle ones, after `grace` those that still run a query too.
    pub fn shutDown(r: *Registry, grace: Io.Duration) void {
        {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            r.is_draining = true;
            for (r.peers.items) |peer| drainPeer(r.io, peer);
        }
        if (r.waitUntilEmpty(grace)) return;
        r.forEach(terminatePeer);
        if (r.waitUntilEmpty(.fromSeconds(2))) return;
        // These do not read what is sent to them.
        r.forEach(disconnectPeer);
        _ = r.waitUntilEmpty(.fromSeconds(60));
    }

    fn forEach(r: *Registry, comptime f: fn (Io, *Peer) void) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.peers.items) |peer| f(r.io, peer);
    }

    fn drainPeer(io: Io, peer: *Peer) void {
        peer.is_draining.store(true, .release);
        // A session that waits for its client wakes up, and can still send.
        peer.stream.shutdown(io, .recv) catch {};
    }

    fn terminatePeer(_: Io, peer: *Peer) void {
        peer.interrupt.terminate();
    }

    fn disconnectPeer(io: Io, peer: *Peer) void {
        peer.stream.shutdown(io, .both) catch {};
    }

    fn waitUntilEmpty(r: *Registry, limit: Io.Duration) bool {
        const end: Io.Clock.Timestamp = .fromNow(r.io, .{ .raw = limit, .clock = .awake });
        while (r.count() > 0) {
            if (end.compare(.lte, .now(r.io, .awake))) return false;
            r.io.sleep(.fromMilliseconds(5), .awake) catch return false;
        }
        return true;
    }

    pub fn count(r: *Registry) usize {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return r.peers.items.len;
    }
};
