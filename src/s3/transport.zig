//! One HTTP exchange. The S3 client works on top of this interface, so the same code runs over the
//! network and against the simulator in `fake.zig`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Header = std.http.Header;

pub const Error = error{
    /// The request was not sent, so it had no effect.
    NotSent,
    /// The request may have been carried out, but there is no complete answer.
    NoResponse,
    Canceled,
    OutOfMemory,
};

pub const Request = struct {
    method: std.http.Method,
    is_tls: bool = true,
    /// With the port, unless it is the usual one.
    host: []const u8,
    /// As it is sent, with special characters encoded.
    path: []const u8 = "/",
    /// The same, without the question mark.
    query: []const u8 = "",
    /// Names are in lower case. `host` and `content-length` are added when the request is sent.
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// For the whole exchange.
    timeout: Io.Duration = .fromSeconds(30),
};

pub const Response = struct {
    status: u16,
    headers: []const Header = &.{},
    body: []u8 = &.{},

    pub fn header(response: Response, name: []const u8) ?[]const u8 {
        for (response.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

pub const Transport = struct {
    ptr: *anyopaque,
    sendFn: *const fn (*anyopaque, arena: Allocator, request: Request) Error!Response,

    /// The response lives in `arena`.
    pub fn send(t: Transport, arena: Allocator, request: Request) Error!Response {
        return t.sendFn(t.ptr, arena, request);
    }
};

/// Keeps connections open between requests. Any number of threads can use it.
pub const HttpTransport = struct {
    client: std.http.Client,

    const Outcome = union(enum) {
        response: Error!Response,
        timeout: Io.Cancelable!void,
    };

    pub fn init(gpa: Allocator, io: Io) HttpTransport {
        return .{ .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(t: *HttpTransport) void {
        t.client.deinit();
    }

    pub fn transport(t: *HttpTransport) Transport {
        return .{ .ptr = t, .sendFn = send };
    }

    fn send(ctx: *anyopaque, arena: Allocator, request: Request) Error!Response {
        const t: *HttpTransport = @ptrCast(@alignCast(ctx));
        const io = t.client.io;
        var was_sent: std.atomic.Value(bool) = .init(false);
        var outcomes: [2]Outcome = undefined;
        var select: Io.Select(Outcome) = .init(io, &outcomes);
        defer select.cancelDiscard();
        select.concurrent(.response, exchange, .{ t, arena, request, &was_sent }) catch return error.NotSent;
        select.concurrent(.timeout, Io.sleep, .{ io, request.timeout, .awake }) catch return error.NotSent;
        return switch (try select.await()) {
            .response => |response| response,
            .timeout => if (was_sent.load(.acquire)) error.NoResponse else error.NotSent,
        };
    }

    fn exchange(t: *HttpTransport, arena: Allocator, request: Request, was_sent: *std.atomic.Value(bool)) Error!Response {
        const uri: std.Uri = .{
            .scheme = if (request.is_tls) "https" else "http",
            .host = .{ .percent_encoded = hostName(request.host) },
            .port = portOf(request.host) catch return error.NotSent,
            .path = .{ .percent_encoded = request.path },
            .query = if (request.query.len > 0) .{ .percent_encoded = request.query } else null,
        };
        var r = t.client.request(request.method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .host = .{ .override = request.host },
                .accept_encoding = .omit,
                .user_agent = .{ .override = "digres" },
            },
            .extra_headers = request.headers,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => error.NotSent,
        };
        defer r.deinit();
        // A connection where something went wrong can't be used again.
        errdefer r.connection.?.closing = true;

        was_sent.store(true, .release);
        if (request.method.requestHasBody()) {
            // The body is not changed: it is the buffer of a writer that is full from the start.
            r.sendBodyComplete(@constCast(request.body)) catch return error.NoResponse;
        } else r.sendBodiless() catch return error.NoResponse;

        var response = r.receiveHead(&.{}) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.NoResponse,
        };
        var headers: std.ArrayList(Header) = .empty;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| try headers.append(arena, .{
            .name = try arena.dupe(u8, h.name),
            .value = try arena.dupe(u8, h.value),
        });
        const status: u16 = @intFromEnum(response.head.status);
        const has_body = request.method.responseHasBody() and
            response.head.status != .no_content and
            response.head.status != .not_modified and
            response.head.status.class() != .informational;
        if (!has_body) {
            r.reader.state = .ready;
            return .{ .status = status, .headers = headers.items };
        }
        const reader = response.reader(&.{});
        const body = if (response.head.content_length) |len|
            reader.readAlloc(arena, std.math.cast(usize, len) orelse return error.OutOfMemory)
        else
            reader.allocRemaining(arena, .unlimited);
        return .{
            .status = status,
            .headers = headers.items,
            .body = body catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.NoResponse,
        };
    }

    /// Without the port. An IPv6 address keeps its brackets.
    fn hostName(host: []const u8) []const u8 {
        return host[0 .. portStart(host) orelse host.len];
    }

    fn portOf(host: []const u8) !?u16 {
        const start = portStart(host) orelse return null;
        return try std.fmt.parseInt(u16, host[start + 1 ..], 10);
    }

    fn portStart(host: []const u8) ?usize {
        const colon = std.mem.findScalarLast(u8, host, ':') orelse return null;
        return if (std.mem.findScalarPos(u8, host, colon, ']') == null) colon else null;
    }
};

test "host names with ports" {
    const testing = std.testing;
    try testing.expectEqualStrings("localhost", HttpTransport.hostName("localhost:9000"));
    try testing.expectEqual(9000, try HttpTransport.portOf("localhost:9000"));
    try testing.expectEqual(null, try HttpTransport.portOf("s3.amazonaws.com"));
    try testing.expectEqualStrings("[::1]", HttpTransport.hostName("[::1]:80"));
    try testing.expectEqual(null, try HttpTransport.portOf("[::1]"));
}
