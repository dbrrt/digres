//! The requests to S3 that Digres needs, with retries.
//!
//! An answer can get lost after the service did its work. Every write therefore carries a random
//! id in the metadata of the object. When a repeated write is refused, the id tells whether the
//! first attempt was the one that got through.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store = @import("../blob_store.zig");
const BlobStore = blob_store.BlobStore;
const Condition = blob_store.Condition;
const Etag = blob_store.Etag;
const Error = blob_store.Error;
const Info = blob_store.Info;
const Listed = blob_store.Listed;
const Endpoint = @import("endpoint.zig").Endpoint;
const Provider = @import("credentials.zig").Provider;
const signing = @import("signing.zig");
const transport_mod = @import("transport.zig");
const Header = transport_mod.Header;
const Response = transport_mod.Response;
const xml = @import("xml.zig");

const write_id_header = "x-amz-meta-digres-write";
const WriteId = [32]u8;

pub const ServerSideEncryption = union(enum) {
    none,
    /// SSE-S3 (`x-amz-server-side-encryption: AES256`).
    aes256,
    /// SSE-KMS (`x-amz-server-side-encryption: aws:kms` and optional KMS key ID / ARN).
    aws_kms: struct {
        key_id: ?[]const u8 = null,
    },
    /// SSE-C (`AES256` with customer-provided 256-bit key).
    customer_key: [32]u8,
};

pub const Options = struct {
    /// How long one attempt may take, apart from the time to move the data.
    attempt_timeout: Io.Duration = .fromSeconds(10),
    /// After this time no new attempt starts.
    deadline: Io.Duration = .fromSeconds(60),
    first_delay: Io.Duration = .fromMilliseconds(50),
    max_delay: Io.Duration = .fromSeconds(5),
    /// The slowest network that still works.
    min_bytes_per_second: u64 = 1 << 20,
    /// Larger objects are sent in parts of this size. S3 wants at least 5 MiB.
    part_size: usize = 16 << 20,
    parallel_parts: usize = 4,
    /// Server-side encryption headers sent to S3.
    sse: ServerSideEncryption = .none,
};

/// Any number of threads can use it.
pub const Client = struct {
    io: Io,
    gpa: Allocator,
    transport: transport_mod.Transport,
    endpoint: Endpoint,
    credentials: *Provider,
    options: Options = .{},
    failure: Failure = .{},

    /// What the service said about the last request that it refused, for messages.
    const Failure = struct {
        mutex: Io.Mutex = .init,
        buffer: [200]u8 = undefined,
        len: usize = 0,
    };

    const max_parts = 10_000;
    const max_batch = 1000;

    const Call = struct {
        method: std.http.Method,
        key: ?[]const u8 = null,
        query: []const u8 = "",
        headers: []const Header = &.{},
        body: []const u8 = "",
        /// Size of the answer, if it is known to be large.
        expected_len: u64 = 0,
    };

    const Answer = struct {
        response: Response,
        /// An earlier attempt may have been carried out.
        is_repeated: bool,

        fn isOk(a: Answer) bool {
            return a.response.status >= 200 and a.response.status < 300;
        }
    };

    /// Copies what the service said about the last request that it refused.
    pub fn lastFailure(c: *Client, buffer: *[200]u8) []const u8 {
        c.failure.mutex.lockUncancelable(c.io);
        defer c.failure.mutex.unlock(c.io);
        @memcpy(buffer[0..c.failure.len], c.failure.buffer[0..c.failure.len]);
        return buffer[0..c.failure.len];
    }

    fn note(c: *Client, comptime format: []const u8, args: anytype) void {
        c.failure.mutex.lockUncancelable(c.io);
        defer c.failure.mutex.unlock(c.io);
        var w: Io.Writer = .fixed(&c.failure.buffer);
        w.print(format, args) catch {};
        c.failure.len = w.end;
    }

    /// The store interface has no error for this. Whoever asked to stop finds out at the next wait.
    fn canceled(c: *Client) Error {
        c.io.recancel();
        return error.Unavailable;
    }

    /// Repeats a request until there is an answer that is worth looking at.
    fn perform(c: *Client, arena: Allocator, call: Call) Error!Answer {
        const path = try c.endpoint.path(arena, call.key);
        const moved: u64 = @max(call.body.len, call.expected_len);
        const transfer: Io.Duration = .fromMilliseconds(@intCast(moved * 1000 / c.options.min_bytes_per_second));
        const timeout: Io.Duration = .fromNanoseconds(c.options.attempt_timeout.nanoseconds + transfer.nanoseconds);
        const end = Io.Clock.awake.now(c.io).addDuration(c.options.deadline);

        var delay = c.options.first_delay;
        var is_repeated = false;
        var was_rejected = false;
        while (true) {
            const credentials = c.credentials.get(arena) catch |err| return switch (err) {
                error.NoCredentials => {
                    c.note("no credentials found for S3", .{});
                    return error.AccessDenied;
                },
                error.Canceled => c.canceled(),
                error.OutOfMemory => error.OutOfMemory,
            };
            const request = try signing.sign(arena, .{
                .method = call.method,
                .is_tls = c.endpoint.is_tls,
                .host = c.endpoint.host,
                .path = path,
                .query = call.query,
                .headers = call.headers,
                .body = call.body,
                .timeout = timeout,
            }, credentials, .{ .region = c.endpoint.region }, @intCast(Io.Clock.real.now(c.io).toSeconds()));

            var wait = delay;
            if (c.transport.send(arena, request)) |response| {
                const code = try errorCode(arena, call.method, response);
                switch (judge(response.status, code)) {
                    .final => return .{ .response = response, .is_repeated = is_repeated },
                    .refused => wait.nanoseconds = @max(wait.nanoseconds, retryAfter(response).nanoseconds),
                    .failed => is_repeated = true,
                    .expired => {
                        if (was_rejected or !c.credentials.reject(credentials)) return .{ .response = response, .is_repeated = is_repeated };
                        was_rejected = true;
                        continue;
                    },
                }
                c.note("{t} {s}: status {d} {s}", .{ call.method, path, response.status, code orelse "" });
            } else |err| switch (err) {
                error.NotSent => c.note("could not connect to {s}", .{c.endpoint.host}),
                error.NoResponse => {
                    is_repeated = true;
                    c.note("no answer from {s}", .{c.endpoint.host});
                },
                error.Canceled => return c.canceled(),
                error.OutOfMemory => return error.OutOfMemory,
            }

            // Half of the delay is random, so that clients don't come back all at once.
            wait.nanoseconds = @divFloor(wait.nanoseconds, 2) + randomBelow(c.io, @divFloor(wait.nanoseconds, 2) + 1);
            if (Io.Clock.awake.now(c.io).addDuration(wait).nanoseconds >= end.nanoseconds) return error.Unavailable;
            c.io.sleep(wait, .awake) catch return c.canceled();
            delay.nanoseconds = @min(delay.nanoseconds * 2, c.options.max_delay.nanoseconds);
        }
    }

    const Verdict = enum {
        final,
        /// Nothing was done. Worth another attempt.
        refused,
        /// It is not known whether something was done.
        failed,
        /// New credentials may help.
        expired,
    };

    fn judge(status: u16, code: ?[]const u8) Verdict {
        if (code) |text| {
            for ([_][]const u8{ "ExpiredToken", "InvalidToken", "TokenRefreshRequired" }) |expired| {
                if (std.mem.eql(u8, text, expired)) return .expired;
            }
            if (std.mem.eql(u8, text, "RequestTimeout") or std.mem.eql(u8, text, "SlowDown")) return .refused;
            // Comes with status 200 when it happens late.
            if (std.mem.eql(u8, text, "InternalError")) return .failed;
        }
        return switch (status) {
            // Another write to the same key was under way.
            408, 409, 429, 503 => .refused,
            500, 502, 504 => .failed,
            // Answers to HEAD have no code.
            400, 403 => if (code == null) .expired else .final,
            else => .final,
        };
    }

    fn errorCode(arena: Allocator, method: std.http.Method, response: Response) Error!?[]const u8 {
        if (response.status < 300) {
            // Only slow operations find errors after they sent the status.
            const start = response.body[0..@min(response.body.len, 200)];
            if (method != .POST or std.mem.find(u8, start, "<Error>") == null) return null;
        }
        return xml.find(arena, response.body, "Code") catch |err| switch (err) {
            error.InvalidXml => null,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn retryAfter(response: Response) Io.Duration {
        const seconds = std.fmt.parseInt(u16, response.header("retry-after") orelse return .zero, 10) catch return .zero;
        return .fromSeconds(@min(seconds, 30));
    }

    /// The error for an answer that is final but not good.
    fn refusal(c: *Client, arena: Allocator, call: Call, response: Response) Error {
        const code = try errorCode(arena, call.method, response) orelse "";
        if (response.status == 404 and !std.mem.eql(u8, code, "NoSuchBucket")) return error.NotFound;
        const message = xml.find(arena, response.body, "Message") catch null;
        c.note("{t} {s}: status {d} {s} {s}", .{ call.method, call.key orelse "", response.status, code, message orelse "" });
        return if (response.status == 412) error.PreconditionFailed else error.AccessDenied;
    }

    /// Makes a request whose answer must be good.
    fn demand(c: *Client, arena: Allocator, call: Call) Error!Response {
        const answer = try c.perform(arena, call);
        return if (answer.isOk()) answer.response else c.refusal(arena, call, answer.response);
    }

    /// The service sent something that makes no sense.
    fn invalid(err: xml.Error) Error {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
    }

    fn element(arena: Allocator, document: []const u8, name: []const u8) Error![]const u8 {
        return (xml.find(arena, document, name) catch |err| return invalid(err)) orelse error.Unavailable;
    }

    fn etagOf(text: ?[]const u8) Error!Etag {
        return Etag.init(std.mem.trim(u8, text orelse return error.Unavailable, "\"")) catch error.Unavailable;
    }

    // Reads

    pub fn head(c: *Client, key: []const u8) Error!Info {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const response = try c.demand(a, .{
            .method = .HEAD,
            .key = key,
            .headers = try c.customerHeaders(a, &.{}),
        });
        return .{
            .size = std.fmt.parseInt(u64, response.header("content-length") orelse "", 10) catch return error.Unavailable,
            .etag = try etagOf(response.header("etag")),
        };
    }

    pub fn read(c: *Client, key: []const u8, offset: u64, buffer: []u8) Error!usize {
        if (buffer.len == 0) {
            _ = try c.head(key);
            return 0;
        }
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const range_hdr: Header = .{
            .name = "range",
            .value = try std.fmt.allocPrint(a, "bytes={d}-{d}", .{ offset, offset + buffer.len - 1 }),
        };
        const call: Call = .{
            .method = .GET,
            .key = key,
            .headers = try c.customerHeaders(a, &.{range_hdr}),
            .expected_len = buffer.len,
        };
        const answer = try c.perform(a, call);
        // The object ends before the offset.
        if (answer.response.status == 416) return 0;
        if (!answer.isOk()) return c.refusal(a, call, answer.response);
        if (answer.response.status != 206 or answer.response.body.len > buffer.len) return error.Unavailable;
        @memcpy(buffer[0..answer.response.body.len], answer.response.body);
        return answer.response.body.len;
    }

    pub fn get(c: *Client, gpa: Allocator, key: []const u8) Error!BlobStore.Object {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const response = try c.demand(a, .{
            .method = .GET,
            .key = key,
            .headers = try c.customerHeaders(a, &.{}),
            .expected_len = c.options.part_size,
        });
        return .{ .etag = try etagOf(response.header("etag")), .bytes = try gpa.dupe(u8, response.body) };
    }

    /// In no particular order.
    pub fn list(c: *Client, gpa: Allocator, prefix: []const u8) Error![]Listed {
        var found: std.ArrayList(Listed) = .empty;
        errdefer {
            for (found.items) |object| gpa.free(object.key);
            found.deinit(gpa);
        }
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        var token: []const u8 = "";
        while (true) {
            const a = arena.allocator();
            var query: std.ArrayList(u8) = .empty;
            if (token.len > 0) try query.print(a, "continuation-token={s}&", .{try signing.percentEncode(a, token, .query)});
            const full_prefix = try std.mem.concat(a, u8, &.{ c.endpoint.prefix, prefix });
            try query.print(a, "list-type=2&prefix={s}", .{try signing.percentEncode(a, full_prefix, .query)});
            const response = try c.demand(a, .{ .method = .GET, .query = query.items });

            var items = xml.iterate(response.body, "Contents");
            while (items.next() catch |err| return invalid(err)) |item| {
                const key = try element(a, item, "Key");
                if (!std.mem.startsWith(u8, key, c.endpoint.prefix)) return error.Unavailable;
                const size = std.fmt.parseInt(u64, try element(a, item, "Size"), 10) catch return error.Unavailable;
                try found.ensureUnusedCapacity(gpa, 1);
                found.appendAssumeCapacity(.{ .key = try gpa.dupe(u8, key[c.endpoint.prefix.len..]), .size = size });
            }
            if (!std.mem.eql(u8, try element(a, response.body, "IsTruncated"), "true")) break;
            const next = try c.gpa.dupe(u8, try element(a, response.body, "NextContinuationToken"));
            defer c.gpa.free(next);
            _ = arena.reset(.retain_capacity);
            token = try arena.allocator().dupe(u8, next);
            if (token.len == 0) return error.Unavailable;
        }
        return found.toOwnedSlice(gpa);
    }

    // Writes

    /// Without a condition, the key must not be written by others at the same time: an attempt that
    /// seemed lost could still arrive later and replace what they wrote.
    pub fn put(c: *Client, key: []const u8, bytes: []const u8, condition: Condition) Error!Etag {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var id: WriteId = undefined;
        c.newWriteId(&id);
        if (bytes.len > c.options.part_size) return c.putParts(a, key, bytes, condition, &id);

        const call: Call = .{
            .method = .PUT,
            .key = key,
            .headers = try c.writeHeaders(a, condition, &id, true),
            .body = bytes,
        };
        const answer = try c.perform(a, call);
        if (answer.isOk()) return etagOf(answer.response.header("etag"));
        return c.settle(a, call, answer, condition, &id);
    }

    fn newWriteId(c: *Client, id: *WriteId) void {
        var bytes: [16]u8 = undefined;
        c.io.random(&bytes);
        id.* = std.fmt.bytesToHex(bytes, .lower);
    }

    fn appendCustomerKeyHeaders(arena: Allocator, headers: *std.ArrayList(Header), key: *const [32]u8) Allocator.Error!void {
        const key_b64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(32));
        _ = std.base64.standard.Encoder.encode(key_b64, key);

        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(key, &digest, .{});
        const md5_b64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(16));
        _ = std.base64.standard.Encoder.encode(md5_b64, &digest);

        try headers.append(arena, .{ .name = "x-amz-server-side-encryption-customer-algorithm", .value = "AES256" });
        try headers.append(arena, .{ .name = "x-amz-server-side-encryption-customer-key", .value = key_b64 });
        try headers.append(arena, .{ .name = "x-amz-server-side-encryption-customer-key-md5", .value = md5_b64 });
    }

    fn customerHeaders(c: *const Client, arena: Allocator, extra: []const Header) Allocator.Error![]const Header {
        if (c.options.sse != .customer_key) return extra;
        var headers: std.ArrayList(Header) = .empty;
        try headers.appendSlice(arena, extra);
        try appendCustomerKeyHeaders(arena, &headers, &c.options.sse.customer_key);
        return headers.items;
    }

    fn writeHeaders(c: *const Client, arena: Allocator, condition: Condition, id: ?*const WriteId, include_sse: bool) Allocator.Error![]const Header {
        var headers: std.ArrayList(Header) = .empty;
        if (id) |text| try headers.append(arena, .{ .name = write_id_header, .value = text });
        switch (condition) {
            .none => {},
            .absent => try headers.append(arena, .{ .name = "if-none-match", .value = "*" }),
            .matches => |etag| try headers.append(arena, .{
                .name = "if-match",
                .value = try std.fmt.allocPrint(arena, "\"{s}\"", .{etag.slice()}),
            }),
        }
        if (include_sse) {
            switch (c.options.sse) {
                .none => {},
                .aes256 => try headers.append(arena, .{
                    .name = "x-amz-server-side-encryption",
                    .value = "AES256",
                }),
                .aws_kms => |kms| {
                    try headers.append(arena, .{
                        .name = "x-amz-server-side-encryption",
                        .value = "aws:kms",
                    });
                    if (kms.key_id) |kid| {
                        if (kid.len > 0) {
                            try headers.append(arena, .{
                                .name = "x-amz-server-side-encryption-aws-kms-key-id",
                                .value = kid,
                            });
                        }
                    }
                },
                .customer_key => |*key| try appendCustomerKeyHeaders(arena, &headers, key),
            }
        }
        return headers.items;
    }

    /// Finds out what happened to a write that was refused in the end.
    fn settle(c: *Client, arena: Allocator, call: Call, answer: Answer, condition: Condition, id: *const WriteId) Error!Etag {
        var err = c.refusal(arena, call, answer.response);
        // There is no object to match, or the upload of the parts is gone.
        if (err == error.NotFound) err = if (condition == .matches) error.PreconditionFailed else error.Unavailable;
        if (!answer.is_repeated) return err;

        // An earlier attempt may be what made this one fail.
        const found = try c.perform(arena, .{
            .method = .HEAD,
            .key = call.key,
            .headers = try c.customerHeaders(arena, &.{}),
        });
        if (found.isOk()) if (found.response.header(write_id_header)) |found_id| {
            if (std.mem.eql(u8, found_id, id)) return etagOf(found.response.header("etag"));
        };
        // Or the earlier attempt got through and somebody else replaced the object since.
        return error.Unavailable;
    }

    pub fn delete(c: *Client, key: []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = c.demand(arena.allocator(), .{ .method = .DELETE, .key = key }) catch |err| if (err != error.NotFound) return err;
    }

    /// Deletes any number of objects, some of which may not exist. After an error, some of them
    /// may be left.
    pub fn deleteMany(c: *Client, keys: []const []const u8) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        var batches = std.mem.window([]const u8, keys, max_batch, max_batch);
        while (batches.next()) |batch| {
            if (batch.len == 0) return;
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            var body: std.ArrayList(u8) = .empty;
            try body.appendSlice(a, "<Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>");
            for (batch) |key| {
                try body.appendSlice(a, "<Object><Key>");
                try xml.appendEncoded(a, &body, c.endpoint.prefix);
                try xml.appendEncoded(a, &body, key);
                try body.appendSlice(a, "</Key></Object>");
            }
            try body.appendSlice(a, "</Delete>");

            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(body.items, &digest, .{});
            var encoded: [24]u8 = undefined;
            const call: Call = .{
                .method = .POST,
                .query = "delete",
                .headers = &.{.{ .name = "content-md5", .value = std.base64.standard.Encoder.encode(&encoded, &digest) }},
                .body = body.items,
            };
            const response = try c.demand(a, call);
            if (xml.find(a, response.body, "Code") catch |err| return invalid(err)) |code| {
                c.note("could not delete an object: {s}", .{code});
                return if (std.mem.eql(u8, code, "AccessDenied")) error.AccessDenied else error.Unavailable;
            }
        }
    }

    // Large objects

    const Upload = struct {
        client: *Client,
        key: []const u8,
        /// Encoded for a query.
        id: []const u8,
        bytes: []const u8,
        part_size: usize,
        etags: []Etag,
        next: std.atomic.Value(usize) = .init(0),
        mutex: Io.Mutex = .init,
        failure: ?Error = null,

        fn work(u: *Upload) void {
            while (true) {
                const part = u.next.fetchAdd(1, .monotonic);
                if (part >= u.etags.len) return;
                u.etags[part] = u.send(part) catch |err| {
                    u.mutex.lockUncancelable(u.client.io);
                    defer u.mutex.unlock(u.client.io);
                    u.failure = u.failure orelse err;
                    // The other workers stop after the part that they are at.
                    u.next.store(u.etags.len, .monotonic);
                    return;
                };
            }
        }

        fn send(u: *Upload, part: usize) Error!Etag {
            var arena: std.heap.ArenaAllocator = .init(u.client.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const start = part * u.part_size;
            const response = try u.client.demand(a, .{
                .method = .PUT,
                .key = u.key,
                .query = try std.fmt.allocPrint(a, "partNumber={d}&uploadId={s}", .{ part + 1, u.id }),
                .headers = try u.client.customerHeaders(a, &.{}),
                .body = u.bytes[start..@min(start + u.part_size, u.bytes.len)],
            });
            return etagOf(response.header("etag"));
        }
    };

    fn putParts(c: *Client, arena: Allocator, key: []const u8, bytes: []const u8, condition: Condition, id: *const WriteId) Error!Etag {
        // If the answer to this one is lost, an upload without parts stays behind, which costs nothing.
        const started = try c.demand(arena, .{
            .method = .POST,
            .key = key,
            .query = "uploads",
            .headers = try c.writeHeaders(arena, .none, id, true),
        });
        const part_size = @max(c.options.part_size, std.math.divCeil(usize, bytes.len, max_parts) catch unreachable);
        var upload: Upload = .{
            .client = c,
            .key = key,
            .id = try signing.percentEncode(arena, try element(arena, started.body, "UploadId"), .query),
            .bytes = bytes,
            .part_size = part_size,
            .etags = undefined,
        };
        errdefer c.abortUpload(arena, upload);
        upload.etags = try arena.alloc(Etag, std.math.divCeil(usize, bytes.len, part_size) catch unreachable);

        var group: Io.Group = .init;
        for (0..@min(c.options.parallel_parts, upload.etags.len)) |_| group.async(c.io, Upload.work, .{&upload});
        group.await(c.io) catch {
            group.cancel(c.io);
            return c.canceled();
        };
        if (upload.failure) |err| return err;

        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(arena, "<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">");
        for (upload.etags, 1..) |etag, number| {
            try body.print(arena, "<Part><PartNumber>{d}</PartNumber><ETag>\"{s}\"</ETag></Part>", .{ number, etag.slice() });
        }
        try body.appendSlice(arena, "</CompleteMultipartUpload>");
        const call: Call = .{
            .method = .POST,
            .key = key,
            .query = try std.fmt.allocPrint(arena, "uploadId={s}", .{upload.id}),
            .headers = try c.writeHeaders(arena, condition, null, false),
            .body = body.items,
        };
        const answer = try c.perform(arena, call);
        if (answer.isOk() and try errorCode(arena, call.method, answer.response) == null) {
            return etagOf(try element(arena, answer.response.body, "ETag"));
        }
        return c.settle(arena, call, answer, condition, id);
    }

    fn abortUpload(c: *Client, arena: Allocator, upload: Upload) void {
        // Also when this task is asked to stop, or the parts would stay and cost money.
        const protection = c.io.swapCancelProtection(.blocked);
        defer _ = c.io.swapCancelProtection(protection);
        const query = std.fmt.allocPrint(arena, "uploadId={s}", .{upload.id}) catch return;
        _ = c.demand(arena, .{ .method = .DELETE, .key = upload.key, .query = query }) catch {};
    }
};

fn randomBelow(io: Io, limit: i96) i96 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return @intCast(@mod(std.mem.readInt(u64, &bytes, .little), @as(u64, @intCast(limit))));
}
