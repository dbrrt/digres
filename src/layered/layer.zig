//! Immutable layer files: building sorted page runs and reading individual pages by range GET.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const cache_mod = @import("cache.zig");
const DiskCache = cache_mod.DiskCache;
const encoding = @import("../encoding.zig");
const format = @import("format.zig");
const page_mod = @import("../page.zig");
const Lsn = page_mod.Lsn;
const Page = page_mod.Page;
const page_size = page_mod.size;
const page_store = @import("../page_store.zig");
const PageId = page_store.PageId;

pub const Error = blob_store_mod.Error || format.Error;

pub const BuiltLayer = struct {
    bytes: []u8,
    entry: format.LayerEntry,

    pub fn deinit(b: *BuiltLayer, gpa: Allocator) void {
        gpa.free(b.bytes);
        b.* = undefined;
    }
};

/// Accumulates changed pages and serializes them into an immutable layer object.
pub const LayerBuilder = struct {
    gpa: Allocator,
    pages: std.AutoHashMapUnmanaged(PageId, Page) = .empty,

    pub fn init(gpa: Allocator) LayerBuilder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *LayerBuilder) void {
        b.pages.deinit(b.gpa);
        b.* = undefined;
    }

    pub fn put(b: *LayerBuilder, id: PageId, page: *const Page) Allocator.Error!void {
        try b.pages.put(b.gpa, id, page.*);
    }

    pub fn count(b: *const LayerBuilder) usize {
        return b.pages.count();
    }

    pub fn build(
        b: *const LayerBuilder,
        gpa: Allocator,
        system_id: u64,
        epoch: u64,
        seq: u64,
        min_lsn: Lsn,
        max_lsn: Lsn,
    ) Allocator.Error!BuiltLayer {
        const n = b.pages.count();
        const ids = try gpa.alloc(PageId, n);
        defer gpa.free(ids);
        var it = b.pages.keyIterator();
        var i: usize = 0;
        while (it.next()) |id| : (i += 1) ids[i] = id.*;

        std.mem.sort(PageId, ids, {}, struct {
            fn lessThan(_: void, a: PageId, c: PageId) bool {
                return format.LayerIndexEntry.comparePageId(a, c) == .lt;
            }
        }.lessThan);

        const index_offset: u64 = format.LayerHeader.len + @as(u64, n) * page_size;
        const index_len: u32 = @intCast(n * format.LayerIndexEntry.len + 4);
        const total_size: usize = @intCast(index_offset + index_len + format.LayerFooter.len);
        const bytes = try gpa.alloc(u8, total_size);
        errdefer gpa.free(bytes);

        const hdr: format.LayerHeader = .{
            .system_id = system_id,
            .epoch = epoch,
            .seq = seq,
            .page_count = @intCast(n),
        };
        hdr.encode(bytes[0..format.LayerHeader.len]);

        const index_start: usize = @intCast(index_offset);
        for (ids, 0..) |id, slot_usize| {
            const slot: u32 = @intCast(slot_usize);
            const p = b.pages.getPtr(id).?;
            const page_at: usize = @intCast(format.pageOffsetInLayer(slot));
            @memcpy(bytes[page_at..][0..page_size], &p.bytes);

            const idx_entry: format.LayerIndexEntry = .{
                .id = id,
                .slot = slot,
                .crc32c = encoding.crc32c(&p.bytes),
            };
            idx_entry.encode(bytes[index_start + slot_usize * format.LayerIndexEntry.len ..][0..format.LayerIndexEntry.len]);
        }

        const index_crc = encoding.crc32c(bytes[index_start..][0 .. n * format.LayerIndexEntry.len]);
        std.mem.writeInt(u32, bytes[index_start + n * format.LayerIndexEntry.len ..][0..4], index_crc, .little);

        const footer: format.LayerFooter = .{
            .index_offset = index_offset,
            .index_len = index_len,
            .page_count = @intCast(n),
        };
        footer.encode(bytes[index_start + index_len ..][0..format.LayerFooter.len]);

        return .{
            .bytes = bytes,
            .entry = .{
                .epoch = epoch,
                .seq = seq,
                .min_lsn = min_lsn,
                .max_lsn = max_lsn,
                .page_count = @intCast(n),
                .object_size = total_size,
                .index_offset = index_offset,
                .index_len = index_len,
            },
        };
    }
};

const LayerKey = struct { epoch: u64, seq: u64 };

/// Reads pages from immutable layers in a `BlobStore`, caching layer indexes in memory (and
/// optionally pages + indexes in a `DiskCache`).
pub const LayerReader = struct {
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    disk_cache: ?*DiskCache = null,
    mutex: Io.Mutex = .init,
    indexes: std.AutoHashMapUnmanaged(LayerKey, []format.LayerIndexEntry) = .empty,

    pub fn init(gpa: Allocator, io: Io, blob_store: BlobStore, disk_cache: ?*DiskCache) LayerReader {
        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .disk_cache = disk_cache,
        };
    }

    pub fn deinit(r: *LayerReader) void {
        var it = r.indexes.valueIterator();
        while (it.next()) |entries| r.gpa.free(entries.*);
        r.indexes.deinit(r.gpa);
        r.* = undefined;
    }

    /// Returns the sorted index entries for `layer`, reading from cache or `BlobStore` as needed.
    pub fn getIndex(r: *LayerReader, layer: format.LayerEntry) Error![]const format.LayerIndexEntry {
        const key: LayerKey = .{ .epoch = layer.epoch, .seq = layer.seq };
        {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            if (r.indexes.get(key)) |cached| return cached;
        }

        if (r.disk_cache) |dc| {
            if (dc.getIndex(r.gpa, layer.epoch, layer.seq, layer.page_count)) |entries| {
                return try r.storeIndex(key, entries);
            }
        }

        var obj_key_buf: [48]u8 = undefined;
        const obj_key = format.layerKey(&obj_key_buf, layer.epoch, layer.seq);

        var idx_offset = layer.index_offset;
        var idx_len = layer.index_len;
        var expected_count: ?u32 = layer.page_count;
        if (idx_len == 0) {
            if (layer.object_size < format.LayerFooter.len) return error.Corrupt;
            var footer_buf: [format.LayerFooter.len]u8 = undefined;
            const n = try r.blob_store.read(obj_key, layer.object_size - format.LayerFooter.len, &footer_buf);
            if (n != format.LayerFooter.len) return error.Corrupt;
            const footer = try format.LayerFooter.decode(&footer_buf);
            idx_offset = footer.index_offset;
            idx_len = footer.index_len;
            expected_count = footer.page_count;
        }

        const raw_idx = try r.gpa.alloc(u8, idx_len);
        defer r.gpa.free(raw_idx);
        const got = try r.blob_store.read(obj_key, idx_offset, raw_idx);
        if (got != idx_len) return error.Corrupt;

        const entries = try format.decodeLayerIndex(r.gpa, raw_idx, expected_count);
        if (r.disk_cache) |dc| dc.putIndex(layer.epoch, layer.seq, raw_idx);
        return try r.storeIndex(key, entries);
    }

    fn storeIndex(r: *LayerReader, key: LayerKey, entries: []format.LayerIndexEntry) Allocator.Error![]const format.LayerIndexEntry {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        const res = r.indexes.getOrPut(r.gpa, key) catch |err| {
            r.gpa.free(entries);
            return err;
        };
        if (res.found_existing) {
            r.gpa.free(entries);
            return res.value_ptr.*;
        }
        res.value_ptr.* = entries;
        return entries;
    }

    /// Reads `id` from `layer` into `out_page`. Returns false if `id` is not present in `layer`.
    /// Once the layer index is cached, finding a page issues at most one range GET.
    pub fn readPage(r: *LayerReader, layer: format.LayerEntry, id: PageId, out_page: *Page) Error!bool {
        const entries = try r.getIndex(layer);
        const idx = std.sort.binarySearch(format.LayerIndexEntry, entries, id, struct {
            fn compare(target: PageId, entry: format.LayerIndexEntry) std.math.Order {
                return format.LayerIndexEntry.comparePageId(target, entry.id);
            }
        }.compare) orelse return false;

        const entry = entries[idx];
        if (r.disk_cache) |dc| {
            if (dc.getPage(layer.epoch, layer.seq, entry.slot, entry.crc32c, out_page)) return true;
        }

        var obj_key_buf: [48]u8 = undefined;
        const obj_key = format.layerKey(&obj_key_buf, layer.epoch, layer.seq);
        const n = try r.blob_store.read(obj_key, format.pageOffsetInLayer(entry.slot), &out_page.bytes);
        if (n != page_size) return error.Corrupt;
        if (encoding.crc32c(&out_page.bytes) != entry.crc32c) return error.Corrupt;

        if (r.disk_cache) |dc| dc.putPage(layer.epoch, layer.seq, entry.slot, entry.crc32c, out_page);
        return true;
    }
};

const testing = std.testing;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const s3_client = @import("../s3/client.zig");
const s3_creds = @import("../s3/credentials.zig");
const s3_store = @import("../s3/store.zig");

test "one page is found with one range GET once index is cached" {
    var sim: @import("../sim.zig").Sim = .init(testing.allocator, 1);
    defer sim.deinit();

    var service: FakeS3 = .init(testing.allocator, sim.io(), 1);
    defer service.deinit();
    const sources = [_]s3_creds.Source{.{ .static = .{ .access_key = "key", .secret_key = "secret" } }};
    var provider: s3_creds.Provider = .init(testing.allocator, sim.io(), service.transport(), &sources);
    defer provider.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var client: s3_client.Client = .{
        .io = sim.io(),
        .gpa = testing.allocator,
        .transport = service.transport(),
        .endpoint = try .init(arena.allocator(), .{ .bucket = FakeS3.bucket, .url = "https://" ++ FakeS3.host }),
        .credentials = &provider,
    };
    const store = s3_store.store(&client);

    var builder: LayerBuilder = .init(testing.allocator);
    defer builder.deinit();

    const rel: page_store.Relation = .{ .id = 42, .fork = .main };
    for (0..5) |i| {
        const block: u32 = @intCast(i * 2);
        var p: Page = undefined;
        p.init(1);
        var label: [16]u8 = undefined;
        _ = p.insert(std.fmt.bufPrint(&label, "blk-{d}", .{block}) catch unreachable);
        p.seal(block);
        try builder.put(.{ .relation = rel, .block = block }, &p);
    }

    var built = try builder.build(testing.allocator, 77, 1, 10, 100, 200);
    defer built.deinit(testing.allocator);

    var key_buf: [48]u8 = undefined;
    _ = try store.put(format.layerKey(&key_buf, 1, 10), built.bytes, .absent);

    var reader: LayerReader = .init(testing.allocator, sim.io(), store, null);
    defer reader.deinit();

    var out: Page = undefined;
    // First read fetches the index (1 range GET) + the page (1 range GET) = 2 requests.
    const reqs_before_first = service.request_count;
    try testing.expect(try reader.readPage(built.entry, .{ .relation = rel, .block = 4 }, &out));
    try testing.expectEqualStrings("blk-4", out.item(0).?);
    try testing.expectEqual(2, service.request_count - reqs_before_first);

    // Second read for another page uses the cached index -> exactly 1 range GET.
    const reqs_before_second = service.request_count;
    try testing.expect(try reader.readPage(built.entry, .{ .relation = rel, .block = 8 }, &out));
    try testing.expectEqualStrings("blk-8", out.item(0).?);
    try testing.expectEqual(1, service.request_count - reqs_before_second);

    // Lookup for an absent page uses 0 requests once the index is cached.
    const reqs_before_miss = service.request_count;
    try testing.expect(!try reader.readPage(built.entry, .{ .relation = rel, .block = 5 }, &out));
    try testing.expectEqual(0, service.request_count - reqs_before_miss);
}

test "layer reader detects corrupt page data" {
    var blobs: blob_store_mod.MemoryBlobStore = .init(testing.allocator, testing.io);
    defer blobs.deinit();
    const store = blobs.store();

    var builder: LayerBuilder = .init(testing.allocator);
    defer builder.deinit();
    const id: PageId = .{ .relation = .{ .id = 1 }, .block = 0 };
    var p: Page = undefined;
    p.init(1);
    _ = p.insert("good");
    p.seal(0);
    try builder.put(id, &p);

    var built = try builder.build(testing.allocator, 1, 1, 1, 0, 10);
    defer built.deinit(testing.allocator);
    built.bytes[format.LayerHeader.len + 100] ^= 0x01;

    var key_buf: [48]u8 = undefined;
    _ = try store.put(format.layerKey(&key_buf, 1, 1), built.bytes, .absent);

    var reader: LayerReader = .init(testing.allocator, testing.io, store, null);
    defer reader.deinit();
    var out: Page = undefined;
    try testing.expectError(error.Corrupt, reader.readPage(built.entry, id, &out));
}
