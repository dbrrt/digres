//! The S3 client against the simulator: with faults, with threads, and over HTTP.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const blob_store = @import("../blob_store.zig");
const Sim = @import("../sim.zig").Sim;
const client_mod = @import("client.zig");
const Client = client_mod.Client;
const Provider = @import("credentials.zig").Provider;
const Source = @import("credentials.zig").Source;
const Endpoint = @import("endpoint.zig").Endpoint;
const fake = @import("fake.zig");
const FakeS3 = fake.FakeS3;
const store_mod = @import("store.zig");
const transport_mod = @import("transport.zig");

const gpa = testing.allocator;
const static: Source = .{ .static = .{ .access_key = "key", .secret_key = "secret" } };

const Fixture = struct {
    service: FakeS3,
    provider: Provider,
    arena: std.heap.ArenaAllocator,
    client: Client,

    fn init(f: *Fixture, io: Io, seed: u64) !void {
        f.service = .init(gpa, io, seed);
        try f.connect(io, f.service.transport(), "https://" ++ FakeS3.host);
    }

    fn connect(f: *Fixture, io: Io, transport: transport_mod.Transport, url: []const u8) !void {
        f.arena = .init(gpa);
        f.provider = .init(gpa, io, transport, &.{static});
        f.client = .{
            .io = io,
            .gpa = gpa,
            .transport = transport,
            .endpoint = try .init(f.arena.allocator(), .{ .bucket = FakeS3.bucket, .prefix = "db & co/", .url = url }),
            .credentials = &f.provider,
        };
    }

    fn deinit(f: *Fixture) void {
        f.provider.deinit();
        f.arena.deinit();
        f.service.deinit();
    }
};

test "S3 store" {
    for ([_]usize{ 1000, 4 }) |part_size| {
        var sim: Sim = .init(gpa, 1);
        defer sim.deinit();
        var f: Fixture = undefined;
        try f.init(sim.io(), 1);
        defer f.deinit();
        f.client.options.part_size = part_size;
        try blob_store.testConformance(store_mod.store(&f.client));
        try testing.expectEqual(0, f.service.uploads.count());
    }
}

test "S3 store when requests are refused or slow" {
    for (0..50) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var sim: Sim = .init(gpa, seed);
        defer sim.deinit();
        var f: Fixture = undefined;
        try f.init(sim.io(), seed);
        defer f.deinit();
        f.client.options.part_size = if (seed % 2 == 0) 1000 else 4;
        f.service.faults = .{ .not_sent = 100, .throttled = 200, .slow = 100 };
        try blob_store.testConformance(store_mod.store(&f.client));
    }
}

test "long listings and deletes" {
    var sim: Sim = .init(gpa, 1);
    defer sim.deinit();
    var f: Fixture = undefined;
    try f.init(sim.io(), 1);
    defer f.deinit();
    var keys: [2345][]const u8 = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = try std.fmt.allocPrint(f.arena.allocator(), "many/{d:0>5}", .{i});
        _ = try f.client.put(key.*, "x", .absent);
    }
    _ = try f.client.put("other", "x", .absent);

    const store = store_mod.store(&f.client);
    const before = f.service.request_count;
    const listed = try store.list(gpa, "many/");
    defer blob_store.BlobStore.freeList(gpa, listed);
    try testing.expectEqual(3, f.service.request_count - before);
    try testing.expectEqual(keys.len, listed.len);
    for (keys, listed) |key, object| try testing.expectEqualStrings(key, object.key);

    try f.client.deleteMany(&.{});
    try f.client.deleteMany(&keys);
    try testing.expectEqual(6, f.service.request_count - before);
    const left = try store.list(gpa, "");
    defer blob_store.BlobStore.freeList(gpa, left);
    try testing.expectEqual(1, left.len);
    try testing.expectEqualStrings("other", left[0].key);
}

test "a failed upload leaves no parts behind" {
    var sim: Sim = .init(gpa, 1);
    defer sim.deinit();
    var f: Fixture = undefined;
    try f.init(sim.io(), 1);
    defer f.deinit();
    f.client.options.part_size = 10;
    f.service.min_part_size = 10;
    const bytes = "0123456789" ** 7 ++ "end";
    const etag = try f.client.put("big", bytes, .none);
    try testing.expectError(error.PreconditionFailed, f.client.put("big", bytes, .absent));
    f.service.broken_part = 5;
    try testing.expectError(error.AccessDenied, f.client.put("big", bytes ++ "!", .{ .matches = etag }));
    var buffer: [200]u8 = undefined;
    try testing.expect(std.mem.find(u8, f.client.lastFailure(&buffer), "AccessDenied as asked") != null);
    try testing.expectEqual(0, f.service.uploads.count());
    try testing.expectEqual(3, f.service.next_upload - 1);

    const object = try f.client.get(gpa, "big");
    defer gpa.free(object.bytes);
    try testing.expectEqualStrings(bytes, object.bytes);
    try testing.expect(object.etag.eql(etag));
}

/// Writers add their numbers to one object, each after reading it, while requests and answers get
/// lost. Each knows what became of its write, or knows that it does not know.
fn race(seed: u64) !void {
    var sim: Sim = .init(gpa, seed);
    defer sim.deinit();
    var f: Fixture = undefined;
    try f.init(sim.io(), seed);
    defer f.deinit();
    f.client.options.part_size = if (seed % 2 == 0) 1000 else 20;
    f.client.options.deadline = .fromSeconds(if (seed % 3 == 0) 5 else 300);
    f.service.faults = .{
        .not_sent = 30,
        .lost_request = 100,
        .late_request = 100,
        .lost_response = 150,
        .throttled = 50,
        .internal_error = 100,
        .slow = 50,
    };
    const random = sim.random();

    const View = struct { text: std.ArrayList(u8) = .empty, etag: ?blob_store.Etag = null };
    var views: [3]View = @splat(.{});
    defer for (&views) |*view| view.text.deinit(gpa);
    var results: [60]enum { written, refused, unknown } = undefined;
    for (&results, 0..) |*result, number| {
        const view = &views[random.uintLessThan(usize, views.len)];
        // Sometimes a writer works with an old view.
        if (random.uintLessThan(u8, 4) > 0) {
            if (f.client.get(gpa, "log")) |object| {
                defer gpa.free(object.bytes);
                view.etag = object.etag;
                view.text.clearRetainingCapacity();
                try view.text.appendSlice(gpa, object.bytes);
            } else |err| if (err != error.NotFound and err != error.Unavailable) return err;
        }
        try view.text.print(gpa, "{d},", .{number});
        if (f.client.put("log", view.text.items, if (view.etag) |etag| .{ .matches = etag } else .absent)) |etag| {
            view.etag = etag;
            result.* = .written;
        } else |err| {
            result.* = switch (err) {
                error.PreconditionFailed => .refused,
                error.Unavailable => .unknown,
                else => return err,
            };
            view.* = .{ .text = view.text };
            view.text.clearRetainingCapacity();
        }
    }

    f.service.faults = .{};
    const final = try f.client.get(gpa, "log");
    defer gpa.free(final.bytes);
    var counts: [results.len]u8 = @splat(0);
    var numbers = std.mem.tokenizeScalar(u8, final.bytes, ',');
    while (numbers.next()) |number| counts[try std.fmt.parseInt(usize, number, 10)] += 1;
    for (results, counts) |result, count| switch (result) {
        .written => try testing.expectEqual(1, count),
        .refused => try testing.expectEqual(0, count),
        .unknown => try testing.expect(count <= 1),
    };
}

test "a lost answer never causes a double effect" {
    for (0..300) |seed| race(seed) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
}

test "of writers at the same time, one wins" {
    var f: Fixture = undefined;
    try f.init(testing.io, 1);
    defer f.deinit();
    const Writer = struct {
        fn run(client: *Client, number: u8, wins: *std.atomic.Value(u32)) void {
            _ = client.put("one", &.{number}, .absent) catch |err| {
                if (err != error.PreconditionFailed) wins.store(100, .monotonic);
                return;
            };
            _ = wins.fetchAdd(1, .monotonic);
        }
    };
    for (0..20) |_| {
        var wins: std.atomic.Value(u32) = .init(0);
        var group: Io.Group = .init;
        defer group.cancel(testing.io);
        for (0..8) |number| try group.concurrent(testing.io, Writer.run, .{ &f.client, @intCast(number), &wins });
        try group.await(testing.io);
        try testing.expectEqual(1, wins.load(.monotonic));
        try f.client.delete("one");
    }
}

test "a service without conditional writes is refused" {
    var sim: Sim = .init(gpa, 1);
    defer sim.deinit();
    var f: Fixture = undefined;
    try f.init(sim.io(), 1);
    defer f.deinit();
    try store_mod.probe(store_mod.store(&f.client), 7);
    try testing.expectEqual(0, f.service.objects.count());
    f.service.honors_conditions = false;
    try testing.expectError(error.NoConditionalWrites, store_mod.probe(store_mod.store(&f.client), 7));
    try testing.expectEqual(0, f.service.objects.count());
    f.service.credentials.secret_key = "another";
    try testing.expectError(error.AccessDenied, store_mod.probe(store_mod.store(&f.client), 7));
}

test "credentials that expired early are loaded again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "[default]\naws_access_key_id=key\naws_secret_access_key=secret\naws_session_token=";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c", .data = text ++ "old" });
    var f: Fixture = undefined;
    try f.init(testing.io, 1);
    defer f.deinit();
    const path = try std.fmt.allocPrint(f.arena.allocator(), ".zig-cache/tmp/{s}/c", .{&tmp.sub_path});
    const sources = [_]Source{.{ .profile = .{ .path = path, .name = "default" } }};
    f.provider.sources = &sources;
    f.service.credentials.session_token = "old";
    _ = try f.client.put("a", "1", .none);
    f.service.credentials.session_token = "new";
    try testing.expectError(error.AccessDenied, f.client.put("a", "2", .none));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c", .data = text ++ "new" });
    _ = try f.client.put("a", "3", .none);
    try testing.expectEqual(1, (try f.client.head("a")).size);
}

/// Serves a `FakeS3` over HTTP.
const HttpServer = struct {
    service: *FakeS3,
    listener: Io.net.Server,
    group: Io.Group = .init,
    /// Takes requests and never answers.
    is_silent: std.atomic.Value(bool) = .init(false),

    fn listen(s: *HttpServer) void {
        while (true) {
            const stream = s.listener.accept(testing.io) catch return;
            s.group.concurrent(testing.io, serve, .{ s, stream }) catch return stream.close(testing.io);
        }
    }

    fn serve(s: *HttpServer, stream: Io.net.Stream) void {
        defer stream.close(testing.io);
        var in_buffer: [16 << 10]u8 = undefined;
        var out_buffer: [4 << 10]u8 = undefined;
        var in = stream.reader(testing.io, &in_buffer);
        var out = stream.writer(testing.io, &out_buffer);
        var server: std.http.Server = .init(&in.interface, &out.interface);
        while (true) s.answer(&server) catch return;
    }

    fn answer(s: *HttpServer, server: *std.http.Server) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var r = try server.receiveHead();
        var headers: std.ArrayList(transport_mod.Header) = .empty;
        var host: []const u8 = "";
        var it = r.iterateHeaders();
        while (it.next()) |h| {
            const copy: transport_mod.Header = .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) };
            if (std.ascii.eqlIgnoreCase(h.name, "host")) host = copy.value;
            try headers.append(arena, copy);
        }
        const target = try arena.dupe(u8, r.head.target);
        const question = std.mem.findScalar(u8, target, '?') orelse target.len;
        var request: transport_mod.Request = .{
            .method = r.head.method,
            .host = host,
            .path = target[0..question],
            .query = target[@min(question + 1, target.len)..],
            .headers = headers.items,
        };
        if (request.method.requestHasBody()) request.body = try r.readerExpectNone(&.{}).allocRemaining(arena, .unlimited);
        if (s.is_silent.load(.acquire)) try testing.io.sleep(.fromSeconds(60), .awake);

        s.service.mutex.lockUncancelable(testing.io);
        const response = s.service.handle(arena, request);
        s.service.mutex.unlock(testing.io);
        const found = try response;
        var sent: std.ArrayList(transport_mod.Header) = .empty;
        for (found.headers) |h| if (!std.ascii.eqlIgnoreCase(h.name, "content-length")) try sent.append(arena, h);
        // Of the answer to HEAD, only the length is sent.
        const len = if (request.method == .HEAD) try std.fmt.parseInt(usize, found.header("content-length") orelse "0", 10) else 0;
        try r.respond(if (request.method == .HEAD) try arena.alloc(u8, len) else found.body, .{
            .status = @enumFromInt(found.status),
            .extra_headers = sent.items,
        });
    }
};

test "S3 store over HTTP" {
    const io = testing.io;
    var f: Fixture = undefined;
    f.service = .init(gpa, io, 1);
    var server: HttpServer = .{ .service = &f.service, .listener = undefined };
    server.listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    var listening = try io.concurrent(HttpServer.listen, .{&server});
    defer {
        listening.cancel(io);
        server.group.cancel(io);
        server.listener.deinit(io);
    }
    var http: transport_mod.HttpTransport = .init(gpa, io);
    defer http.deinit();
    var url: [40]u8 = undefined;
    try f.connect(io, http.transport(), try std.fmt.bufPrint(&url, "http://{f}", .{server.listener.socket.address}));
    defer f.deinit();

    try blob_store.testConformance(store_mod.store(&f.client));
    try store_mod.probe(store_mod.store(&f.client), 1);

    f.client.options.part_size = 100_000;
    const big = try gpa.alloc(u8, 1_234_567);
    defer gpa.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i *% 2654435761 >> 7);
    _ = try f.client.put("big", big, .absent);
    const object = try f.client.get(gpa, "big");
    defer gpa.free(object.bytes);
    try testing.expectEqualSlices(u8, big, object.bytes);

    // A service that hangs does not hold up the client.
    server.is_silent.store(true, .release);
    f.client.options.attempt_timeout = .fromMilliseconds(50);
    f.client.options.deadline = .fromMilliseconds(200);
    try testing.expectError(error.Unavailable, f.client.head("big"));
    server.is_silent.store(false, .release);
    f.client.options.attempt_timeout = .fromSeconds(10);
    try testing.expectEqual(big.len, (try f.client.head("big")).size);
}

test "nobody listens" {
    var http: transport_mod.HttpTransport = .init(gpa, testing.io);
    defer http.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const request: transport_mod.Request = .{ .method = .GET, .is_tls = false, .host = "127.0.0.1:1" };
    try testing.expectError(error.NotSent, http.transport().send(arena.allocator(), request));
}

// Runs only if `DIGRES_TEST_S3_URL` is set, with the bucket in `DIGRES_TEST_S3_BUCKET` and
// credentials in the usual variables. Works below a random prefix, which it empties at the end.
test "a real service" {
    const io = testing.io;
    var environ = try testing.environ.createMap(gpa);
    defer environ.deinit();
    const url = environ.get("DIGRES_TEST_S3_URL") orelse return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const region = environ.get("AWS_REGION") orelse "us-east-1";

    var http: transport_mod.HttpTransport = .init(gpa, io);
    defer http.deinit();
    var provider: Provider = .init(gpa, io, http.transport(), try Source.detect(arena, &environ, region));
    defer provider.deinit();
    var id: [8]u8 = undefined;
    io.random(&id);
    var client: Client = .{
        .io = io,
        .gpa = gpa,
        .transport = http.transport(),
        .endpoint = try .init(arena, .{
            .bucket = environ.get("DIGRES_TEST_S3_BUCKET") orelse "digres-test",
            .prefix = try std.fmt.allocPrint(arena, "test-{s}/", .{&std.fmt.bytesToHex(id, .lower)}),
            .region = region,
            .url = if (url.len > 0) url else null,
        }),
        .credentials = &provider,
    };
    errdefer {
        var buffer: [200]u8 = undefined;
        std.debug.print("last failure: {s}\n", .{client.lastFailure(&buffer)});
    }
    const store = store_mod.store(&client);
    try store_mod.probe(store, 1);
    try blob_store.testConformance(store);

    const big = try gpa.alloc(u8, 12 << 20);
    defer gpa.free(big);
    for (big, 0..) |*byte, i| byte.* = @truncate(i *% 2654435761 >> 7);
    client.options.part_size = 5 << 20;
    const etag = try client.put("big", big, .absent);
    try testing.expectError(error.PreconditionFailed, client.put("big", big, .absent));
    const object = try client.get(gpa, "big");
    defer gpa.free(object.bytes);
    try testing.expectEqualSlices(u8, big, object.bytes);
    try testing.expect(object.etag.eql(etag));

    const Writer = struct {
        fn run(c: *Client, next: *std.atomic.Value(u32), failures: *std.atomic.Value(u32)) void {
            while (true) {
                const number = next.fetchAdd(1, .monotonic);
                if (number >= 1100) return;
                var buffer: [16]u8 = undefined;
                const key = std.fmt.bufPrint(&buffer, "many/{d:0>5}", .{number}) catch unreachable;
                _ = c.put(key, "x", .absent) catch return failures.store(1, .monotonic);
            }
        }
    };
    var next: std.atomic.Value(u32) = .init(0);
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..8) |_| try group.concurrent(io, Writer.run, .{ &client, &next, &failures });
    try group.await(io);
    try testing.expectEqual(0, failures.load(.monotonic));

    const listed = try store.list(gpa, "many/");
    defer blob_store.BlobStore.freeList(gpa, listed);
    try testing.expectEqual(1100, listed.len);
    const all = try store.list(gpa, "");
    defer blob_store.BlobStore.freeList(gpa, all);
    const keys = try arena.alloc([]const u8, all.len);
    for (keys, all) |*key, entry| key.* = entry.key;
    try client.deleteMany(keys);
    try testing.expectEqual(0, (try store.list(gpa, "")).len);
}
