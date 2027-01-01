//! One client socket, with a time limit for reading.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const Stream = std.Io.net.Stream;

/// Must stay where it is once `reader` is in use.
pub const Connection = struct {
    io: Io,
    stream: Stream,
    /// Reading fails from then on.
    deadline: ?Io.Clock.Timestamp = null,
    is_timed_out: bool = false,
    reader: Io.Reader,
    stream_writer: Stream.Writer,

    pub fn init(io: Io, stream: Stream, read_buffer: []u8, write_buffer: []u8) Connection {
        return .{
            .io = io,
            .stream = stream,
            .reader = .{
                .vtable = &.{ .stream = streamTo, .readVec = readVec },
                .buffer = read_buffer,
                .seek = 0,
                .end = 0,
            },
            .stream_writer = stream.writer(io, write_buffer),
        };
    }

    pub fn writer(c: *Connection) *Io.Writer {
        return &c.stream_writer.interface;
    }

    /// 0 stands for no limit.
    pub fn setTimeout(c: *Connection, timeout_ms: i64) void {
        c.deadline = if (timeout_ms == 0) null else .fromNow(c.io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
    }

    fn streamTo(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const c: *Connection = @alignCast(@fieldParentPtr("reader", r));
        const n = try c.read(dest);
        w.advance(n);
        return n;
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const c: *Connection = @alignCast(@fieldParentPtr("reader", r));
        // Large reads go straight to their destination, small ones fill the buffer.
        if (data.len > 0 and data[0].len >= r.buffer.len) return c.read(data[0]);
        if (r.seek == r.end) {
            r.seek = 0;
            r.end = 0;
        }
        r.end += try c.read(r.buffer[r.end..]);
        return 0;
    }

    fn read(c: *Connection, dest: []u8) Io.Reader.Error!usize {
        if (c.deadline) |deadline| try c.waitUntil(deadline);
        const n = posix.read(c.stream.socket.handle, dest) catch return error.ReadFailed;
        return if (n == 0) error.EndOfStream else n;
    }

    fn waitUntil(c: *Connection, deadline: Io.Clock.Timestamp) Io.Reader.Error!void {
        while (true) {
            const left = Io.Clock.Timestamp.now(c.io, .awake).durationTo(deadline).raw.nanoseconds;
            if (left <= 0) {
                c.is_timed_out = true;
                return error.ReadFailed;
            }
            const ms: i32 = @intCast(@min(@divFloor(left, std.time.ns_per_ms) + 1, std.math.maxInt(i32)));
            var fds = [_]posix.pollfd{.{ .fd = c.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
            if ((posix.poll(&fds, ms) catch return error.ReadFailed) > 0) return;
        }
    }
};
