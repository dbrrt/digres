//! Bounded, checksummed local disk cache for immutable layer indexes and pages.
//!
//! Deleting or corrupting anything in `cache/` is harmless: every entry is verified with CRC32C
//! before use, and any missing or damaged entry simply falls back to the bucket.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const encoding = @import("../encoding.zig");
const files_mod = @import("../files.zig");
const Files = files_mod.Files;
const format = @import("format.zig");
const StorageMetrics = @import("metrics.zig").StorageMetrics;
const page_mod = @import("../page.zig");
const Page = page_mod.Page;
const page_size = page_mod.size;

pub const directory = "cache";
const pages_file_path = directory ++ "/pages.bin";
const slot_magic = "DGRSCCH\x01";
const slot_header_len = 36;
pub const slot_stride = slot_header_len + page_size;

pub const PageKey = struct {
    epoch: u64,
    seq: u64,
    slot: u32,
};

pub const LayerKey = struct {
    epoch: u64,
    seq: u64,
};

const SlotMeta = struct {
    key: ?PageKey = null,
    used: bool = false,
};

pub const DiskCache = struct {
    gpa: Allocator,
    io: Io,
    files: Files,
    max_bytes: u64,
    mutex: Io.Mutex = .init,
    file: ?files_mod.File = null,
    slots: []SlotMeta,
    written_slots: u32 = 0,
    hand: u32 = 0,
    page_map: std.AutoHashMapUnmanaged(PageKey, u32) = .empty,
    index_bytes_used: u64 = 0,
    index_files: std.AutoHashMapUnmanaged(LayerKey, u64) = .empty,
    index_order: std.ArrayList(LayerKey) = .empty,
    metrics: ?*StorageMetrics = null,

    pub fn attachMetrics(c: *DiskCache, metrics: ?*StorageMetrics) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        c.metrics = metrics;
    }

    pub fn init(gpa: Allocator, io: Io, files: Files, max_bytes: u64) files_mod.Error!DiskCache {
        const max_slots: usize = @intCast(max_bytes / slot_stride);
        const slots = try gpa.alloc(SlotMeta, max_slots);
        errdefer gpa.free(slots);
        @memset(slots, .{});

        var c: DiskCache = .{
            .gpa = gpa,
            .io = io,
            .files = files,
            .max_bytes = max_bytes,
            .slots = slots,
        };
        errdefer c.deinit();

        if (max_bytes > 0) {
            try files.makePath(directory);
            try c.scanExisting();
        }
        return c;
    }

    pub fn deinit(c: *DiskCache) void {
        if (c.file) |f| f.close();
        c.page_map.deinit(c.gpa);
        c.index_files.deinit(c.gpa);
        c.index_order.deinit(c.gpa);
        c.gpa.free(c.slots);
        c.* = undefined;
    }

    fn scanExisting(c: *DiskCache) files_mod.Error!void {
        const names = c.files.list(c.gpa, directory) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer Files.freeList(c.gpa, names);

        for (names) |name| {
            if (parseIndexName(name)) |layer_key| {
                var path_buf: [64]u8 = undefined;
                const path = indexPath(&path_buf, layer_key);
                const f = c.files.open(path, .never) catch continue;
                const len = f.length() catch {
                    f.close();
                    continue;
                };
                f.close();
                if (c.index_bytes_used + len <= c.max_bytes) {
                    try c.index_files.put(c.gpa, layer_key, len);
                    try c.index_order.append(c.gpa, layer_key);
                    c.index_bytes_used += len;
                } else {
                    c.files.delete(path) catch {};
                }
            }
        }

        if (c.slots.len == 0) return;
        const file = c.files.open(pages_file_path, .never) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        c.file = file;

        const file_len = file.length() catch 0;
        const usable_slots: u32 = @intCast(@min(
            file_len / slot_stride,
            (c.max_bytes -| c.index_bytes_used) / slot_stride,
        ));
        var buf: [slot_stride]u8 = undefined;
        var slot_idx: u32 = 0;
        while (slot_idx < usable_slots) : (slot_idx += 1) {
            const offset = @as(u64, slot_idx) * slot_stride;
            const n = file.read(&buf, offset) catch break;
            if (n != slot_stride) break;
            if (decodeSlot(&buf)) |parsed| {
                if (!c.page_map.contains(parsed.key)) {
                    try c.page_map.put(c.gpa, parsed.key, slot_idx);
                    c.slots[slot_idx] = .{ .key = parsed.key, .used = false };
                }
            }
        }
        c.written_slots = usable_slots;
    }

    /// Reads a cached page if present and valid. Corrupt or missing entries return `false`.
    pub fn getPage(
        c: *DiskCache,
        epoch: u64,
        seq: u64,
        layer_slot: u32,
        expected_crc: u32,
        out_page: *Page,
    ) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.slots.len == 0) {
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        }

        const key: PageKey = .{ .epoch = epoch, .seq = seq, .slot = layer_slot };
        const cache_slot = c.page_map.get(key) orelse {
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        };
        const file = c.file orelse {
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        };

        var buf: [slot_stride]u8 = undefined;
        const offset = @as(u64, cache_slot) * slot_stride;
        const n = file.read(&buf, offset) catch {
            c.evictSlotLocked(cache_slot);
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        };
        if (n != slot_stride) {
            c.evictSlotLocked(cache_slot);
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        }
        const parsed = decodeSlot(&buf) orelse {
            c.evictSlotLocked(cache_slot);
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        };
        if (!std.meta.eql(parsed.key, key) or parsed.page_crc != expected_crc) {
            c.evictSlotLocked(cache_slot);
            if (c.metrics) |m| m.recordCachePageMiss();
            return false;
        }
        @memcpy(&out_page.bytes, buf[slot_header_len..][0..page_size]);
        c.slots[cache_slot].used = true;
        if (c.metrics) |m| m.recordCachePageHit();
        return true;
    }

    /// Stores a page in the cache. Cache write errors are ignored so reads never fail.
    pub fn putPage(
        c: *DiskCache,
        epoch: u64,
        seq: u64,
        layer_slot: u32,
        page_crc: u32,
        page: *const Page,
    ) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.slots.len == 0) return;

        const key: PageKey = .{ .epoch = epoch, .seq = seq, .slot = layer_slot };
        if (c.page_map.contains(key)) return;

        const cache_slot = c.allocSlotLocked() orelse return;
        const file = c.ensurePagesFileLocked() orelse return;

        var buf: [slot_stride]u8 = undefined;
        encodeSlot(&buf, key, page_crc, &page.bytes);
        file.write(&buf, @as(u64, cache_slot) * slot_stride) catch return;

        c.page_map.put(c.gpa, key, cache_slot) catch return;
        c.slots[cache_slot] = .{ .key = key, .used = true };
    }

    /// Reads and verifies a cached layer index, returning null on miss or corruption.
    pub fn getIndex(
        c: *DiskCache,
        gpa: Allocator,
        epoch: u64,
        seq: u64,
        expected_count: ?u32,
    ) ?[]format.LayerIndexEntry {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.max_bytes == 0) {
            if (c.metrics) |m| m.recordCacheIndexMiss();
            return null;
        }

        var path_buf: [64]u8 = undefined;
        const path = indexPath(&path_buf, .{ .epoch = epoch, .seq = seq });
        const bytes = c.files.readAlloc(gpa, path) catch {
            if (c.metrics) |m| m.recordCacheIndexMiss();
            return null;
        };
        defer gpa.free(bytes);
        const decoded = format.decodeLayerIndex(gpa, bytes, expected_count) catch {
            c.files.delete(path) catch {};
            if (c.index_files.fetchRemove(.{ .epoch = epoch, .seq = seq })) |removed| {
                c.index_bytes_used -|= removed.value;
            }
            if (c.metrics) |m| m.recordCacheIndexMiss();
            return null;
        };
        if (c.metrics) |m| m.recordCacheIndexHit();
        return decoded;
    }

    /// Stores encoded layer index bytes within the cache budget.
    pub fn putIndex(c: *DiskCache, epoch: u64, seq: u64, index_bytes: []const u8) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.max_bytes == 0 or index_bytes.len > c.max_bytes) return;

        const key: LayerKey = .{ .epoch = epoch, .seq = seq };
        if (c.index_files.contains(key)) return;

        while (c.index_bytes_used + index_bytes.len + @as(u64, c.written_slots) * slot_stride > c.max_bytes) {
            if (c.index_order.items.len > 0) {
                const old = c.index_order.orderedRemove(0);
                if (c.index_files.fetchRemove(old)) |removed| {
                    c.index_bytes_used -|= removed.value;
                    var old_buf: [64]u8 = undefined;
                    c.files.delete(indexPath(&old_buf, old)) catch {};
                }
            } else {
                // Shrink page slots only if none are allocated yet; otherwise skip disk-caching this index.
                return;
            }
        }

        c.files.makePath(directory) catch return;
        var path_buf: [64]u8 = undefined;
        const path = indexPath(&path_buf, key);
        c.files.replace(path, index_bytes) catch return;
        c.index_files.put(c.gpa, key, index_bytes.len) catch return;
        c.index_order.append(c.gpa, key) catch {
            _ = c.index_files.remove(key);
            c.files.delete(path) catch {};
            return;
        };
        c.index_bytes_used += index_bytes.len;
    }

    /// Total bytes stored on disk by the cache.
    pub fn diskBytes(c: *DiskCache) u64 {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return @as(u64, c.written_slots) * slot_stride + c.index_bytes_used;
    }

    fn ensurePagesFileLocked(c: *DiskCache) ?files_mod.File {
        if (c.file) |f| return f;
        c.files.makePath(directory) catch return null;
        const f = c.files.open(pages_file_path, .if_missing) catch return null;
        c.file = f;
        return f;
    }

    fn evictSlotLocked(c: *DiskCache, cache_slot: u32) void {
        if (c.slots[cache_slot].key) |old_key| {
            _ = c.page_map.remove(old_key);
            if (c.metrics) |m| m.recordCacheEviction();
        }
        c.slots[cache_slot] = .{};
    }

    fn allocSlotLocked(c: *DiskCache) ?u32 {
        // Reuse any empty slot first.
        for (c.slots[0..c.written_slots], 0..) |slot, i| {
            if (slot.key == null) return @intCast(i);
        }
        // Grow pages.bin if within budget.
        const max_allowed_slots = (c.max_bytes -| c.index_bytes_used) / slot_stride;
        if (c.written_slots < c.slots.len and c.written_slots < max_allowed_slots) {
            const idx = c.written_slots;
            c.written_slots += 1;
            return idx;
        }
        if (c.written_slots == 0) return null;
        // Clock sweep.
        while (true) {
            const idx = c.hand % c.written_slots;
            c.hand = (idx + 1) % c.written_slots;
            if (!c.slots[idx].used) {
                c.evictSlotLocked(idx);
                return idx;
            }
            c.slots[idx].used = false;
        }
    }

    fn encodeSlot(buf: *[slot_stride]u8, key: PageKey, page_crc: u32, page_bytes: *const [page_size]u8) void {
        var e: encoding.Encoder = .{ .buffer = buf[0..slot_header_len] };
        e.raw(slot_magic);
        e.int(u64, key.epoch);
        e.int(u64, key.seq);
        e.int(u32, key.slot);
        e.int(u32, page_crc);
        e.int(u32, encoding.crc32c(e.written()));
        std.debug.assert(e.len == slot_header_len);
        @memcpy(buf[slot_header_len..][0..page_size], page_bytes);
    }

    fn decodeSlot(buf: *const [slot_stride]u8) ?struct { key: PageKey, page_crc: u32 } {
        if (!std.mem.startsWith(u8, buf, slot_magic)) return null;
        const header_crc = std.mem.readInt(u32, buf[slot_header_len - 4 ..][0..4], .little);
        if (encoding.crc32c(buf[0 .. slot_header_len - 4]) != header_crc) return null;

        var d: encoding.Decoder = .{ .buffer = buf[0 .. slot_header_len - 4], .pos = slot_magic.len };
        const epoch = d.int(u64) catch return null;
        const seq = d.int(u64) catch return null;
        const slot = d.int(u32) catch return null;
        const page_crc = d.int(u32) catch return null;
        if (encoding.crc32c(buf[slot_header_len..][0..page_size]) != page_crc) return null;
        return .{ .key = .{ .epoch = epoch, .seq = seq, .slot = slot }, .page_crc = page_crc };
    }

    fn indexPath(buf: *[64]u8, key: LayerKey) []const u8 {
        return std.fmt.bufPrint(buf, directory ++ "/idx-{x:0>16}-{x:0>16}", .{ key.epoch, key.seq }) catch unreachable;
    }

    fn parseIndexName(name: []const u8) ?LayerKey {
        const rest = std.mem.cutPrefix(u8, name, "idx-") orelse return null;
        if (rest.len != 16 + 1 + 16 or rest[16] != '-') return null;
        const epoch = std.fmt.parseInt(u64, rest[0..16], 16) catch return null;
        const seq = std.fmt.parseInt(u64, rest[17..33], 16) catch return null;
        return .{ .epoch = epoch, .seq = seq };
    }
};

const testing = std.testing;
const Sim = @import("../sim.zig").Sim;

test "disk cache bounds size and survives deletion or corruption" {
    var sim: Sim = .init(testing.allocator, 1);
    defer sim.deinit();
    const files = sim.files();

    // Capacity for exactly 3 page slots.
    const max_bytes: u64 = 3 * slot_stride;
    var cache: DiskCache = try .init(testing.allocator, sim.io(), files, max_bytes);
    defer cache.deinit();

    var p1: Page = undefined;
    p1.init(1);
    _ = p1.insert("page-one");
    p1.seal(1);
    const crc1 = encoding.crc32c(&p1.bytes);

    var p2: Page = undefined;
    p2.init(1);
    _ = p2.insert("page-two");
    p2.seal(2);
    const crc2 = encoding.crc32c(&p2.bytes);

    var p3: Page = undefined;
    p3.init(1);
    _ = p3.insert("page-three");
    p3.seal(3);
    const crc3 = encoding.crc32c(&p3.bytes);

    var p4: Page = undefined;
    p4.init(1);
    _ = p4.insert("page-four");
    p4.seal(4);
    const crc4 = encoding.crc32c(&p4.bytes);

    cache.putPage(1, 1, 0, crc1, &p1);
    cache.putPage(1, 1, 1, crc2, &p2);
    cache.putPage(1, 1, 2, crc3, &p3);
    try testing.expectEqual(max_bytes, cache.diskBytes());

    // Inserting a 4th page evicts one of the 3 slots without growing past max_bytes.
    cache.putPage(1, 1, 3, crc4, &p4);
    try testing.expect(cache.diskBytes() <= max_bytes);

    var out: Page = undefined;
    try testing.expect(cache.getPage(1, 1, 3, crc4, &out));
    try testing.expectEqualSlices(u8, &p4.bytes, &out.bytes);

    // Corrupting the cached slot on disk is detected and returns a cache miss.
    {
        const f = try files.open(pages_file_path, .never);
        defer f.close();
        var one: [1]u8 = undefined;
        _ = try f.read(&one, slot_header_len + 10);
        try f.write(&.{one[0] ^ 0xff}, slot_header_len + 10);
    }
    var hits: usize = 0;
    if (cache.getPage(1, 1, 0, crc1, &out)) hits += 1;
    if (cache.getPage(1, 1, 1, crc2, &out)) hits += 1;
    if (cache.getPage(1, 1, 2, crc3, &out)) hits += 1;
    if (cache.getPage(1, 1, 3, crc4, &out)) hits += 1;
    try testing.expectEqual(2, hits);

    // Reopening the cache from disk recovers the remaining uncorrupted entries.
    cache.deinit();
    cache = try .init(testing.allocator, sim.io(), files, max_bytes);
    var reopen_hits: usize = 0;
    if (cache.getPage(1, 1, 0, crc1, &out)) reopen_hits += 1;
    if (cache.getPage(1, 1, 1, crc2, &out)) reopen_hits += 1;
    if (cache.getPage(1, 1, 2, crc3, &out)) reopen_hits += 1;
    if (cache.getPage(1, 1, 3, crc4, &out)) reopen_hits += 1;
    try testing.expectEqual(2, reopen_hits);

    // Deleting the cache file is harmless.
    cache.deinit();
    try files.delete(pages_file_path);
    cache = try .init(testing.allocator, sim.io(), files, max_bytes);
    try testing.expect(!cache.getPage(1, 1, 3, crc4, &out));
}
