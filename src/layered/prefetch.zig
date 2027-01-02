//! Read-ahead prefetching and nearby range request coalescing across immutable S3 layers (wave 093).
//!
//! All prefetched pages are keyed by immutable `(epoch, seq, slot)` coordinates and verified with
//! CRC32C before caching, so overwrites, truncations, and compactions never observe stale pages.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const blob_store_mod = @import("../blob_store.zig");
const BlobStore = blob_store_mod.BlobStore;
const cache_mod = @import("cache.zig");
const DiskCache = cache_mod.DiskCache;
const PageKey = cache_mod.PageKey;
const encoding = @import("../encoding.zig");
const format = @import("format.zig");
const layer_mod = @import("layer.zig");
const LayerReader = layer_mod.LayerReader;
const page_mod = @import("../page.zig");
const Page = page_mod.Page;
const page_size = page_mod.size;
const page_store = @import("../page_store.zig");
const PageId = page_store.PageId;
const Relation = page_store.Relation;

pub const Error = layer_mod.Error;

pub const Options = struct {
    /// Maximum number of pages to prefetch ahead during a sequential scan (`0` disables read-ahead).
    max_window_pages: u32 = 32,
    /// Initial prefetch window when a sequential streak of 2 blocks is detected.
    initial_window_pages: u32 = 8,
    /// Nearby slots within `max_gap_slots` unrequested slots are merged into a single range GET.
    max_gap_slots: u32 = 2,
    /// Maximum span (in slots) of a single coalesced range GET.
    max_coalesced_slots: u32 = 32,
    /// Small in-memory ring capacity (in pages) used even when `DiskCache` is disabled or tiny.
    memory_window_slots: u32 = 64,
};

pub const SlotRequest = struct {
    slot: u32,
    crc32c: u32,
};

pub const CoalescedRange = struct {
    first_slot: u32,
    slot_count: u32,
    req_start: usize,
    req_end: usize,
};

/// Merges sorted `SlotRequest`s whose gap is `<= max_gap_slots` and total span is
/// `<= max_coalesced_slots` into contiguous byte range GETs.
pub fn coalesceSlotRanges(
    gpa: Allocator,
    sorted_requests: []const SlotRequest,
    max_gap_slots: u32,
    max_coalesced_slots: u32,
) Allocator.Error![]CoalescedRange {
    if (sorted_requests.len == 0) return &.{};
    const cap_slots: u32 = @max(1, max_coalesced_slots);

    var ranges: std.ArrayList(CoalescedRange) = .empty;
    errdefer ranges.deinit(gpa);

    var cur_first = sorted_requests[0].slot;
    var cur_last = sorted_requests[0].slot;
    var req_start: usize = 0;

    for (sorted_requests[1..], 1..) |req, idx| {
        std.debug.assert(req.slot >= cur_last);
        const gap: u32 = if (req.slot > cur_last) req.slot - cur_last - 1 else 0;
        const new_span: u32 = req.slot - cur_first + 1;
        if (gap <= max_gap_slots and new_span <= cap_slots) {
            cur_last = req.slot;
        } else {
            try ranges.append(gpa, .{
                .first_slot = cur_first,
                .slot_count = cur_last - cur_first + 1,
                .req_start = req_start,
                .req_end = idx,
            });
            cur_first = req.slot;
            cur_last = req.slot;
            req_start = idx;
        }
    }

    try ranges.append(gpa, .{
        .first_slot = cur_first,
        .slot_count = cur_last - cur_first + 1,
        .req_start = req_start,
        .req_end = sorted_requests.len,
    });

    return try ranges.toOwnedSlice(gpa);
}

const MemEntry = struct {
    key: ?PageKey = null,
    crc32c: u32 = 0,
    page: Page = undefined,
};

const SeqDetector = struct {
    relation: ?Relation = null,
    last_block: u32 = 0,
    streak: u32 = 0,
    window: u32 = 0,
    prefetched_until: u32 = 0,
};

/// Coordinates sequential scan detection, multi-block range coalescing, and prefetch caching.
pub const ReadAhead = struct {
    gpa: Allocator,
    io: Io,
    blob_store: BlobStore,
    reader: *LayerReader,
    options: Options,
    mutex: Io.Mutex = .init,
    detector: SeqDetector = .{},
    ring: []MemEntry,
    ring_hand: u32 = 0,
    ring_map: std.AutoHashMapUnmanaged(PageKey, u32) = .empty,

    pub fn init(
        gpa: Allocator,
        io: Io,
        blob_store: BlobStore,
        reader: *LayerReader,
        options: Options,
    ) Allocator.Error!ReadAhead {
        const slots = try gpa.alloc(MemEntry, options.memory_window_slots);
        for (slots) |*s| s.key = null;
        return .{
            .gpa = gpa,
            .io = io,
            .blob_store = blob_store,
            .reader = reader,
            .options = options,
            .ring = slots,
        };
    }

    pub fn deinit(ra: *ReadAhead) void {
        ra.ring_map.deinit(ra.gpa);
        ra.gpa.free(ra.ring);
        ra.* = undefined;
    }

    pub fn getCachedPage(
        ra: *ReadAhead,
        epoch: u64,
        seq: u64,
        slot: u32,
        expected_crc: u32,
        out_page: *Page,
    ) bool {
        if (ra.reader.disk_cache) |dc| {
            if (dc.getPage(epoch, seq, slot, expected_crc, out_page)) return true;
        }
        ra.mutex.lockUncancelable(ra.io);
        defer ra.mutex.unlock(ra.io);
        if (ra.ring.len == 0) return false;
        const key: PageKey = .{ .epoch = epoch, .seq = seq, .slot = slot };
        const idx = ra.ring_map.get(key) orelse return false;
        const entry = &ra.ring[idx];
        if (entry.key == null or !std.meta.eql(entry.key.?, key) or entry.crc32c != expected_crc) {
            return false;
        }
        out_page.* = entry.page;
        return true;
    }

    fn hasCachedSlot(ra: *ReadAhead, epoch: u64, seq: u64, slot: u32, expected_crc: u32) bool {
        var tmp: Page = undefined;
        return ra.getCachedPage(epoch, seq, slot, expected_crc, &tmp);
    }

    pub fn putCachedPage(
        ra: *ReadAhead,
        epoch: u64,
        seq: u64,
        slot: u32,
        crc32c: u32,
        page: *const Page,
    ) void {
        if (ra.reader.disk_cache) |dc| {
            dc.putPage(epoch, seq, slot, crc32c, page);
        }
        ra.mutex.lockUncancelable(ra.io);
        defer ra.mutex.unlock(ra.io);
        if (ra.ring.len == 0) return;

        const key: PageKey = .{ .epoch = epoch, .seq = seq, .slot = slot };
        if (ra.ring_map.contains(key)) return;

        const idx: u32 = ra.ring_hand % @as(u32, @intCast(ra.ring.len));
        ra.ring_hand = (idx + 1) % @as(u32, @intCast(ra.ring.len));
        if (ra.ring[idx].key) |old| {
            _ = ra.ring_map.remove(old);
        }
        ra.ring_map.put(ra.gpa, key, idx) catch return;
        ra.ring[idx] = .{
            .key = key,
            .crc32c = crc32c,
            .page = page.*,
        };
    }

    /// Updates sequential scan detector on `id` and returns an optional `[start_block, count)`
    /// window to prefetch if a sequential scan is underway.
    pub fn observeRead(ra: *ReadAhead, id: PageId, relation_blocks: u32) ?struct { start_block: u32, count: u32 } {
        if (ra.options.max_window_pages == 0) return null;

        ra.mutex.lockUncancelable(ra.io);
        defer ra.mutex.unlock(ra.io);

        if (ra.detector.relation != null and
            std.meta.eql(ra.detector.relation.?, id.relation) and
            id.block == ra.detector.last_block +| 1)
        {
            ra.detector.last_block = id.block;
            ra.detector.streak +|= 1;
            if (ra.detector.window == 0) {
                ra.detector.window = @min(ra.options.max_window_pages, @max(2, ra.options.initial_window_pages));
            } else if (id.block >= ra.detector.prefetched_until) {
                ra.detector.window = @min(ra.options.max_window_pages, ra.detector.window *| 2);
            }

            if (id.block >= ra.detector.prefetched_until and id.block < relation_blocks) {
                const avail = relation_blocks - id.block;
                const count = @min(avail, ra.detector.window);
                if (count > 1) {
                    ra.detector.prefetched_until = id.block + count;
                    return .{ .start_block = id.block, .count = count };
                }
            }
            return null;
        }

        // Non-sequential or new relation: reset streak unless still inside an active prefetched window.
        if (ra.detector.relation != null and
            std.meta.eql(ra.detector.relation.?, id.relation) and
            id.block > ra.detector.last_block and
            id.block < ra.detector.prefetched_until)
        {
            ra.detector.last_block = id.block;
            return null;
        }

        ra.detector = .{
            .relation = id.relation,
            .last_block = id.block,
            .streak = 1,
            .window = 0,
            .prefetched_until = 0,
        };
        return null;
    }

    /// Coalesces and fetches `requests` from a single immutable `layer`, verifying checksums and
    /// populating the cache for all valid slots inside the coalesced ranges.
    pub fn prefetchLayerSlots(
        ra: *ReadAhead,
        layer: format.LayerEntry,
        all_index_entries: []const format.LayerIndexEntry,
        requests: []const SlotRequest,
    ) Error!usize {
        if (requests.len == 0) return 0;

        var uncached: std.ArrayList(SlotRequest) = .empty;
        defer uncached.deinit(ra.gpa);
        for (requests) |req| {
            if (!ra.hasCachedSlot(layer.epoch, layer.seq, req.slot, req.crc32c)) {
                try uncached.append(ra.gpa, req);
            }
        }
        if (uncached.items.len == 0) return 0;

        std.mem.sort(SlotRequest, uncached.items, {}, struct {
            fn lessThan(_: void, a: SlotRequest, b: SlotRequest) bool {
                return a.slot < b.slot;
            }
        }.lessThan);

        // Deduplicate identical slots if any.
        var unique_len: usize = 0;
        for (uncached.items) |req| {
            if (unique_len == 0 or uncached.items[unique_len - 1].slot != req.slot) {
                uncached.items[unique_len] = req;
                unique_len += 1;
            }
        }
        const sorted = uncached.items[0..unique_len];

        const ranges = try coalesceSlotRanges(
            ra.gpa,
            sorted,
            ra.options.max_gap_slots,
            ra.options.max_coalesced_slots,
        );
        defer ra.gpa.free(ranges);

        // Build a fast slot -> crc32c map for opportunistic gap caching if needed.
        var obj_key_buf: [48]u8 = undefined;
        const obj_key = format.layerKey(&obj_key_buf, layer.epoch, layer.seq);

        var range_gets: usize = 0;
        for (ranges) |rng| {
            const byte_len: usize = @as(usize, rng.slot_count) * page_size;
            const buf = try ra.gpa.alloc(u8, byte_len);
            defer ra.gpa.free(buf);

            const n = try ra.blob_store.read(obj_key, format.pageOffsetInLayer(rng.first_slot), buf);
            if (n != byte_len) return error.Corrupt;
            range_gets += 1;

            // Verify every explicitly requested slot (must match CRC32C or return Corrupt).
            for (sorted[rng.req_start..rng.req_end]) |req| {
                const rel_slot: usize = @intCast(req.slot - rng.first_slot);
                const slice = buf[rel_slot * page_size ..][0..page_size];
                if (encoding.crc32c(slice) != req.crc32c) return error.Corrupt;

                var page: Page = undefined;
                @memcpy(&page.bytes, slice);
                ra.putCachedPage(layer.epoch, layer.seq, req.slot, req.crc32c, &page);
            }

            // Also opportunistically cache gap slots if their index entry matches by slot index!
            if (all_index_entries.len == layer.page_count) {
                var s: u32 = rng.first_slot;
                while (s < rng.first_slot + rng.slot_count) : (s += 1) {
                    if (s < all_index_entries.len and all_index_entries[s].slot == s) {
                        const rel_slot: usize = @intCast(s - rng.first_slot);
                        const slice = buf[rel_slot * page_size ..][0..page_size];
                        const expected_crc = all_index_entries[s].crc32c;
                        if (encoding.crc32c(slice) == expected_crc) {
                            var page: Page = undefined;
                            @memcpy(&page.bytes, slice);
                            ra.putCachedPage(layer.epoch, layer.seq, s, expected_crc, &page);
                        }
                    }
                }
            }
        }
        return range_gets;
    }

    /// Prefetches the newest visible layer version for every block in `page_ids` across
    /// `layers_newest_first`, merging nearby range requests within each layer.
    pub fn prefetchPagesAcrossLayers(
        ra: *ReadAhead,
        layers_newest_first: []const format.LayerEntry,
        page_ids: []const PageId,
    ) Error!usize {
        if (layers_newest_first.len == 0 or page_ids.len == 0) return 0;

        var resolved = try ra.gpa.alloc(bool, page_ids.len);
        defer ra.gpa.free(resolved);
        @memset(resolved, false);
        var remaining = page_ids.len;

        var total_gets: usize = 0;
        for (layers_newest_first) |layer| {
            if (remaining == 0) break;
            const entries = try ra.reader.getIndex(layer);

            var layer_reqs: std.ArrayList(SlotRequest) = .empty;
            defer layer_reqs.deinit(ra.gpa);

            for (page_ids, 0..) |pid, i| {
                if (resolved[i]) continue;
                const found_idx = std.sort.binarySearch(format.LayerIndexEntry, entries, pid, struct {
                    fn compare(target: PageId, entry: format.LayerIndexEntry) std.math.Order {
                        return format.LayerIndexEntry.comparePageId(target, entry.id);
                    }
                }.compare) orelse continue;

                resolved[i] = true;
                remaining -= 1;
                try layer_reqs.append(ra.gpa, .{
                    .slot = entries[found_idx].slot,
                    .crc32c = entries[found_idx].crc32c,
                });
            }

            if (layer_reqs.items.len > 0) {
                total_gets += try ra.prefetchLayerSlots(layer, entries, layer_reqs.items);
            }
        }
        return total_gets;
    }

    /// Reads a single page from `layer`, checking both `DiskCache` and the in-memory read-ahead
    /// window before falling back to a range GET.
    pub fn readPage(ra: *ReadAhead, layer: format.LayerEntry, id: PageId, out_page: *Page) Error!bool {
        const entries = try ra.reader.getIndex(layer);
        const idx = std.sort.binarySearch(format.LayerIndexEntry, entries, id, struct {
            fn compare(target: PageId, entry: format.LayerIndexEntry) std.math.Order {
                return format.LayerIndexEntry.comparePageId(target, entry.id);
            }
        }.compare) orelse return false;

        const entry = entries[idx];
        if (ra.getCachedPage(layer.epoch, layer.seq, entry.slot, entry.crc32c, out_page)) return true;

        var obj_key_buf: [48]u8 = undefined;
        const obj_key = format.layerKey(&obj_key_buf, layer.epoch, layer.seq);
        const n = try ra.blob_store.read(obj_key, format.pageOffsetInLayer(entry.slot), &out_page.bytes);
        if (n != page_size) return error.Corrupt;
        if (encoding.crc32c(&out_page.bytes) != entry.crc32c) return error.Corrupt;

        ra.putCachedPage(layer.epoch, layer.seq, entry.slot, entry.crc32c, out_page);
        return true;
    }
};

const testing = std.testing;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const LayerBuilder = layer_mod.LayerBuilder;
const LayeredPageStore = @import("store.zig").LayeredPageStore;
const ManifestStore = @import("manifest.zig").ManifestStore;
const Sim = @import("../sim.zig").Sim;
const s3_client = @import("../s3/client.zig");
const s3_creds = @import("../s3/credentials.zig");
const s3_store = @import("../s3/store.zig");

test "wave 093: nearby range coalescing merges slots within gap threshold" {
    const reqs = [_]SlotRequest{
        .{ .slot = 1, .crc32c = 0 },
        .{ .slot = 2, .crc32c = 0 },
        .{ .slot = 4, .crc32c = 0 }, // gap = 1 <= 2 -> merged!
        .{ .slot = 10, .crc32c = 0 }, // gap = 5 > 2 -> separate range!
        .{ .slot = 12, .crc32c = 0 }, // gap = 1 <= 2 -> merged with 10!
    };
    const ranges = try coalesceSlotRanges(testing.allocator, &reqs, 2, 16);
    defer testing.allocator.free(ranges);

    try testing.expectEqual(2, ranges.len);
    try testing.expectEqual(1, ranges[0].first_slot);
    try testing.expectEqual(4, ranges[0].slot_count); // slots 1..=4
    try testing.expectEqual(10, ranges[1].first_slot);
    try testing.expectEqual(3, ranges[1].slot_count); // slots 10..=12
}

test "wave 093: cold sequential scan uses far fewer S3 requests than pages" {
    var sim: Sim = .init(testing.allocator, 93);
    defer sim.deinit();

    var service: FakeS3 = .init(testing.allocator, sim.io(), 93);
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
    const bs = s3_store.store(&client);

    var ms: ManifestStore = try .create(testing.allocator, sim.io(), bs, 9300, 3);
    defer ms.deinit();

    const rel: Relation = .{ .id = 42 };
    const total_pages: u32 = 64;

    {
        var w_reader: LayerReader = .init(testing.allocator, sim.io(), bs, null);
        defer w_reader.deinit();
        var w_lps: LayeredPageStore = try .init(testing.allocator, sim.io(), bs, &ms, &w_reader);
        defer w_lps.deinit();
        const ws = w_lps.store();

        try ws.create(rel);
        try ws.resize(rel, total_pages);
        var b: u32 = 0;
        while (b < total_pages) : (b += 1) {
            var p: Page = undefined;
            p.init(1);
            p.setLsn(100 + b);
            var text_buf: [24]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "scan-page-{d}", .{b});
            _ = p.insert(text);
            p.seal(b);
            try ws.write(.{ .relation = rel, .block = b }, &p);
        }
        try ws.sync();
    }

    // Open a completely cold reader + LayeredPageStore (no DiskCache, empty memory caches).
    var cold_ms: ManifestStore = try .openReadOnly(testing.allocator, sim.io(), bs);
    defer cold_ms.deinit();
    var cold_reader: LayerReader = .init(testing.allocator, sim.io(), bs, null);
    defer cold_reader.deinit();
    var cold_lps: LayeredPageStore = try .init(testing.allocator, sim.io(), bs, &cold_ms, &cold_reader);
    defer cold_lps.deinit();
    const cs = cold_lps.store();

    const reqs_before_scan = service.request_count;

    var b: u32 = 0;
    while (b < total_pages) : (b += 1) {
        var got: Page = undefined;
        try cs.read(.{ .relation = rel, .block = b }, &got);
        var expected_buf: [24]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "scan-page-{d}", .{b});
        try testing.expectEqualStrings(expected, got.item(0).?);
    }

    const scan_requests = service.request_count - reqs_before_scan;
    // Without read-ahead, 64 pages + 1 index = 65 requests.
    // With adaptive read-ahead + range coalescing, 64 pages need <= 8 requests!
    try testing.expect(scan_requests <= 8);
}
