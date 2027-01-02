//! An S3 service inside the process, for tests. It checks signatures, and on request it loses,
//! delays and refuses requests, all following from one seed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const signing = @import("signing.zig");
const transport_mod = @import("transport.zig");
const Header = transport_mod.Header;
const Request = transport_mod.Request;
const Response = transport_mod.Response;
const xml = @import("xml.zig");

/// Chances, out of 1000, for each request.
pub const Faults = struct {
    not_sent: u16 = 0,
    /// The request is lost on the way.
    lost_request: u16 = 0,
    /// The request is lost for its sender, but carried out some time later.
    late_request: u16 = 0,
    /// The request is carried out, and the answer is lost.
    lost_response: u16 = 0,
    throttled: u16 = 0,
    /// Status 500, half of the time after the request was carried out.
    internal_error: u16 = 0,
    /// Delays of up to a second.
    slow: u16 = 0,
};

pub const FakeS3 = struct {
    gpa: Allocator,
    io: Io,
    prng: std.Random.DefaultPrng,
    mutex: Io.Mutex = .init,
    faults: Faults = .{},
    /// Without this, it ignores `if-match` and `if-none-match`, as some services do.
    honors_conditions: bool = true,
    /// How many keys a listing has at most.
    page_size: usize = 1000,
    /// Parts except the last one must be this large.
    min_part_size: usize = 1,
    /// Refuses this part of every upload.
    broken_part: ?u32 = null,
    /// When true, rejects writes that do not specify server-side encryption (simulating a bucket policy).
    require_sse: bool = false,
    credentials: signing.Credentials = .{ .access_key = "key", .secret_key = "secret" },
    objects: std.StringArrayHashMapUnmanaged(Object) = .empty,
    uploads: std.AutoArrayHashMapUnmanaged(u64, Upload) = .empty,
    late: std.ArrayList(Late) = .empty,
    next_upload: u64 = 1,
    request_count: usize = 0,

    pub const bucket = "test-bucket";
    pub const host = "s3.test";

    pub const SseMeta = struct {
        algorithm: []const u8 = "",
        kms_key_id: []const u8 = "",
        customer_key_md5: []const u8 = "",
    };

    pub const Object = struct {
        bytes: []const u8,
        etag: []const u8,
        write_id: []const u8,
        sse: SseMeta = .{},
    };
    const Upload = struct {
        key: []const u8,
        write_id: []const u8,
        sse: SseMeta = .{},
        parts: std.AutoArrayHashMapUnmanaged(u32, []const u8) = .empty,
    };
    const Late = struct { arena: std.heap.ArenaAllocator, request: Request };

    pub fn init(gpa: Allocator, io: Io, seed: u64) FakeS3 {
        return .{ .gpa = gpa, .io = io, .prng = .init(seed) };
    }

    pub fn deinit(s: *FakeS3) void {
        for (s.objects.keys(), s.objects.values()) |key, object| {
            s.gpa.free(key);
            s.freeObject(object);
        }
        s.objects.deinit(s.gpa);
        while (s.uploads.count() > 0) s.removeUpload(s.uploads.keys()[0]);
        s.uploads.deinit(s.gpa);
        for (s.late.items) |*late| late.arena.deinit();
        s.late.deinit(s.gpa);
    }

    fn freeSseMeta(s: *FakeS3, meta: SseMeta) void {
        if (meta.algorithm.len > 0) s.gpa.free(meta.algorithm);
        if (meta.kms_key_id.len > 0) s.gpa.free(meta.kms_key_id);
        if (meta.customer_key_md5.len > 0) s.gpa.free(meta.customer_key_md5);
    }

    fn dupeSseMeta(s: *FakeS3, meta: SseMeta) Allocator.Error!SseMeta {
        const alg = if (meta.algorithm.len > 0) try s.gpa.dupe(u8, meta.algorithm) else "";
        errdefer if (alg.len > 0) s.gpa.free(alg);
        const kms = if (meta.kms_key_id.len > 0) try s.gpa.dupe(u8, meta.kms_key_id) else "";
        errdefer if (kms.len > 0) s.gpa.free(kms);
        const md5 = if (meta.customer_key_md5.len > 0) try s.gpa.dupe(u8, meta.customer_key_md5) else "";
        return .{ .algorithm = alg, .kms_key_id = kms, .customer_key_md5 = md5 };
    }

    fn freeObject(s: *FakeS3, object: Object) void {
        s.gpa.free(object.bytes);
        s.gpa.free(object.etag);
        s.gpa.free(object.write_id);
        s.freeSseMeta(object.sse);
    }

    fn removeUpload(s: *FakeS3, id: u64) void {
        var upload = s.uploads.fetchSwapRemove(id).?.value;
        s.gpa.free(upload.key);
        s.gpa.free(upload.write_id);
        s.freeSseMeta(upload.sse);
        for (upload.parts.values()) |part| s.gpa.free(part);
        upload.parts.deinit(s.gpa);
    }

    pub fn transport(s: *FakeS3) transport_mod.Transport {
        return .{ .ptr = s, .sendFn = send };
    }

    fn send(ctx: *anyopaque, arena: Allocator, request: Request) transport_mod.Error!Response {
        const s: *FakeS3 = @ptrCast(@alignCast(ctx));
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (s.happens(s.faults.not_sent)) return error.NotSent;
        if (s.happens(s.faults.slow)) {
            const delay: Io.Duration = .fromMilliseconds(s.prng.random().uintLessThan(u16, 1000));
            s.io.sleep(delay, .awake) catch return error.Canceled;
            if (delay.nanoseconds > request.timeout.nanoseconds) return error.NoResponse;
        }
        while (s.late.items.len > 0 and s.prng.random().boolean()) {
            var late = s.late.orderedRemove(0);
            defer late.arena.deinit();
            _ = try s.handle(late.arena.allocator(), late.request);
        }
        if (s.happens(s.faults.lost_request)) return s.noResponse(request);
        if (s.happens(s.faults.late_request)) {
            try s.keepForLater(request);
            return s.noResponse(request);
        }
        if (s.happens(s.faults.throttled)) return fail(arena, 503, "SlowDown");
        if (s.happens(s.faults.internal_error)) {
            if (s.prng.random().boolean()) _ = try s.handle(arena, request);
            return fail(arena, 500, "InternalError");
        }
        const response = try s.handle(arena, request);
        if (s.happens(s.faults.lost_response)) return s.noResponse(request);
        return response;
    }

    fn happens(s: *FakeS3, chance: u16) bool {
        return chance > 0 and s.prng.random().uintLessThan(u16, 1000) < chance;
    }

    /// Sometimes the connection breaks, and sometimes the client waits in vain.
    fn noResponse(s: *FakeS3, request: Request) transport_mod.Error {
        if (s.prng.random().boolean()) s.io.sleep(request.timeout, .awake) catch return error.Canceled;
        return error.NoResponse;
    }

    fn keepForLater(s: *FakeS3, request: Request) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var copy = request;
        copy.host = try a.dupe(u8, request.host);
        copy.path = try a.dupe(u8, request.path);
        copy.query = try a.dupe(u8, request.query);
        copy.body = try a.dupe(u8, request.body);
        const headers = try a.alloc(Header, request.headers.len);
        for (headers, request.headers) |*to, from| to.* = .{ .name = try a.dupe(u8, from.name), .value = try a.dupe(u8, from.value) };
        copy.headers = headers;
        try s.late.append(s.gpa, .{ .arena = arena, .request = copy });
    }

    // The service

    fn fail(arena: Allocator, status: u16, code: []const u8) Allocator.Error!Response {
        return .{
            .status = status,
            .body = try std.fmt.allocPrint(arena, "<?xml version=\"1.0\"?>\n<Error><Code>{s}</Code><Message>as asked</Message></Error>", .{code}),
        };
    }

    fn header(request: Request, name: []const u8) ?[]const u8 {
        for (request.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    fn parameter(arena: Allocator, request: Request, name: []const u8) Allocator.Error!?[]const u8 {
        var it = std.mem.splitScalar(u8, request.query, '&');
        while (it.next()) |part| {
            const equals = std.mem.findScalar(u8, part, '=') orelse part.len;
            if (!std.mem.eql(u8, part[0..equals], name)) continue;
            return std.Uri.percentDecodeInPlace(try arena.dupe(u8, part[@min(equals + 1, part.len)..]));
        }
        return null;
    }

    /// Does what the request asks for, without faults.
    pub fn handle(s: *FakeS3, arena: Allocator, request: Request) Allocator.Error!Response {
        s.request_count += 1;
        if (try s.checkSignature(arena, request)) |code| return fail(arena, if (std.mem.eql(u8, code, "ExpiredToken")) 400 else 403, code);

        const path = std.Uri.percentDecodeInPlace(try arena.dupe(u8, request.path));
        if (!std.mem.startsWith(u8, path, "/" ++ bucket)) return fail(arena, 404, "NoSuchBucket");
        const key = std.mem.trimStart(u8, path[1 + bucket.len ..], "/");
        if (key.len == 0) return switch (request.method) {
            .GET => s.list(arena, request),
            .POST => s.deleteMany(arena, request),
            else => fail(arena, 405, "MethodNotAllowed"),
        };
        if (try parameter(arena, request, "uploads") != null) return s.startUpload(arena, key, request);
        if (try parameter(arena, request, "uploadId")) |id| return s.changeUpload(arena, key, id, request);
        switch (request.method) {
            .GET, .HEAD => return s.get(arena, key, request),
            .PUT => {
                if (s.refuses(key, request)) |refusal| return fail(arena, refusal[0], refusal[1]);
                const sse_meta = s.parseWriteSse(request) catch |err| switch (err) {
                    error.AccessDenied => return fail(arena, 403, "AccessDenied"),
                    error.InvalidSse => return fail(arena, 400, "InvalidArgument"),
                };
                var digest: [16]u8 = undefined;
                std.crypto.hash.Md5.hash(request.body, &digest, .{});
                const etag = try s.putObject(arena, key, request.body, &std.fmt.bytesToHex(digest, .lower), header(request, "x-amz-meta-digres-write") orelse "", sse_meta);
                var resp_headers: std.ArrayList(Header) = .empty;
                try resp_headers.append(arena, .{ .name = "ETag", .value = etag });
                try appendSseResponseHeaders(arena, &resp_headers, sse_meta);
                return .{ .status = 200, .headers = resp_headers.items };
            },
            .DELETE => {
                s.deleteObject(key);
                return .{ .status = 204 };
            },
            else => return fail(arena, 405, "MethodNotAllowed"),
        }
    }

    fn headersOf(arena: Allocator, headers: []const Header) Allocator.Error![]const Header {
        return arena.dupe(Header, headers);
    }

    fn checkSignature(s: *FakeS3, arena: Allocator, request: Request) Allocator.Error!?[]const u8 {
        const found = header(request, "authorization") orelse return "AccessDenied";
        const time = header(request, "x-amz-date") orelse return "AccessDenied";
        const body_hash = header(request, "x-amz-content-sha256") orelse return "AccessDenied";
        if (time.len != 16) return "AccessDenied";
        if (!std.mem.eql(u8, header(request, "x-amz-security-token") orelse "", s.credentials.session_token orelse "")) return "ExpiredToken";
        if (!std.mem.eql(u8, body_hash, &signing.hexHash(request.body))) return "XAmzContentSHA256Mismatch";

        // HTTP adds headers that are not signed.
        const start = (std.mem.find(u8, found, "SignedHeaders=") orelse return "AccessDenied") + "SignedHeaders=".len;
        const end = std.mem.findScalarPos(u8, found, start, ',') orelse return "AccessDenied";
        var headers: std.ArrayList(Header) = .empty;
        var names = std.mem.splitScalar(u8, found[start..end], ';');
        while (names.next()) |name| if (!std.mem.eql(u8, name, "host")) {
            try headers.append(arena, .{ .name = name, .value = header(request, name) orelse return "AccessDenied" });
        };
        const expected = try signing.authorization(arena, request, headers.items, s.credentials, .{ .region = "us-east-1" }, time, body_hash);
        return if (std.mem.eql(u8, found, expected)) null else "SignatureDoesNotMatch";
    }

    fn refuses(s: *FakeS3, key: []const u8, request: Request) ?struct { u16, []const u8 } {
        if (!s.honors_conditions) return null;
        const object = s.objects.get(key);
        if (header(request, "if-none-match") != null and object != null) return .{ 412, "PreconditionFailed" };
        if (header(request, "if-match")) |etag| {
            const found = object orelse return .{ 404, "NoSuchKey" };
            if (!std.mem.eql(u8, std.mem.trim(u8, etag, "\""), found.etag)) return .{ 412, "PreconditionFailed" };
        }
        return null;
    }

    fn parseCustomerKeyMd5(request: Request) error{InvalidSse}!?[]const u8 {
        const alg = header(request, "x-amz-server-side-encryption-customer-algorithm");
        const key_b64 = header(request, "x-amz-server-side-encryption-customer-key");
        const md5_b64 = header(request, "x-amz-server-side-encryption-customer-key-md5");
        if (alg == null and key_b64 == null and md5_b64 == null) return null;
        if (alg == null or key_b64 == null or md5_b64 == null) return error.InvalidSse;
        if (!std.mem.eql(u8, alg.?, "AES256")) return error.InvalidSse;

        var raw_key: [32]u8 = undefined;
        if ((std.base64.standard.Decoder.calcSizeForSlice(key_b64.?) catch return error.InvalidSse) != 32) return error.InvalidSse;
        std.base64.standard.Decoder.decode(&raw_key, key_b64.?) catch return error.InvalidSse;

        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(&raw_key, &digest, .{});
        var expected_md5_b64: [24]u8 = undefined;
        const expected = std.base64.standard.Encoder.encode(&expected_md5_b64, &digest);
        if (!std.mem.eql(u8, md5_b64.?, expected)) return error.InvalidSse;
        return md5_b64.?;
    }

    fn parseWriteSse(s: *const FakeS3, request: Request) error{ AccessDenied, InvalidSse }!SseMeta {
        const sse_hdr = header(request, "x-amz-server-side-encryption");
        const kms_hdr = header(request, "x-amz-server-side-encryption-aws-kms-key-id");
        const cust_md5 = try parseCustomerKeyMd5(request);

        if (cust_md5) |md5| {
            if (sse_hdr != null or kms_hdr != null) return error.InvalidSse;
            return .{ .algorithm = "SSE-C", .customer_key_md5 = md5 };
        }
        if (sse_hdr) |alg| {
            if (std.mem.eql(u8, alg, "AES256")) {
                if (kms_hdr != null) return error.InvalidSse;
                return .{ .algorithm = "AES256" };
            }
            if (std.mem.eql(u8, alg, "aws:kms")) {
                return .{ .algorithm = "aws:kms", .kms_key_id = kms_hdr orelse "default-kms-key" };
            }
            return error.InvalidSse;
        }
        if (kms_hdr != null) return error.InvalidSse;
        if (s.require_sse) return error.AccessDenied;
        return .{};
    }

    fn appendSseResponseHeaders(arena: Allocator, headers: *std.ArrayList(Header), sse: SseMeta) Allocator.Error!void {
        if (std.mem.eql(u8, sse.algorithm, "AES256")) {
            try headers.append(arena, .{ .name = "x-amz-server-side-encryption", .value = "AES256" });
        } else if (std.mem.eql(u8, sse.algorithm, "aws:kms")) {
            try headers.append(arena, .{ .name = "x-amz-server-side-encryption", .value = "aws:kms" });
            if (sse.kms_key_id.len > 0) {
                try headers.append(arena, .{
                    .name = "x-amz-server-side-encryption-aws-kms-key-id",
                    .value = try arena.dupe(u8, sse.kms_key_id),
                });
            }
        } else if (std.mem.eql(u8, sse.algorithm, "SSE-C")) {
            try headers.append(arena, .{ .name = "x-amz-server-side-encryption-customer-algorithm", .value = "AES256" });
            try headers.append(arena, .{
                .name = "x-amz-server-side-encryption-customer-key-MD5",
                .value = try arena.dupe(u8, sse.customer_key_md5),
            });
        }
    }

    /// Returns the etag in quotes.
    fn putObject(s: *FakeS3, arena: Allocator, key: []const u8, bytes: []const u8, etag: []const u8, write_id: []const u8, sse: SseMeta) Allocator.Error![]const u8 {
        const sse_copy = try s.dupeSseMeta(sse);
        errdefer s.freeSseMeta(sse_copy);
        const bytes_copy = try s.gpa.dupe(u8, bytes);
        errdefer s.gpa.free(bytes_copy);
        const etag_copy = try s.gpa.dupe(u8, etag);
        errdefer s.gpa.free(etag_copy);
        const wid_copy = try s.gpa.dupe(u8, write_id);
        errdefer s.gpa.free(wid_copy);
        const copy: Object = .{
            .bytes = bytes_copy,
            .etag = etag_copy,
            .write_id = wid_copy,
            .sse = sse_copy,
        };
        const entry = try s.objects.getOrPut(s.gpa, key);
        if (entry.found_existing) s.freeObject(entry.value_ptr.*) else entry.key_ptr.* = try s.gpa.dupe(u8, key);
        entry.value_ptr.* = copy;
        return std.fmt.allocPrint(arena, "\"{s}\"", .{etag});
    }

    fn deleteObject(s: *FakeS3, key: []const u8) void {
        const removed = s.objects.fetchSwapRemove(key) orelse return;
        s.gpa.free(removed.key);
        s.freeObject(removed.value);
    }

    fn get(s: *FakeS3, arena: Allocator, key: []const u8, request: Request) Allocator.Error!Response {
        const object = s.objects.get(key) orelse return if (request.method == .HEAD) .{ .status = 404 } else fail(arena, 404, "NoSuchKey");
        const cust_md5 = parseCustomerKeyMd5(request) catch {
            return if (request.method == .HEAD) .{ .status = 400 } else fail(arena, 400, "InvalidArgument");
        };
        if (object.sse.customer_key_md5.len > 0) {
            const provided = cust_md5 orelse return if (request.method == .HEAD) .{ .status = 400 } else fail(arena, 400, "InvalidRequest");
            if (!std.mem.eql(u8, provided, object.sse.customer_key_md5)) {
                return if (request.method == .HEAD) .{ .status = 403 } else fail(arena, 403, "AccessDenied");
            }
        } else if (cust_md5 != null) {
            return if (request.method == .HEAD) .{ .status = 400 } else fail(arena, 400, "InvalidRequest");
        }
        var bytes = object.bytes;
        var status: u16 = 200;
        if (header(request, "range")) |range| {
            var numbers = std.mem.splitScalar(u8, range["bytes=".len..], '-');
            const first = std.fmt.parseInt(usize, numbers.next().?, 10) catch return fail(arena, 400, "InvalidArgument");
            const last = std.fmt.parseInt(usize, numbers.next().?, 10) catch return fail(arena, 400, "InvalidArgument");
            if (first >= bytes.len) return fail(arena, 416, "InvalidRange");
            bytes = bytes[first..@min(last + 1, bytes.len)];
            status = 206;
        }
        var resp_headers: std.ArrayList(Header) = .empty;
        try resp_headers.append(arena, .{ .name = "ETag", .value = try std.fmt.allocPrint(arena, "\"{s}\"", .{object.etag}) });
        try resp_headers.append(arena, .{ .name = "Content-Length", .value = try std.fmt.allocPrint(arena, "{d}", .{bytes.len}) });
        try resp_headers.append(arena, .{ .name = "x-amz-meta-digres-write", .value = try arena.dupe(u8, object.write_id) });
        try appendSseResponseHeaders(arena, &resp_headers, object.sse);
        return .{
            .status = status,
            .headers = resp_headers.items,
            .body = if (request.method == .HEAD) &.{} else try arena.dupe(u8, bytes),
        };
    }

    fn list(s: *FakeS3, arena: Allocator, request: Request) Allocator.Error!Response {
        const prefix = try parameter(arena, request, "prefix") orelse "";
        const after = try parameter(arena, request, "continuation-token") orelse "";
        var keys: std.ArrayList([]const u8) = .empty;
        for (s.objects.keys()) |key| {
            if (std.mem.startsWith(u8, key, prefix) and std.mem.lessThan(u8, after, key)) try keys.append(arena, key);
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        const is_truncated = keys.items.len > s.page_size;
        const page = keys.items[0..@min(keys.items.len, s.page_size)];
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "<?xml version=\"1.0\"?>\n<ListBucketResult><IsTruncated>{}</IsTruncated>", .{is_truncated});
        for (page) |key| {
            try out.appendSlice(arena, "<Contents><Key>");
            try xml.appendEncoded(arena, &out, key);
            try out.print(arena, "</Key><Size>{d}</Size></Contents>", .{s.objects.get(key).?.bytes.len});
        }
        if (is_truncated) {
            try out.appendSlice(arena, "<NextContinuationToken>");
            try xml.appendEncoded(arena, &out, page[page.len - 1]);
            try out.appendSlice(arena, "</NextContinuationToken>");
        }
        try out.appendSlice(arena, "</ListBucketResult>");
        return .{ .status = 200, .body = out.items };
    }

    fn deleteMany(s: *FakeS3, arena: Allocator, request: Request) Allocator.Error!Response {
        if (header(request, "content-md5") == null) return fail(arena, 400, "InvalidRequest");
        var keys = xml.iterate(request.body, "Key");
        var count: usize = 0;
        while (keys.next() catch return fail(arena, 400, "MalformedXML")) |key| {
            s.deleteObject(xml.decode(arena, key) catch return fail(arena, 400, "MalformedXML"));
            count += 1;
        }
        if (count == 0 or count > 1000) return fail(arena, 400, "MalformedXML");
        return .{ .status = 200, .body = try arena.dupe(u8, "<DeleteResult></DeleteResult>") };
    }

    fn startUpload(s: *FakeS3, arena: Allocator, key: []const u8, request: Request) Allocator.Error!Response {
        const sse_meta = s.parseWriteSse(request) catch |err| switch (err) {
            error.AccessDenied => return fail(arena, 403, "AccessDenied"),
            error.InvalidSse => return fail(arena, 400, "InvalidArgument"),
        };
        const sse_copy = try s.dupeSseMeta(sse_meta);
        errdefer s.freeSseMeta(sse_copy);
        const key_copy = try s.gpa.dupe(u8, key);
        errdefer s.gpa.free(key_copy);
        const wid_copy = try s.gpa.dupe(u8, header(request, "x-amz-meta-digres-write") orelse "");
        errdefer s.gpa.free(wid_copy);

        const id = s.next_upload;
        s.next_upload += 1;
        try s.uploads.put(s.gpa, id, .{
            .key = key_copy,
            .write_id = wid_copy,
            .sse = sse_copy,
        });
        var resp_headers: std.ArrayList(Header) = .empty;
        try appendSseResponseHeaders(arena, &resp_headers, sse_meta);
        // Real ids have characters that must be encoded.
        return .{
            .status = 200,
            .headers = resp_headers.items,
            .body = try std.fmt.allocPrint(arena, "<R><UploadId>{d}+/=</UploadId></R>", .{id}),
        };
    }

    fn changeUpload(s: *FakeS3, arena: Allocator, key: []const u8, id_text: []const u8, request: Request) Allocator.Error!Response {
        const id = if (std.mem.cutSuffix(u8, id_text, "+/=")) |digits| std.fmt.parseInt(u64, digits, 10) catch 0 else 0;
        const upload = s.uploads.getPtr(id) orelse return fail(arena, 404, "NoSuchUpload");
        if (!std.mem.eql(u8, upload.key, key)) return fail(arena, 404, "NoSuchUpload");
        switch (request.method) {
            .PUT => {
                if (header(request, "x-amz-server-side-encryption") != null) return fail(arena, 400, "InvalidArgument");
                const cust_md5 = parseCustomerKeyMd5(request) catch return fail(arena, 400, "InvalidArgument");
                if (upload.sse.customer_key_md5.len > 0) {
                    const provided = cust_md5 orelse return fail(arena, 400, "InvalidRequest");
                    if (!std.mem.eql(u8, provided, upload.sse.customer_key_md5)) return fail(arena, 403, "AccessDenied");
                } else if (cust_md5 != null) {
                    return fail(arena, 400, "InvalidRequest");
                }
                const number = std.fmt.parseInt(u32, try parameter(arena, request, "partNumber") orelse "", 10) catch 0;
                if (number == s.broken_part) return fail(arena, 403, "AccessDenied");
                if (number == 0 or number > 10_000) return fail(arena, 400, "InvalidArgument");
                const entry = try upload.parts.getOrPut(s.gpa, number);
                if (entry.found_existing) s.gpa.free(entry.value_ptr.*);
                entry.value_ptr.* = try s.gpa.dupe(u8, request.body);
                return .{ .status = 200, .headers = try headersOf(arena, &.{.{ .name = "ETag", .value = try partEtag(arena, request.body) }}) };
            },
            .DELETE => {
                s.removeUpload(id);
                return .{ .status = 204 };
            },
            .POST => {
                if (s.refuses(key, request)) |refusal| return fail(arena, refusal[0], refusal[1]);
                var bytes: std.ArrayList(u8) = .empty;
                var md5: std.crypto.hash.Md5 = .init(.{});
                var parts = xml.iterate(request.body, "Part");
                var count: u32 = 0;
                while (parts.next() catch return fail(arena, 400, "MalformedXML")) |part| {
                    if (bytes.items.len > 0 and upload.parts.get(count).?.len < s.min_part_size) return fail(arena, 400, "EntityTooSmall");
                    count += 1;
                    const found = upload.parts.get(count) orelse return fail(arena, 400, "InvalidPart");
                    const etag = (xml.find(arena, part, "ETag") catch null) orelse return fail(arena, 400, "MalformedXML");
                    if (!std.mem.eql(u8, etag, try partEtag(arena, found))) return fail(arena, 400, "InvalidPart");
                    md5.update(etag);
                    try bytes.appendSlice(arena, found);
                }
                var digest: [16]u8 = undefined;
                md5.final(&digest);
                const etag = try std.fmt.allocPrint(arena, "{s}-{d}", .{ &std.fmt.bytesToHex(digest, .lower), count });
                _ = try s.putObject(arena, key, bytes.items, etag, upload.write_id, upload.sse);
                var resp_headers: std.ArrayList(Header) = .empty;
                try appendSseResponseHeaders(arena, &resp_headers, upload.sse);
                s.removeUpload(id);
                return .{
                    .status = 200,
                    .headers = resp_headers.items,
                    .body = try std.fmt.allocPrint(arena, "<R><ETag>&quot;{s}&quot;</ETag></R>", .{etag}),
                };
            },
            else => return fail(arena, 405, "MethodNotAllowed"),
        }
    }

    fn partEtag(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(bytes, &digest, .{});
        return std.fmt.allocPrint(arena, "\"{s}\"", .{&std.fmt.bytesToHex(digest, .lower)});
    }
};
