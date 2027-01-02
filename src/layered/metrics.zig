//! Atomic storage metrics for S3 requests, bytes transferred, local disk cache hits/misses,
//! and WAL upload lag.

const std = @import("std");
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const Condition = blob_store_mod.Condition;
const Etag = blob_store_mod.Etag;
const Info = blob_store_mod.Info;
const Listed = blob_store_mod.Listed;
const Lsn = @import("../page.zig").Lsn;
const transport_mod = @import("../s3/transport.zig");
const Request = transport_mod.Request;
const Response = transport_mod.Response;
const Transport = transport_mod.Transport;
const Wal = @import("../wal.zig").Wal;
const WalUploader = @import("wal_upload.zig").WalUploader;

pub const Snapshot = struct {
    http_requests: u64 = 0,
    http_errors: u64 = 0,
    http_bytes_sent: u64 = 0,
    http_bytes_received: u64 = 0,

    head_requests: u64 = 0,
    read_requests: u64 = 0,
    get_requests: u64 = 0,
    put_requests: u64 = 0,
    delete_requests: u64 = 0,
    list_requests: u64 = 0,
    not_found_responses: u64 = 0,
    store_errors: u64 = 0,

    bytes_uploaded: u64 = 0,
    bytes_downloaded: u64 = 0,

    cache_page_hits: u64 = 0,
    cache_page_misses: u64 = 0,
    cache_index_hits: u64 = 0,
    cache_index_misses: u64 = 0,
    cache_evictions: u64 = 0,

    wal_written_lsn: Lsn = 0,
    wal_uploaded_lsn: Lsn = 0,

    pub fn totalStoreRequests(s: Snapshot) u64 {
        return s.head_requests +
            s.read_requests +
            s.get_requests +
            s.put_requests +
            s.delete_requests +
            s.list_requests;
    }

    pub fn totalCacheHits(s: Snapshot) u64 {
        return s.cache_page_hits + s.cache_index_hits;
    }

    pub fn totalCacheMisses(s: Snapshot) u64 {
        return s.cache_page_misses + s.cache_index_misses;
    }

    pub fn walUploadLagBytes(s: Snapshot) u64 {
        return s.wal_written_lsn -| s.wal_uploaded_lsn;
    }
};

pub const StorageMetrics = struct {
    http_requests: std.atomic.Value(u64) = .init(0),
    http_errors: std.atomic.Value(u64) = .init(0),
    http_bytes_sent: std.atomic.Value(u64) = .init(0),
    http_bytes_received: std.atomic.Value(u64) = .init(0),

    head_requests: std.atomic.Value(u64) = .init(0),
    read_requests: std.atomic.Value(u64) = .init(0),
    get_requests: std.atomic.Value(u64) = .init(0),
    put_requests: std.atomic.Value(u64) = .init(0),
    delete_requests: std.atomic.Value(u64) = .init(0),
    list_requests: std.atomic.Value(u64) = .init(0),
    not_found_responses: std.atomic.Value(u64) = .init(0),
    store_errors: std.atomic.Value(u64) = .init(0),

    bytes_uploaded: std.atomic.Value(u64) = .init(0),
    bytes_downloaded: std.atomic.Value(u64) = .init(0),

    cache_page_hits: std.atomic.Value(u64) = .init(0),
    cache_page_misses: std.atomic.Value(u64) = .init(0),
    cache_index_hits: std.atomic.Value(u64) = .init(0),
    cache_index_misses: std.atomic.Value(u64) = .init(0),
    cache_evictions: std.atomic.Value(u64) = .init(0),

    wal_written_lsn: std.atomic.Value(u64) = .init(0),
    wal_uploaded_lsn: std.atomic.Value(u64) = .init(0),

    pub fn init() StorageMetrics {
        return .{};
    }

    pub fn reset(m: *StorageMetrics) void {
        m.http_requests.store(0, .monotonic);
        m.http_errors.store(0, .monotonic);
        m.http_bytes_sent.store(0, .monotonic);
        m.http_bytes_received.store(0, .monotonic);
        m.head_requests.store(0, .monotonic);
        m.read_requests.store(0, .monotonic);
        m.get_requests.store(0, .monotonic);
        m.put_requests.store(0, .monotonic);
        m.delete_requests.store(0, .monotonic);
        m.list_requests.store(0, .monotonic);
        m.not_found_responses.store(0, .monotonic);
        m.store_errors.store(0, .monotonic);
        m.bytes_uploaded.store(0, .monotonic);
        m.bytes_downloaded.store(0, .monotonic);
        m.cache_page_hits.store(0, .monotonic);
        m.cache_page_misses.store(0, .monotonic);
        m.cache_index_hits.store(0, .monotonic);
        m.cache_index_misses.store(0, .monotonic);
        m.cache_evictions.store(0, .monotonic);
        m.wal_written_lsn.store(0, .monotonic);
        m.wal_uploaded_lsn.store(0, .monotonic);
    }

    pub fn snapshot(m: *const StorageMetrics) Snapshot {
        return .{
            .http_requests = m.http_requests.load(.monotonic),
            .http_errors = m.http_errors.load(.monotonic),
            .http_bytes_sent = m.http_bytes_sent.load(.monotonic),
            .http_bytes_received = m.http_bytes_received.load(.monotonic),
            .head_requests = m.head_requests.load(.monotonic),
            .read_requests = m.read_requests.load(.monotonic),
            .get_requests = m.get_requests.load(.monotonic),
            .put_requests = m.put_requests.load(.monotonic),
            .delete_requests = m.delete_requests.load(.monotonic),
            .list_requests = m.list_requests.load(.monotonic),
            .not_found_responses = m.not_found_responses.load(.monotonic),
            .store_errors = m.store_errors.load(.monotonic),
            .bytes_uploaded = m.bytes_uploaded.load(.monotonic),
            .bytes_downloaded = m.bytes_downloaded.load(.monotonic),
            .cache_page_hits = m.cache_page_hits.load(.monotonic),
            .cache_page_misses = m.cache_page_misses.load(.monotonic),
            .cache_index_hits = m.cache_index_hits.load(.monotonic),
            .cache_index_misses = m.cache_index_misses.load(.monotonic),
            .cache_evictions = m.cache_evictions.load(.monotonic),
            .wal_written_lsn = m.wal_written_lsn.load(.monotonic),
            .wal_uploaded_lsn = m.wal_uploaded_lsn.load(.monotonic),
        };
    }

    pub fn recordCachePageHit(m: *StorageMetrics) void {
        _ = m.cache_page_hits.fetchAdd(1, .monotonic);
    }

    pub fn recordCachePageMiss(m: *StorageMetrics) void {
        _ = m.cache_page_misses.fetchAdd(1, .monotonic);
    }

    pub fn recordCacheIndexHit(m: *StorageMetrics) void {
        _ = m.cache_index_hits.fetchAdd(1, .monotonic);
    }

    pub fn recordCacheIndexMiss(m: *StorageMetrics) void {
        _ = m.cache_index_misses.fetchAdd(1, .monotonic);
    }

    pub fn recordCacheEviction(m: *StorageMetrics) void {
        _ = m.cache_evictions.fetchAdd(1, .monotonic);
    }

    pub fn recordWalProgress(m: *StorageMetrics, written_lsn: Lsn, uploaded_lsn: Lsn) void {
        m.wal_written_lsn.store(written_lsn, .monotonic);
        m.wal_uploaded_lsn.store(uploaded_lsn, .monotonic);
    }

    /// Computes live WAL upload lag directly from `Wal` and `WalUploader` and updates the gauges.
    pub fn observeWalLag(m: *StorageMetrics, wal: *Wal, uploader: *WalUploader) u64 {
        const written = wal.end();
        const uploaded = uploader.uploadedLsn();
        m.recordWalProgress(written, uploaded);
        return written -| uploaded;
    }

    pub fn uploadLagBytes(wal: *Wal, uploader: *WalUploader) u64 {
        return wal.end() -| uploader.uploadedLsn();
    }
};

/// Wraps an S3 `Transport` to count HTTP requests (including retries, multipart parts, and
/// paginated lists) and wire payload bytes.
pub const MeteredTransport = struct {
    inner: Transport,
    metrics: *StorageMetrics,

    pub fn init(inner: Transport, metrics: *StorageMetrics) MeteredTransport {
        return .{ .inner = inner, .metrics = metrics };
    }

    pub fn transport(mt: *MeteredTransport) Transport {
        return .{ .ptr = mt, .sendFn = send };
    }

    fn send(ctx: *anyopaque, arena: Allocator, request: Request) transport_mod.Error!Response {
        const mt: *MeteredTransport = @ptrCast(@alignCast(ctx));
        _ = mt.metrics.http_requests.fetchAdd(1, .monotonic);
        _ = mt.metrics.http_bytes_sent.fetchAdd(request.body.len, .monotonic);

        const response = mt.inner.send(arena, request) catch |err| {
            _ = mt.metrics.http_errors.fetchAdd(1, .monotonic);
            return err;
        };
        if (response.status >= 500) {
            _ = mt.metrics.http_errors.fetchAdd(1, .monotonic);
        }
        _ = mt.metrics.http_bytes_received.fetchAdd(response.body.len, .monotonic);
        return response;
    }
};

/// Wraps any `BlobStore` to count logical store operations and object bytes uploaded/downloaded.
pub const MeteredBlobStore = struct {
    inner: BlobStore,
    metrics: *StorageMetrics,

    pub fn init(inner: BlobStore, metrics: *StorageMetrics) MeteredBlobStore {
        return .{ .inner = inner, .metrics = metrics };
    }

    pub fn store(mbs: *MeteredBlobStore) BlobStore {
        return .{
            .ptr = mbs,
            .vtable = &vtable,
        };
    }

    const vtable: BlobStore.VTable = .{
        .head = head,
        .read = read,
        .get = get,
        .put = put,
        .delete = delete,
        .list = list,
    };

    fn of(ctx: *anyopaque) *MeteredBlobStore {
        return @ptrCast(@alignCast(ctx));
    }

    fn recordErr(m: *StorageMetrics, err: blob_store_mod.Error) blob_store_mod.Error {
        if (err == error.NotFound) {
            _ = m.not_found_responses.fetchAdd(1, .monotonic);
        } else {
            _ = m.store_errors.fetchAdd(1, .monotonic);
        }
        return err;
    }

    fn head(ctx: *anyopaque, key: []const u8) blob_store_mod.Error!Info {
        const mbs = of(ctx);
        _ = mbs.metrics.head_requests.fetchAdd(1, .monotonic);
        return mbs.inner.head(key) catch |err| recordErr(mbs.metrics, err);
    }

    fn read(ctx: *anyopaque, key: []const u8, offset: u64, buffer: []u8) blob_store_mod.Error!usize {
        const mbs = of(ctx);
        _ = mbs.metrics.read_requests.fetchAdd(1, .monotonic);
        const n = mbs.inner.read(key, offset, buffer) catch |err| return recordErr(mbs.metrics, err);
        _ = mbs.metrics.bytes_downloaded.fetchAdd(n, .monotonic);
        return n;
    }

    fn get(ctx: *anyopaque, gpa: Allocator, key: []const u8) blob_store_mod.Error!BlobStore.Object {
        const mbs = of(ctx);
        _ = mbs.metrics.get_requests.fetchAdd(1, .monotonic);
        const obj = mbs.inner.get(gpa, key) catch |err| return recordErr(mbs.metrics, err);
        _ = mbs.metrics.bytes_downloaded.fetchAdd(obj.bytes.len, .monotonic);
        return obj;
    }

    fn put(ctx: *anyopaque, key: []const u8, bytes: []const u8, condition: Condition) blob_store_mod.Error!Etag {
        const mbs = of(ctx);
        _ = mbs.metrics.put_requests.fetchAdd(1, .monotonic);
        const etag = mbs.inner.put(key, bytes, condition) catch |err| return recordErr(mbs.metrics, err);
        _ = mbs.metrics.bytes_uploaded.fetchAdd(bytes.len, .monotonic);
        return etag;
    }

    fn delete(ctx: *anyopaque, key: []const u8) blob_store_mod.Error!void {
        const mbs = of(ctx);
        _ = mbs.metrics.delete_requests.fetchAdd(1, .monotonic);
        mbs.inner.delete(key) catch |err| return recordErr(mbs.metrics, err);
    }

    fn list(ctx: *anyopaque, gpa: Allocator, prefix: []const u8) blob_store_mod.Error![]Listed {
        const mbs = of(ctx);
        _ = mbs.metrics.list_requests.fetchAdd(1, .monotonic);
        return mbs.inner.list(gpa, prefix) catch |err| recordErr(mbs.metrics, err);
    }
};

const testing = std.testing;
const DiskCache = @import("cache.zig").DiskCache;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const LayerBuilder = @import("layer.zig").LayerBuilder;
const LayerReader = @import("layer.zig").LayerReader;
const ManifestStore = @import("manifest.zig").ManifestStore;
const Page = @import("../page.zig").Page;
const Relation = @import("../page_store.zig").Relation;
const Sim = @import("../sim.zig").Sim;
const s3_client = @import("../s3/client.zig");
const s3_creds = @import("../s3/credentials.zig");
const s3_store = @import("../s3/store.zig");

test "storage metrics counts match FakeS3 simulator, disk cache hits, and WAL upload lag" {
    var sim: Sim = .init(testing.allocator, 42);
    defer sim.deinit();

    var service: FakeS3 = .init(testing.allocator, sim.io(), 42);
    defer service.deinit();

    var metrics: StorageMetrics = .init();
    var metered_transport: MeteredTransport = .init(service.transport(), &metrics);

    const sources = [_]s3_creds.Source{.{ .static = .{ .access_key = "key", .secret_key = "secret" } }};
    var provider: s3_creds.Provider = .init(testing.allocator, sim.io(), service.transport(), &sources);
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var client: s3_client.Client = .{
        .io = sim.io(),
        .gpa = testing.allocator,
        .transport = metered_transport.transport(),
        .endpoint = try .init(arena.allocator(), .{ .bucket = FakeS3.bucket, .url = "https://" ++ FakeS3.host }),
        .credentials = &provider,
    };
    var metered_store: MeteredBlobStore = .init(s3_store.store(&client), &metrics);
    const bs = metered_store.store();

    var ms: ManifestStore = try .create(testing.allocator, sim.io(), bs, 9001, 3);
    defer ms.deinit();

    // Build and upload a 2-page layer.
    const rel: Relation = .{ .id = 10 };
    var p0: Page = undefined;
    p0.init(1);
    p0.setLsn(10);
    _ = p0.insert("metrics-p0");
    p0.seal(0);

    var p1: Page = undefined;
    p1.init(1);
    p1.setLsn(20);
    _ = p1.insert("metrics-p1");
    p1.seal(1);

    var builder: LayerBuilder = .init(testing.allocator);
    defer builder.deinit();
    try builder.put(.{ .relation = rel, .block = 0 }, &p0);
    try builder.put(.{ .relation = rel, .block = 1 }, &p1);
    var built = try builder.build(testing.allocator, 9001, 1, 1, 10, 20);
    defer built.deinit(testing.allocator);

    var key_buf: [48]u8 = undefined;
    const lkey = @import("format.zig").layerKey(&key_buf, 1, 1);
    _ = try bs.put(lkey, built.bytes, .none);

    var cache: DiskCache = try .init(testing.allocator, sim.io(), sim.files(), 4 * @import("cache.zig").slot_stride);
    defer cache.deinit();
    cache.attachMetrics(&metrics);

    var reader: LayerReader = .init(testing.allocator, sim.io(), bs, &cache);
    defer reader.deinit();

    var out: Page = undefined;
    // Cold read of block 0: index miss + page miss -> 2 S3 range reads.
    try testing.expect(try reader.readPage(built.entry, .{ .relation = rel, .block = 0 }, &out));
    // Warm read of block 0 from DiskCache (use a fresh LayerReader to drop in-memory index cache).
    var reader2: LayerReader = .init(testing.allocator, sim.io(), bs, &cache);
    defer reader2.deinit();
    try testing.expect(try reader2.readPage(built.entry, .{ .relation = rel, .block = 0 }, &out));

    // WAL upload lag tracking.
    var wal = try Wal.create(testing.allocator, sim.io(), sim.files(), 9001, .{});
    defer wal.deinit();
    var uploader: WalUploader = .init(testing.allocator, sim.io(), bs, 9001, 1, 0, .{});

    const rec = try wal.append(.transaction, 1, "commit-payload");
    try wal.flush(rec.end);
    const lag_before = metrics.observeWalLag(&wal, &uploader);
    try testing.expect(lag_before > 0);
    try testing.expectEqual(rec.end, lag_before);

    _ = try uploader.uploadUpTo(&wal, rec.end);
    const lag_after = metrics.observeWalLag(&wal, &uploader);
    try testing.expectEqual(0, lag_after);

    const snap = metrics.snapshot();
    // Exact request count matches FakeS3!
    try testing.expectEqual(service.request_count, snap.http_requests);
    try testing.expectEqual(service.request_count, snap.totalStoreRequests());
    try testing.expectEqual(1, snap.cache_index_misses);
    try testing.expectEqual(1, snap.cache_index_hits);
    try testing.expectEqual(1, snap.cache_page_misses);
    try testing.expectEqual(1, snap.cache_page_hits);
    try testing.expect(snap.bytes_uploaded > built.bytes.len);
    try testing.expect(snap.bytes_downloaded >= @import("../page.zig").size);
    try testing.expectEqual(0, snap.walUploadLagBytes());
}
