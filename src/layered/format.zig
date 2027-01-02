//! On-bucket binary formats and object keys for S3 page storage.
//!
//! Every object is immutable except `manifest`, which is replaced only by conditional write.
//! Every persistent structure carries a magic tag, a format version, and CRC32C checksums.

const std = @import("std");
const Allocator = std.mem.Allocator;
const encoding = @import("../encoding.zig");
const page_mod = @import("../page.zig");
const Lsn = page_mod.Lsn;
const page_size = page_mod.size;
const page_store = @import("../page_store.zig");
const Fork = page_store.Fork;
const PageId = page_store.PageId;
const Relation = page_store.Relation;
const Xid = @import("../transactions.zig").Xid;

pub const Error = error{
    Corrupt,
    UnsupportedVersion,
    OutOfMemory,
};

pub const format_version: u32 = 1;

pub const manifest_key = "manifest";
pub const epochs_key = "epochs";
pub const max_branch_name_len = 63;

pub fn isValidBranchName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_branch_name_len) return false;
    if (std.mem.eql(u8, name, "main")) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

pub fn branchManifestKey(buffer: *[128]u8, branch: ?[]const u8) []const u8 {
    const b = branch orelse return manifest_key;
    std.debug.assert(isValidBranchName(b));
    return std.fmt.bufPrint(buffer, "branches/{s}/manifest", .{b}) catch unreachable;
}

pub fn parseBranchManifestKey(key: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, key, "branches/") orelse return null;
    const branch = std.mem.cutSuffix(u8, rest, "/manifest") orelse return null;
    if (!isValidBranchName(branch)) return null;
    return branch;
}

pub fn historyPrefix(buffer: *[128]u8, branch: ?[]const u8) []const u8 {
    const b = branch orelse return "history/";
    std.debug.assert(isValidBranchName(b));
    return std.fmt.bufPrint(buffer, "branches/{s}/history/", .{b}) catch unreachable;
}

pub fn historyKey(buffer: *[192]u8, branch: ?[]const u8, epoch: u64, generation: u64) []const u8 {
    if (branch) |b| {
        std.debug.assert(isValidBranchName(b));
        return std.fmt.bufPrint(buffer, "branches/{s}/history/{x:0>16}-{x:0>16}", .{ b, epoch, generation }) catch unreachable;
    }
    return std.fmt.bufPrint(buffer, "history/{x:0>16}-{x:0>16}", .{ epoch, generation }) catch unreachable;
}

pub fn parseHistoryKey(key: []const u8) ?struct { branch: ?[]const u8, epoch: u64, generation: u64 } {
    var branch: ?[]const u8 = null;
    var tail: []const u8 = undefined;
    if (std.mem.cutPrefix(u8, key, "history/")) |rest| {
        tail = rest;
    } else if (std.mem.cutPrefix(u8, key, "branches/")) |rest| {
        const sep = std.mem.indexOf(u8, rest, "/history/") orelse return null;
        const b = rest[0..sep];
        if (!isValidBranchName(b)) return null;
        branch = b;
        tail = rest[sep + "/history/".len ..];
    } else {
        return null;
    }
    if (tail.len != 16 + 1 + 16 or tail[16] != '-') return null;
    const epoch = std.fmt.parseInt(u64, tail[0..16], 16) catch return null;
    const generation = std.fmt.parseInt(u64, tail[17..33], 16) catch return null;
    return .{ .branch = branch, .epoch = epoch, .generation = generation };
}

pub fn layerKey(buffer: *[48]u8, epoch: u64, seq: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "layers/{x:0>16}-{x:0>16}", .{ epoch, seq }) catch unreachable;
}

pub fn parseLayerKey(key: []const u8) ?struct { epoch: u64, seq: u64 } {
    const rest = std.mem.cutPrefix(u8, key, "layers/") orelse return null;
    if (rest.len != 16 + 1 + 16 or rest[16] != '-') return null;
    const epoch = std.fmt.parseInt(u64, rest[0..16], 16) catch return null;
    const seq = std.fmt.parseInt(u64, rest[17..33], 16) catch return null;
    return .{ .epoch = epoch, .seq = seq };
}

pub fn walKey(buffer: *[64]u8, epoch: u64, start_lsn: Lsn, end_lsn: Lsn) []const u8 {
    return std.fmt.bufPrint(buffer, "wal/{x:0>16}-{x:0>16}-{x:0>16}", .{ epoch, start_lsn, end_lsn }) catch unreachable;
}

pub fn parseWalKey(key: []const u8) ?struct { epoch: u64, start_lsn: Lsn, end_lsn: Lsn } {
    const rest = std.mem.cutPrefix(u8, key, "wal/") orelse return null;
    if (rest.len != 16 + 1 + 16 + 1 + 16 or rest[16] != '-' or rest[33] != '-') return null;
    const epoch = std.fmt.parseInt(u64, rest[0..16], 16) catch return null;
    const start_lsn = std.fmt.parseInt(u64, rest[17..33], 16) catch return null;
    const end_lsn = std.fmt.parseInt(u64, rest[34..50], 16) catch return null;
    return .{ .epoch = epoch, .start_lsn = start_lsn, .end_lsn = end_lsn };
}

pub fn xactKey(buffer: *[48]u8, epoch: u64, seq: u64, index: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "xact/{x:0>16}-{x:0>16}-{x:0>8}", .{ epoch, seq, index }) catch unreachable;
}

pub fn parseXactKey(key: []const u8) ?struct { epoch: u64, seq: u64, index: u32 } {
    const rest = std.mem.cutPrefix(u8, key, "xact/") orelse return null;
    if (rest.len != 16 + 1 + 16 + 1 + 8 or rest[16] != '-' or rest[33] != '-') return null;
    const epoch = std.fmt.parseInt(u64, rest[0..16], 16) catch return null;
    const seq = std.fmt.parseInt(u64, rest[17..33], 16) catch return null;
    const index = std.fmt.parseInt(u32, rest[34..42], 16) catch return null;
    return .{ .epoch = epoch, .seq = seq, .index = index };
}

// -----------------------------------------------------------------------------
// Manifest
// -----------------------------------------------------------------------------

pub const Truncation = struct {
    blocks: u32,
    seq: u64,
};

pub const RelationEntry = struct {
    relation: Relation,
    blocks: u32,
    created_seq: u64,
    truncations: []const Truncation = &.{},
};

pub const LayerEntry = struct {
    epoch: u64,
    seq: u64,
    min_lsn: Lsn,
    max_lsn: Lsn,
    page_count: u32,
    object_size: u64,
    index_offset: u64,
    index_len: u32,
};

pub const WalEntry = struct {
    epoch: u64,
    start_lsn: Lsn,
    end_lsn: Lsn,
};

pub const XactEntry = struct {
    index: u32,
    epoch: u64,
    seq: u64,
};

pub const Manifest = struct {
    system_id: u64,
    epoch: u64,
    generation: u64,
    next_seq: u64,
    checkpoint_lsn: Lsn,
    wal_end_lsn: Lsn,
    next_xid: Xid,
    relations: []const RelationEntry = &.{},
    layers: []const LayerEntry = &.{},
    wal_objects: []const WalEntry = &.{},
    xact_objects: []const XactEntry = &.{},

    const magic = "DGRSMNF\x01";

    pub fn deinit(m: *Manifest, gpa: Allocator) void {
        for (m.relations) |rel| gpa.free(rel.truncations);
        gpa.free(m.relations);
        gpa.free(m.layers);
        gpa.free(m.wal_objects);
        gpa.free(m.xact_objects);
        m.* = undefined;
    }

    pub fn clone(m: Manifest, gpa: Allocator) Allocator.Error!Manifest {
        const encoded = try m.encode(gpa);
        defer gpa.free(encoded);
        return decode(gpa, encoded) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt, error.UnsupportedVersion => unreachable,
        };
    }

    pub fn encode(m: Manifest, gpa: Allocator) Allocator.Error![]u8 {
        var size: usize = magic.len + 4 + 8 * 7 + 4 * 4 + 4;
        for (m.relations) |rel| {
            size += 4 + 1 + 4 + 8 + 4 + rel.truncations.len * (4 + 8);
        }
        size += m.layers.len * (8 * 6 + 4 * 2);
        size += m.wal_objects.len * (8 * 3);
        size += m.xact_objects.len * (4 + 8 * 2);

        const buf = try gpa.alloc(u8, size);
        errdefer gpa.free(buf);
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, m.system_id);
        e.int(u64, m.epoch);
        e.int(u64, m.generation);
        e.int(u64, m.next_seq);
        e.int(u64, m.checkpoint_lsn);
        e.int(u64, m.wal_end_lsn);
        e.int(u64, m.next_xid);

        e.int(u32, @intCast(m.relations.len));
        for (m.relations) |rel| {
            e.int(u32, rel.relation.id);
            e.int(u8, @intFromEnum(rel.relation.fork));
            e.int(u32, rel.blocks);
            e.int(u64, rel.created_seq);
            e.int(u32, @intCast(rel.truncations.len));
            for (rel.truncations) |t| {
                e.int(u32, t.blocks);
                e.int(u64, t.seq);
            }
        }

        e.int(u32, @intCast(m.layers.len));
        for (m.layers) |layer| {
            e.int(u64, layer.epoch);
            e.int(u64, layer.seq);
            e.int(u64, layer.min_lsn);
            e.int(u64, layer.max_lsn);
            e.int(u32, layer.page_count);
            e.int(u64, layer.object_size);
            e.int(u64, layer.index_offset);
            e.int(u32, layer.index_len);
        }

        e.int(u32, @intCast(m.wal_objects.len));
        for (m.wal_objects) |wal| {
            e.int(u64, wal.epoch);
            e.int(u64, wal.start_lsn);
            e.int(u64, wal.end_lsn);
        }

        e.int(u32, @intCast(m.xact_objects.len));
        for (m.xact_objects) |xact| {
            e.int(u32, xact.index);
            e.int(u64, xact.epoch);
            e.int(u64, xact.seq);
        }

        e.int(u32, encoding.crc32c(e.written()));
        std.debug.assert(e.len == size);
        return buf;
    }

    pub fn decode(gpa: Allocator, bytes: []const u8) Error!Manifest {
        if (bytes.len < magic.len + 4 + 4) return error.Corrupt;
        if (!std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;

        const payload = bytes[0 .. bytes.len - 4];
        const expected_crc = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
        if (encoding.crc32c(payload) != expected_crc) return error.Corrupt;

        var d: encoding.Decoder = .{ .buffer = payload, .pos = magic.len + 4 };
        const system_id = d.int(u64) catch return error.Corrupt;
        const epoch = d.int(u64) catch return error.Corrupt;
        const generation = d.int(u64) catch return error.Corrupt;
        const next_seq = d.int(u64) catch return error.Corrupt;
        const checkpoint_lsn = d.int(u64) catch return error.Corrupt;
        const wal_end_lsn = d.int(u64) catch return error.Corrupt;
        const next_xid = d.int(u64) catch return error.Corrupt;

        const rel_count = d.int(u32) catch return error.Corrupt;
        if (rel_count > d.remaining() / (4 + 1 + 4 + 8 + 4)) return error.Corrupt;
        var relations = try gpa.alloc(RelationEntry, rel_count);
        var rel_init: usize = 0;
        errdefer {
            for (relations[0..rel_init]) |rel| gpa.free(rel.truncations);
            gpa.free(relations);
        }
        for (0..rel_count) |i| {
            const rel_id = d.int(u32) catch return error.Corrupt;
            const fork_raw = d.int(u8) catch return error.Corrupt;
            const fork = std.enums.fromInt(Fork, fork_raw) orelse return error.Corrupt;
            const blocks = d.int(u32) catch return error.Corrupt;
            const created_seq = d.int(u64) catch return error.Corrupt;
            const trunc_count = d.int(u32) catch return error.Corrupt;
            if (trunc_count > d.remaining() / (4 + 8)) return error.Corrupt;
            const truncs = try gpa.alloc(Truncation, trunc_count);
            errdefer gpa.free(truncs);
            for (truncs) |*t| {
                t.* = .{
                    .blocks = d.int(u32) catch return error.Corrupt,
                    .seq = d.int(u64) catch return error.Corrupt,
                };
            }
            relations[i] = .{
                .relation = .{ .id = rel_id, .fork = fork },
                .blocks = blocks,
                .created_seq = created_seq,
                .truncations = truncs,
            };
            rel_init += 1;
        }

        const layer_count = d.int(u32) catch return error.Corrupt;
        if (layer_count > d.remaining() / (8 * 6 + 4 * 2)) return error.Corrupt;
        const layers = try gpa.alloc(LayerEntry, layer_count);
        errdefer gpa.free(layers);
        for (layers) |*layer| {
            layer.* = .{
                .epoch = d.int(u64) catch return error.Corrupt,
                .seq = d.int(u64) catch return error.Corrupt,
                .min_lsn = d.int(u64) catch return error.Corrupt,
                .max_lsn = d.int(u64) catch return error.Corrupt,
                .page_count = d.int(u32) catch return error.Corrupt,
                .object_size = d.int(u64) catch return error.Corrupt,
                .index_offset = d.int(u64) catch return error.Corrupt,
                .index_len = d.int(u32) catch return error.Corrupt,
            };
        }

        const wal_count = d.int(u32) catch return error.Corrupt;
        if (wal_count > d.remaining() / (8 * 3)) return error.Corrupt;
        const wal_objects = try gpa.alloc(WalEntry, wal_count);
        errdefer gpa.free(wal_objects);
        for (wal_objects) |*wal| {
            wal.* = .{
                .epoch = d.int(u64) catch return error.Corrupt,
                .start_lsn = d.int(u64) catch return error.Corrupt,
                .end_lsn = d.int(u64) catch return error.Corrupt,
            };
        }

        const xact_count = d.int(u32) catch return error.Corrupt;
        if (xact_count > d.remaining() / (4 + 8 * 2)) return error.Corrupt;
        const xact_objects = try gpa.alloc(XactEntry, xact_count);
        errdefer gpa.free(xact_objects);
        for (xact_objects) |*xact| {
            xact.* = .{
                .index = d.int(u32) catch return error.Corrupt,
                .epoch = d.int(u64) catch return error.Corrupt,
                .seq = d.int(u64) catch return error.Corrupt,
            };
        }

        if (d.remaining() != 0) return error.Corrupt;
        return .{
            .system_id = system_id,
            .epoch = epoch,
            .generation = generation,
            .next_seq = next_seq,
            .checkpoint_lsn = checkpoint_lsn,
            .wal_end_lsn = wal_end_lsn,
            .next_xid = next_xid,
            .relations = relations,
            .layers = layers,
            .wal_objects = wal_objects,
            .xact_objects = xact_objects,
        };
    }
};

// -----------------------------------------------------------------------------
// Layer file format
// -----------------------------------------------------------------------------

pub const LayerHeader = struct {
    system_id: u64,
    epoch: u64,
    seq: u64,
    page_count: u32,

    pub const len = 40;
    const magic = "DGRSLYR\x01";

    pub fn encode(h: LayerHeader, buf: *[len]u8) void {
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, h.system_id);
        e.int(u64, h.epoch);
        e.int(u64, h.seq);
        e.int(u32, h.page_count);
        std.debug.assert(e.len == len);
    }

    pub fn decode(bytes: []const u8) Error!LayerHeader {
        if (bytes.len < len or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        var d: encoding.Decoder = .{ .buffer = bytes, .pos = magic.len };
        const version = d.int(u32) catch return error.Corrupt;
        if (version != format_version) return error.UnsupportedVersion;
        return .{
            .system_id = d.int(u64) catch return error.Corrupt,
            .epoch = d.int(u64) catch return error.Corrupt,
            .seq = d.int(u64) catch return error.Corrupt,
            .page_count = d.int(u32) catch return error.Corrupt,
        };
    }
};

pub const LayerIndexEntry = struct {
    id: PageId,
    slot: u32,
    crc32c: u32,

    pub const len = 20;

    pub fn encode(entry: LayerIndexEntry, buf: *[len]u8) void {
        var e: encoding.Encoder = .{ .buffer = buf };
        e.int(u32, entry.id.relation.id);
        e.int(u8, @intFromEnum(entry.id.relation.fork));
        e.raw(&.{ 0, 0, 0 });
        e.int(u32, entry.id.block);
        e.int(u32, entry.slot);
        e.int(u32, entry.crc32c);
        std.debug.assert(e.len == len);
    }

    pub fn decode(bytes: []const u8) Error!LayerIndexEntry {
        if (bytes.len != len) return error.Corrupt;
        var d: encoding.Decoder = .{ .buffer = bytes };
        const rel_id = d.int(u32) catch return error.Corrupt;
        const fork_raw = d.int(u8) catch return error.Corrupt;
        const fork = std.enums.fromInt(Fork, fork_raw) orelse return error.Corrupt;
        const reserved = d.raw(3) catch return error.Corrupt;
        if (!std.mem.allEqual(u8, reserved, 0)) return error.Corrupt;
        const block = d.int(u32) catch return error.Corrupt;
        const slot = d.int(u32) catch return error.Corrupt;
        const crc = d.int(u32) catch return error.Corrupt;
        return .{
            .id = .{ .relation = .{ .id = rel_id, .fork = fork }, .block = block },
            .slot = slot,
            .crc32c = crc,
        };
    }

    pub fn order(_: void, a: LayerIndexEntry, b: LayerIndexEntry) std.math.Order {
        return comparePageId(a.id, b.id);
    }

    pub fn comparePageId(a: PageId, b: PageId) std.math.Order {
        if (a.relation.id != b.relation.id) return std.math.order(a.relation.id, b.relation.id);
        const fa = @intFromEnum(a.relation.fork);
        const fb = @intFromEnum(b.relation.fork);
        if (fa != fb) return std.math.order(fa, fb);
        return std.math.order(a.block, b.block);
    }
};

pub const LayerFooter = struct {
    index_offset: u64,
    index_len: u32,
    page_count: u32,

    pub const len = 32;
    const magic = "DGRSLRF\x01";

    pub fn encode(f: LayerFooter, buf: *[len]u8) void {
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, f.index_offset);
        e.int(u32, f.index_len);
        e.int(u32, f.page_count);
        e.int(u32, encoding.crc32c(e.written()));
        std.debug.assert(e.len == len);
    }

    pub fn decode(bytes: []const u8) Error!LayerFooter {
        if (bytes.len != len or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;
        if (encoding.crc32c(bytes[0 .. len - 4]) != std.mem.readInt(u32, bytes[len - 4 ..][0..4], .little)) {
            return error.Corrupt;
        }
        var d: encoding.Decoder = .{ .buffer = bytes[0 .. len - 4], .pos = magic.len + 4 };
        return .{
            .index_offset = d.int(u64) catch return error.Corrupt,
            .index_len = d.int(u32) catch return error.Corrupt,
            .page_count = d.int(u32) catch return error.Corrupt,
        };
    }
};

pub fn encodeLayerIndex(gpa: Allocator, entries: []const LayerIndexEntry) Allocator.Error![]u8 {
    const buf = try gpa.alloc(u8, entries.len * LayerIndexEntry.len + 4);
    for (entries, 0..) |entry, i| {
        entry.encode(buf[i * LayerIndexEntry.len ..][0..LayerIndexEntry.len]);
    }
    const crc = encoding.crc32c(buf[0 .. entries.len * LayerIndexEntry.len]);
    std.mem.writeInt(u32, buf[entries.len * LayerIndexEntry.len ..][0..4], crc, .little);
    return buf;
}

pub fn decodeLayerIndex(gpa: Allocator, bytes: []const u8, expected_count: ?u32) Error![]LayerIndexEntry {
    if (bytes.len < 4 or (bytes.len - 4) % LayerIndexEntry.len != 0) return error.Corrupt;
    const count = (bytes.len - 4) / LayerIndexEntry.len;
    if (expected_count) |expected| if (count != expected) return error.Corrupt;
    const data = bytes[0 .. bytes.len - 4];
    const stored_crc = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
    if (encoding.crc32c(data) != stored_crc) return error.Corrupt;

    const entries = try gpa.alloc(LayerIndexEntry, count);
    errdefer gpa.free(entries);
    for (entries, 0..) |*entry, i| {
        entry.* = try LayerIndexEntry.decode(data[i * LayerIndexEntry.len ..][0..LayerIndexEntry.len]);
        if (i > 0 and LayerIndexEntry.comparePageId(entries[i - 1].id, entry.id) != .lt) {
            return error.Corrupt;
        }
    }
    return entries;
}

pub fn pageOffsetInLayer(slot: u32) u64 {
    return LayerHeader.len + @as(u64, slot) * page_size;
}

// -----------------------------------------------------------------------------
// WAL object format
// -----------------------------------------------------------------------------

pub const WalObject = struct {
    system_id: u64,
    epoch: u64,
    start_lsn: Lsn,
    end_lsn: Lsn,
    data: []const u8,

    pub const header_len = 52;
    const magic = "DGRSWAL\x01";

    pub fn encode(obj: WalObject, gpa: Allocator) Allocator.Error![]u8 {
        std.debug.assert(obj.end_lsn >= obj.start_lsn);
        std.debug.assert(obj.data.len == obj.end_lsn - obj.start_lsn);
        const buf = try gpa.alloc(u8, header_len + obj.data.len);
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, obj.system_id);
        e.int(u64, obj.epoch);
        e.int(u64, obj.start_lsn);
        e.int(u64, obj.end_lsn);
        e.int(u32, encoding.crc32c(obj.data));
        e.int(u32, encoding.crc32c(e.written()));
        std.debug.assert(e.len == header_len);
        e.raw(obj.data);
        return buf;
    }

    /// Borrows `data` from `bytes`.
    pub fn decode(bytes: []const u8) Error!WalObject {
        if (bytes.len < header_len or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;
        const expected_header_crc = std.mem.readInt(u32, bytes[header_len - 4 ..][0..4], .little);
        if (encoding.crc32c(bytes[0 .. header_len - 4]) != expected_header_crc) return error.Corrupt;

        var d: encoding.Decoder = .{ .buffer = bytes[0 .. header_len - 4], .pos = magic.len + 4 };
        const system_id = d.int(u64) catch return error.Corrupt;
        const epoch = d.int(u64) catch return error.Corrupt;
        const start_lsn = d.int(u64) catch return error.Corrupt;
        const end_lsn = d.int(u64) catch return error.Corrupt;
        const data_crc = d.int(u32) catch return error.Corrupt;
        if (end_lsn < start_lsn) return error.Corrupt;
        const data = bytes[header_len..];
        if (data.len != end_lsn - start_lsn) return error.Corrupt;
        if (encoding.crc32c(data) != data_crc) return error.Corrupt;

        return .{
            .system_id = system_id,
            .epoch = epoch,
            .start_lsn = start_lsn,
            .end_lsn = end_lsn,
            .data = data,
        };
    }
};

// -----------------------------------------------------------------------------
// CommitLog (xact) object format
// -----------------------------------------------------------------------------

pub const XactObject = struct {
    system_id: u64,
    index: u32,
    data: []const u8,

    pub const header_len = 24;
    const magic = "DGRSXCT\x01";

    pub fn encode(obj: XactObject, gpa: Allocator) Allocator.Error![]u8 {
        const buf = try gpa.alloc(u8, header_len + obj.data.len + 4);
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, obj.system_id);
        e.int(u32, obj.index);
        std.debug.assert(e.len == header_len);
        e.raw(obj.data);
        e.int(u32, encoding.crc32c(e.written()));
        return buf;
    }

    pub fn decode(bytes: []const u8) Error!XactObject {
        if (bytes.len < header_len + 4 or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;
        const payload = bytes[0 .. bytes.len - 4];
        const expected_crc = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
        if (encoding.crc32c(payload) != expected_crc) return error.Corrupt;

        var d: encoding.Decoder = .{ .buffer = payload, .pos = magic.len + 4 };
        const system_id = d.int(u64) catch return error.Corrupt;
        const index = d.int(u32) catch return error.Corrupt;
        return .{
            .system_id = system_id,
            .index = index,
            .data = payload[header_len..],
        };
    }
};

// -----------------------------------------------------------------------------
// Bucket-wide epoch counter & PITR history snapshots
// -----------------------------------------------------------------------------

pub const EpochCounter = struct {
    system_id: u64,
    max_epoch: u64,

    pub const len = 32;
    const magic = "DGRSEPC\x01";

    pub fn encode(c: EpochCounter, buf: *[len]u8) void {
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(u64, c.system_id);
        e.int(u64, c.max_epoch);
        e.int(u32, encoding.crc32c(e.written()));
        std.debug.assert(e.len == len);
    }

    pub fn decode(bytes: []const u8) Error!EpochCounter {
        if (bytes.len != len or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;
        if (encoding.crc32c(bytes[0 .. len - 4]) != std.mem.readInt(u32, bytes[len - 4 ..][0..4], .little)) {
            return error.Corrupt;
        }
        var d: encoding.Decoder = .{ .buffer = bytes[0 .. len - 4], .pos = magic.len + 4 };
        return .{
            .system_id = d.int(u64) catch return error.Corrupt,
            .max_epoch = d.int(u64) catch return error.Corrupt,
        };
    }
};

pub const HistorySnapshot = struct {
    timestamp_ns: i64,
    manifest: Manifest,

    pub const header_len = 24;
    const magic = "DGRSHST\x01";

    pub fn deinit(h: *HistorySnapshot, gpa: Allocator) void {
        h.manifest.deinit(gpa);
        h.* = undefined;
    }

    pub fn encode(h: HistorySnapshot, gpa: Allocator) Allocator.Error![]u8 {
        const manifest_bytes = try h.manifest.encode(gpa);
        defer gpa.free(manifest_bytes);

        const buf = try gpa.alloc(u8, header_len + manifest_bytes.len + 4);
        var e: encoding.Encoder = .{ .buffer = buf };
        e.raw(magic);
        e.int(u32, format_version);
        e.int(i64, h.timestamp_ns);
        e.int(u32, @intCast(manifest_bytes.len));
        std.debug.assert(e.len == header_len);
        e.raw(manifest_bytes);
        e.int(u32, encoding.crc32c(e.written()));
        return buf;
    }

    pub fn decode(gpa: Allocator, bytes: []const u8) Error!HistorySnapshot {
        if (bytes.len < header_len + 4 or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;
        const payload = bytes[0 .. bytes.len - 4];
        const expected_crc = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
        if (encoding.crc32c(payload) != expected_crc) return error.Corrupt;

        var d: encoding.Decoder = .{ .buffer = payload, .pos = magic.len + 4 };
        const timestamp_ns = d.int(i64) catch return error.Corrupt;
        const manifest_len = d.int(u32) catch return error.Corrupt;
        if (d.remaining() != manifest_len) return error.Corrupt;
        const manifest_slice = d.raw(manifest_len) catch return error.Corrupt;
        return .{
            .timestamp_ns = timestamp_ns,
            .manifest = try Manifest.decode(gpa, manifest_slice),
        };
    }
};

// -----------------------------------------------------------------------------
// Tests (including golden files)
// -----------------------------------------------------------------------------

const testing = std.testing;

fn sampleManifest() Manifest {
    return .{
        .system_id = 0x1122334455667788,
        .epoch = 3,
        .generation = 42,
        .next_seq = 10,
        .checkpoint_lsn = 4096,
        .wal_end_lsn = 8192,
        .next_xid = 512,
        .relations = &.{
            .{
                .relation = .{ .id = 1259, .fork = .main },
                .blocks = 7,
                .created_seq = 1,
                .truncations = &.{
                    .{ .blocks = 4, .seq = 5 },
                },
            },
            .{
                .relation = .{ .id = 16384, .fork = .free_space },
                .blocks = 2,
                .created_seq = 6,
            },
        },
        .layers = &.{
            .{
                .epoch = 2,
                .seq = 4,
                .min_lsn = 1024,
                .max_lsn = 4096,
                .page_count = 3,
                .object_size = LayerHeader.len + 3 * page_size + 3 * LayerIndexEntry.len + 4 + LayerFooter.len,
                .index_offset = LayerHeader.len + 3 * page_size,
                .index_len = 3 * LayerIndexEntry.len + 4,
            },
        },
        .wal_objects = &.{
            .{ .epoch = 3, .start_lsn = 4096, .end_lsn = 8192 },
        },
        .xact_objects = &.{
            .{ .index = 0, .epoch = 2, .seq = 4 },
        },
    };
}

test "object keys format and parse" {
    var layer_buf: [48]u8 = undefined;
    const lk = layerKey(&layer_buf, 0x1a, 0x2b);
    try testing.expectEqualStrings("layers/000000000000001a-000000000000002b", lk);
    const parsed_layer = parseLayerKey(lk).?;
    try testing.expectEqual(0x1a, parsed_layer.epoch);
    try testing.expectEqual(0x2b, parsed_layer.seq);
    try testing.expectEqual(null, parseLayerKey("layers/bad"));

    var wal_buf: [64]u8 = undefined;
    const wk = walKey(&wal_buf, 3, 4096, 8192);
    try testing.expectEqualStrings("wal/0000000000000003-0000000000001000-0000000000002000", wk);
    const parsed_wal = parseWalKey(wk).?;
    try testing.expectEqual(3, parsed_wal.epoch);
    try testing.expectEqual(4096, parsed_wal.start_lsn);
    try testing.expectEqual(8192, parsed_wal.end_lsn);
    try testing.expectEqual(null, parseWalKey("wal/123"));

    var xact_buf: [48]u8 = undefined;
    const xk = xactKey(&xact_buf, 2, 4, 7);
    try testing.expectEqualStrings("xact/0000000000000002-0000000000000004-00000007", xk);
    const parsed_xact = parseXactKey(xk).?;
    try testing.expectEqual(2, parsed_xact.epoch);
    try testing.expectEqual(4, parsed_xact.seq);
    try testing.expectEqual(7, parsed_xact.index);
    try testing.expectEqual(null, parseXactKey("xact/nope"));
}

test "manifest matches golden file and rejects damage" {
    const golden = @embedFile("../testdata/manifest_v1.bin");
    const m = sampleManifest();
    const encoded = try m.encode(testing.allocator);
    defer testing.allocator.free(encoded);
    try testing.expectEqualSlices(u8, golden, encoded);

    var decoded = try Manifest.decode(testing.allocator, golden);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(m.system_id, decoded.system_id);
    try testing.expectEqual(m.epoch, decoded.epoch);
    try testing.expectEqual(m.generation, decoded.generation);
    try testing.expectEqual(m.next_seq, decoded.next_seq);
    try testing.expectEqual(m.checkpoint_lsn, decoded.checkpoint_lsn);
    try testing.expectEqual(m.wal_end_lsn, decoded.wal_end_lsn);
    try testing.expectEqual(m.next_xid, decoded.next_xid);
    try testing.expectEqual(m.relations.len, decoded.relations.len);
    try testing.expectEqual(m.relations[0].relation, decoded.relations[0].relation);
    try testing.expectEqualSlices(Truncation, m.relations[0].truncations, decoded.relations[0].truncations);
    try testing.expectEqualSlices(LayerEntry, m.layers, decoded.layers);
    try testing.expectEqualSlices(WalEntry, m.wal_objects, decoded.wal_objects);
    try testing.expectEqualSlices(XactEntry, m.xact_objects, decoded.xact_objects);

    // Every single-byte flip or truncation must fail cleanly.
    const damaged = try testing.allocator.dupe(u8, golden);
    defer testing.allocator.free(damaged);
    for (0..golden.len) |i| {
        damaged[i] ^= 0x01;
        const expected_err = if (i >= Manifest.magic.len and i < Manifest.magic.len + 4) error.UnsupportedVersion else error.Corrupt;
        try testing.expectError(expected_err, Manifest.decode(testing.allocator, damaged));
        damaged[i] = golden[i];
        try testing.expectError(error.Corrupt, Manifest.decode(testing.allocator, golden[0..i]));
    }
}

test "layer header, index, and footer match golden files and reject damage" {
    const golden_header = @embedFile("../testdata/layer_header_v1.bin");
    const golden_index = @embedFile("../testdata/layer_index_v1.bin");
    const golden_footer = @embedFile("../testdata/layer_footer_v1.bin");

    const hdr: LayerHeader = .{ .system_id = 0x1122334455667788, .epoch = 2, .seq = 4, .page_count = 2 };
    var hdr_buf: [LayerHeader.len]u8 = undefined;
    hdr.encode(&hdr_buf);
    try testing.expectEqualSlices(u8, golden_header, &hdr_buf);
    try testing.expectEqual(hdr, try LayerHeader.decode(golden_header));

    const entries = [_]LayerIndexEntry{
        .{ .id = .{ .relation = .{ .id = 1259, .fork = .main }, .block = 0 }, .slot = 1, .crc32c = 0xdeadbeef },
        .{ .id = .{ .relation = .{ .id = 1259, .fork = .main }, .block = 3 }, .slot = 0, .crc32c = 0xcafebabe },
    };
    const idx_buf = try encodeLayerIndex(testing.allocator, &entries);
    defer testing.allocator.free(idx_buf);
    try testing.expectEqualSlices(u8, golden_index, idx_buf);
    const decoded_idx = try decodeLayerIndex(testing.allocator, golden_index, 2);
    defer testing.allocator.free(decoded_idx);
    try testing.expectEqualSlices(LayerIndexEntry, &entries, decoded_idx);

    const footer: LayerFooter = .{ .index_offset = LayerHeader.len + 2 * page_size, .index_len = @intCast(golden_index.len), .page_count = 2 };
    var footer_buf: [LayerFooter.len]u8 = undefined;
    footer.encode(&footer_buf);
    try testing.expectEqualSlices(u8, golden_footer, &footer_buf);
    try testing.expectEqual(footer, try LayerFooter.decode(golden_footer));

    // Corrupting the footer or index fails.
    var bad_footer = footer_buf;
    bad_footer[bad_footer.len - 1] ^= 1;
    try testing.expectError(error.Corrupt, LayerFooter.decode(&bad_footer));

    const bad_idx = try testing.allocator.dupe(u8, golden_index);
    defer testing.allocator.free(bad_idx);
    bad_idx[0] ^= 1;
    try testing.expectError(error.Corrupt, decodeLayerIndex(testing.allocator, bad_idx, 2));
}

test "wal and xact objects match golden files and reject damage" {
    const golden_wal = @embedFile("../testdata/wal_object_v1.bin");
    const wal_obj: WalObject = .{
        .system_id = 0x1122334455667788,
        .epoch = 3,
        .start_lsn = 4096,
        .end_lsn = 4108,
        .data = "hello-wal-12",
    };
    const wal_buf = try wal_obj.encode(testing.allocator);
    defer testing.allocator.free(wal_buf);
    try testing.expectEqualSlices(u8, golden_wal, wal_buf);
    const decoded_wal = try WalObject.decode(golden_wal);
    try testing.expectEqual(wal_obj.system_id, decoded_wal.system_id);
    try testing.expectEqual(wal_obj.epoch, decoded_wal.epoch);
    try testing.expectEqual(wal_obj.start_lsn, decoded_wal.start_lsn);
    try testing.expectEqual(wal_obj.end_lsn, decoded_wal.end_lsn);
    try testing.expectEqualStrings(wal_obj.data, decoded_wal.data);

    const bad_wal = try testing.allocator.dupe(u8, golden_wal);
    defer testing.allocator.free(bad_wal);
    for (0..golden_wal.len) |i| {
        bad_wal[i] ^= 0x01;
        const expected_err = if (i >= WalObject.magic.len and i < WalObject.magic.len + 4) error.UnsupportedVersion else error.Corrupt;
        try testing.expectError(expected_err, WalObject.decode(bad_wal));
        bad_wal[i] = golden_wal[i];
    }

    const golden_xact = @embedFile("../testdata/xact_object_v1.bin");
    const xact_obj: XactObject = .{
        .system_id = 0x1122334455667788,
        .index = 0,
        .data = "xact-segment-bytes",
    };
    const xact_buf = try xact_obj.encode(testing.allocator);
    defer testing.allocator.free(xact_buf);
    try testing.expectEqualSlices(u8, golden_xact, xact_buf);
    const decoded_xact = try XactObject.decode(golden_xact);
    try testing.expectEqual(xact_obj.system_id, decoded_xact.system_id);
    try testing.expectEqual(xact_obj.index, decoded_xact.index);
    try testing.expectEqualStrings(xact_obj.data, decoded_xact.data);
}

test "branch keys, history snapshots, and epoch counter round-trip and reject damage" {
    try testing.expect(isValidBranchName("dev"));
    try testing.expect(isValidBranchName("feature-42_test"));
    try testing.expect(!isValidBranchName(""));
    try testing.expect(!isValidBranchName("main"));
    try testing.expect(!isValidBranchName("bad/name"));

    var m_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("manifest", branchManifestKey(&m_buf, null));
    try testing.expectEqualStrings("branches/dev/manifest", branchManifestKey(&m_buf, "dev"));
    try testing.expectEqualStrings("dev", parseBranchManifestKey("branches/dev/manifest").?);
    try testing.expectEqual(null, parseBranchManifestKey("manifest"));
    try testing.expectEqual(null, parseBranchManifestKey("branches/main/manifest"));

    var h_buf: [192]u8 = undefined;
    const hk_main = historyKey(&h_buf, null, 2, 7);
    try testing.expectEqualStrings("history/0000000000000002-0000000000000007", hk_main);
    const p_main = parseHistoryKey(hk_main).?;
    try testing.expectEqual(null, p_main.branch);
    try testing.expectEqual(2, p_main.epoch);
    try testing.expectEqual(7, p_main.generation);

    const hk_br = historyKey(&h_buf, "dev", 4, 9);
    try testing.expectEqualStrings("branches/dev/history/0000000000000004-0000000000000009", hk_br);
    const p_br = parseHistoryKey(hk_br).?;
    try testing.expectEqualStrings("dev", p_br.branch.?);
    try testing.expectEqual(4, p_br.epoch);
    try testing.expectEqual(9, p_br.generation);

    const ec: EpochCounter = .{ .system_id = 0x9988776655443322, .max_epoch = 12 };
    var ec_buf: [EpochCounter.len]u8 = undefined;
    ec.encode(&ec_buf);
    try testing.expectEqual(ec, try EpochCounter.decode(&ec_buf));
    ec_buf[15] ^= 0x1;
    try testing.expectError(error.Corrupt, EpochCounter.decode(&ec_buf));

    const snap: HistorySnapshot = .{
        .timestamp_ns = 1_700_000_000_123_456_789,
        .manifest = sampleManifest(),
    };
    const encoded_snap = try snap.encode(testing.allocator);
    defer testing.allocator.free(encoded_snap);

    var decoded_snap = try HistorySnapshot.decode(testing.allocator, encoded_snap);
    defer decoded_snap.deinit(testing.allocator);
    try testing.expectEqual(snap.timestamp_ns, decoded_snap.timestamp_ns);
    try testing.expectEqual(snap.manifest.system_id, decoded_snap.manifest.system_id);
    try testing.expectEqual(snap.manifest.generation, decoded_snap.manifest.generation);

    const damaged = try testing.allocator.dupe(u8, encoded_snap);
    defer testing.allocator.free(damaged);
    for (0..encoded_snap.len) |i| {
        damaged[i] ^= 0x01;
        const expected_err = if (i >= HistorySnapshot.magic.len and i < HistorySnapshot.magic.len + 4)
            error.UnsupportedVersion
        else
            error.Corrupt;
        try testing.expectError(expected_err, HistorySnapshot.decode(testing.allocator, damaged));
        damaged[i] = encoded_snap[i];
    }
}
