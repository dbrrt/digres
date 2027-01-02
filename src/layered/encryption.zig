//! Client-side envelope encryption (`EncryptedBlobStore` + `KeyRing`) and S3 SSE integration tests
//! (wave 095).
//!
//! Wire format (`"DGRSENV\x01"`, 96-byte envelope header + 64 KiB authenticated AES-256-GCM chunks):
//!   [0..8]   magic `"DGRSENV\x01"`
//!   [8..12]  `kek_id` (u32 LE) — master Key Encryption Key ID in `KeyRing`
//!   [12..16] `chunk_size` (u32 LE) — fixed `65536` bytes per plaintext chunk
//!   [16..24] `plaintext_len` (u64 LE)
//!   [24..36] `wrap_nonce` (12B)
//!   [36..68] `wrapped_dek` (32B per-object random Data Encryption Key encrypted under KEK)
//!   [68..84] `wrap_tag` (16B GCM tag binding `magic || kek_id || chunk_size || plaintext_len || base_nonce || key`)
//!   [84..96] `base_nonce` (12B base nonce for payload chunks)
//!   [96..]   sequence of chunks, each `[chunk_tag: 16B][ciphertext: <= 65536B]` with `ad`
//!            binding `magic || chunk_index || is_last_chunk || key`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const blob_store = @import("../blob_store.zig");
const BlobStore = blob_store.BlobStore;
const Condition = blob_store.Condition;
const Etag = blob_store.Etag;
const Info = blob_store.Info;
const Listed = blob_store.Listed;

pub const Key = [Aes256Gcm.key_length]u8;
pub const Nonce = [Aes256Gcm.nonce_length]u8;
pub const Tag = [Aes256Gcm.tag_length]u8;

pub const magic = "DGRSENV\x01";
pub const header_len: usize = 96;
pub const default_chunk_size: u32 = 64 * 1024;
const chunk_wire_len: u64 = Aes256Gcm.tag_length + default_chunk_size;

pub const KeyRing = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    active_id: u32,
    keys: std.AutoArrayHashMapUnmanaged(u32, Key) = .empty,

    pub fn init(gpa: Allocator, io: Io, active_id: u32, active_key: Key) Allocator.Error!KeyRing {
        var ring: KeyRing = .{
            .gpa = gpa,
            .io = io,
            .active_id = active_id,
        };
        try ring.keys.put(gpa, active_id, active_key);
        return ring;
    }

    pub fn deinit(r: *KeyRing) void {
        for (r.keys.values()) |*k| std.crypto.secureZero(u8, k);
        r.keys.deinit(r.gpa);
        r.* = undefined;
    }

    pub fn addKey(r: *KeyRing, key_id: u32, key: Key) Allocator.Error!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.keys.getPtr(key_id)) |existing| {
            std.crypto.secureZero(u8, existing);
        }
        try r.keys.put(r.gpa, key_id, key);
    }

    pub fn setActiveKey(r: *KeyRing, key_id: u32) error{KeyNotFound}!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (!r.keys.contains(key_id)) return error.KeyNotFound;
        r.active_id = key_id;
    }

    pub fn retireKey(r: *KeyRing, key_id: u32) error{ ActiveKeyCannotBeRetired, KeyNotFound }!void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (key_id == r.active_id) return error.ActiveKeyCannotBeRetired;
        if (r.keys.getPtr(key_id)) |k| {
            std.crypto.secureZero(u8, k);
            _ = r.keys.swapRemove(key_id);
        } else {
            return error.KeyNotFound;
        }
    }

    pub fn activeKeyId(r: *KeyRing) u32 {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return r.active_id;
    }

    pub fn getActive(r: *KeyRing) struct { id: u32, key: Key } {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return .{
            .id = r.active_id,
            .key = r.keys.get(r.active_id).?,
        };
    }

    pub fn getKey(r: *KeyRing, key_id: u32) ?Key {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return r.keys.get(key_id);
    }
};

pub const RotationMode = enum {
    /// Re-wraps each object's existing DEK under the new active master KEK after verifying all
    /// chunk tags.
    rewrap_dek,
    /// Generates a fresh per-object DEK and re-encrypts both envelope and payload chunks.
    reencrypt_payload,
};

pub const RotateOptions = struct {
    prefix: []const u8 = "",
    mode: RotationMode = .rewrap_dek,
    force: bool = false,
    max_retries_per_key: u32 = 4,
};

pub const RotationReport = struct {
    inspected: usize = 0,
    rotated: usize = 0,
    already_current: usize = 0,
};

const EnvelopeHeader = struct {
    kek_id: u32,
    chunk_size: u32,
    plaintext_len: u64,
    wrap_nonce: Nonce,
    wrapped_dek: Key,
    wrap_tag: Tag,
    base_nonce: Nonce,
};

pub fn plaintextToWireSize(plaintext_len: u64) u64 {
    if (plaintext_len == 0) return header_len;
    const chunks = (plaintext_len + default_chunk_size - 1) / default_chunk_size;
    return header_len + chunks * Aes256Gcm.tag_length + plaintext_len;
}

pub fn wireToPlaintextSize(wire_len: u64) blob_store.Error!u64 {
    if (wire_len < header_len) return error.AccessDenied;
    const body = wire_len - header_len;
    if (body == 0) return 0;
    const full_chunks = body / chunk_wire_len;
    const rem = body % chunk_wire_len;
    if (rem != 0 and rem <= Aes256Gcm.tag_length) return error.AccessDenied;
    const rem_plain = if (rem == 0) 0 else rem - Aes256Gcm.tag_length;
    return full_chunks * default_chunk_size + rem_plain;
}

fn chunkCount(plaintext_len: u64) u64 {
    if (plaintext_len == 0) return 0;
    return (plaintext_len + default_chunk_size - 1) / default_chunk_size;
}

fn buildWrapAd(
    buf: *[36 + blob_store.max_key_len]u8,
    kek_id: u32,
    chunk_size: u32,
    plaintext_len: u64,
    base_nonce: Nonce,
    object_key: []const u8,
) []const u8 {
    @memcpy(buf[0..8], magic);
    std.mem.writeInt(u32, buf[8..12], kek_id, .little);
    std.mem.writeInt(u32, buf[12..16], chunk_size, .little);
    std.mem.writeInt(u64, buf[16..24], plaintext_len, .little);
    @memcpy(buf[24..36], &base_nonce);
    @memcpy(buf[36 .. 36 + object_key.len], object_key);
    return buf[0 .. 36 + object_key.len];
}

fn buildChunkAd(
    buf: *[17 + blob_store.max_key_len]u8,
    chunk_index: u64,
    is_last: bool,
    object_key: []const u8,
) []const u8 {
    @memcpy(buf[0..8], magic);
    std.mem.writeInt(u64, buf[8..16], chunk_index, .little);
    buf[16] = @intFromBool(is_last);
    @memcpy(buf[17 .. 17 + object_key.len], object_key);
    return buf[0 .. 17 + object_key.len];
}

fn deriveChunkNonce(base_nonce: Nonce, chunk_index: u64) Nonce {
    var n = base_nonce;
    const tail = std.mem.readInt(u64, n[4..12], .little) ^ chunk_index;
    std.mem.writeInt(u64, n[4..12], tail, .little);
    return n;
}

fn encodeHeader(out: *[header_len]u8, hdr: EnvelopeHeader) void {
    @memcpy(out[0..8], magic);
    std.mem.writeInt(u32, out[8..12], hdr.kek_id, .little);
    std.mem.writeInt(u32, out[12..16], hdr.chunk_size, .little);
    std.mem.writeInt(u64, out[16..24], hdr.plaintext_len, .little);
    @memcpy(out[24..36], &hdr.wrap_nonce);
    @memcpy(out[36..68], &hdr.wrapped_dek);
    @memcpy(out[68..84], &hdr.wrap_tag);
    @memcpy(out[84..96], &hdr.base_nonce);
}

fn decodeHeader(bytes: []const u8) blob_store.Error!EnvelopeHeader {
    if (bytes.len < header_len) return error.AccessDenied;
    if (!std.mem.eql(u8, bytes[0..8], magic)) return error.AccessDenied;
    const chunk_size = std.mem.readInt(u32, bytes[12..16], .little);
    if (chunk_size != default_chunk_size) return error.AccessDenied;
    var hdr: EnvelopeHeader = .{
        .kek_id = std.mem.readInt(u32, bytes[8..12], .little),
        .chunk_size = chunk_size,
        .plaintext_len = std.mem.readInt(u64, bytes[16..24], .little),
        .wrap_nonce = undefined,
        .wrapped_dek = undefined,
        .wrap_tag = undefined,
        .base_nonce = undefined,
    };
    @memcpy(&hdr.wrap_nonce, bytes[24..36]);
    @memcpy(&hdr.wrapped_dek, bytes[36..68]);
    @memcpy(&hdr.wrap_tag, bytes[68..84]);
    @memcpy(&hdr.base_nonce, bytes[84..96]);
    return hdr;
}

pub const EncryptedBlobStore = struct {
    gpa: Allocator,
    io: Io,
    inner: BlobStore,
    keyring: *KeyRing,

    pub fn init(gpa: Allocator, io: Io, inner: BlobStore, keyring: *KeyRing) EncryptedBlobStore {
        return .{
            .gpa = gpa,
            .io = io,
            .inner = inner,
            .keyring = keyring,
        };
    }

    pub fn store(s: *EncryptedBlobStore) BlobStore {
        return .{
            .ptr = s,
            .vtable = &vtable,
        };
    }

    pub fn objectKekId(s: *EncryptedBlobStore, key: []const u8) blob_store.Error!u32 {
        var hdr_buf: [header_len]u8 = undefined;
        const n = try s.inner.read(key, 0, &hdr_buf);
        const hdr = try decodeHeader(hdr_buf[0..n]);
        return hdr.kek_id;
    }

    pub fn rotateKeys(s: *EncryptedBlobStore, options: RotateOptions) blob_store.Error!RotationReport {
        const objects = try s.inner.list(s.gpa, options.prefix);
        defer BlobStore.freeList(s.gpa, objects);

        var report: RotationReport = .{ .inspected = objects.len };
        for (objects) |item| {
            var attempt: u32 = 0;
            while (true) : (attempt += 1) {
                const active = s.keyring.getActive();
                const raw = s.inner.get(s.gpa, item.key) catch |err| switch (err) {
                    error.NotFound => break,
                    else => return err,
                };
                defer s.gpa.free(raw.bytes);

                const hdr = try decodeHeader(raw.bytes);
                if (!options.force and hdr.kek_id == active.id) {
                    report.already_current += 1;
                    break;
                }

                // Always authenticate both envelope and every payload chunk before re-keying!
                var dek = try s.unwrapDek(hdr, item.key);
                defer std.crypto.secureZero(u8, &dek);

                const plain = try s.decryptAllChunks(s.gpa, hdr, dek, item.key, raw.bytes);
                defer {
                    std.crypto.secureZero(u8, plain);
                    s.gpa.free(plain);
                }

                const new_wire = switch (options.mode) {
                    .rewrap_dek => blk: {
                        const copy = try s.gpa.dupe(u8, raw.bytes);
                        errdefer s.gpa.free(copy);
                        var new_wrap_nonce: Nonce = undefined;
                        s.randomBytes(&new_wrap_nonce) catch return error.Unavailable;

                        var new_wrapped_dek: Key = undefined;
                        var new_wrap_tag: Tag = undefined;
                        var ad_buf: [36 + blob_store.max_key_len]u8 = undefined;
                        const wrap_ad = buildWrapAd(&ad_buf, active.id, hdr.chunk_size, hdr.plaintext_len, hdr.base_nonce, item.key);
                        Aes256Gcm.encrypt(&new_wrapped_dek, &new_wrap_tag, &dek, wrap_ad, new_wrap_nonce, active.key);

                        encodeHeader(copy[0..header_len], .{
                            .kek_id = active.id,
                            .chunk_size = hdr.chunk_size,
                            .plaintext_len = hdr.plaintext_len,
                            .wrap_nonce = new_wrap_nonce,
                            .wrapped_dek = new_wrapped_dek,
                            .wrap_tag = new_wrap_tag,
                            .base_nonce = hdr.base_nonce,
                        });
                        break :blk copy;
                    },
                    .reencrypt_payload => try s.encryptObject(item.key, plain, active.id, active.key),
                };
                defer s.gpa.free(new_wire);

                if (s.inner.put(item.key, new_wire, .{ .matches = raw.etag })) |_| {
                    report.rotated += 1;
                    break;
                } else |err| switch (err) {
                    error.PreconditionFailed => {
                        if (attempt >= options.max_retries_per_key) return err;
                        continue;
                    },
                    error.NotFound => break,
                    else => return err,
                }
            }
        }
        return report;
    }

    fn randomBytes(s: *EncryptedBlobStore, out: []u8) !void {
        try s.io.randomSecure(out);
    }

    fn unwrapDek(s: *EncryptedBlobStore, hdr: EnvelopeHeader, object_key: []const u8) blob_store.Error!Key {
        if (object_key.len > blob_store.max_key_len) return error.InvalidKey;
        const kek = s.keyring.getKey(hdr.kek_id) orelse return error.AccessDenied;
        var ad_buf: [36 + blob_store.max_key_len]u8 = undefined;
        const wrap_ad = buildWrapAd(&ad_buf, hdr.kek_id, hdr.chunk_size, hdr.plaintext_len, hdr.base_nonce, object_key);
        var dek: Key = undefined;
        Aes256Gcm.decrypt(&dek, &hdr.wrapped_dek, hdr.wrap_tag, wrap_ad, hdr.wrap_nonce, kek) catch {
            std.crypto.secureZero(u8, &dek);
            return error.AccessDenied;
        };
        return dek;
    }

    fn encryptObject(s: *EncryptedBlobStore, object_key: []const u8, plaintext: []const u8, kek_id: u32, kek: Key) blob_store.Error![]u8 {
        if (object_key.len > blob_store.max_key_len) return error.InvalidKey;

        var dek: Key = undefined;
        defer std.crypto.secureZero(u8, &dek);
        var wrap_nonce: Nonce = undefined;
        var base_nonce: Nonce = undefined;
        s.randomBytes(&dek) catch return error.Unavailable;
        s.randomBytes(&wrap_nonce) catch return error.Unavailable;
        s.randomBytes(&base_nonce) catch return error.Unavailable;

        const wire_len_u64 = plaintextToWireSize(plaintext.len);
        const wire_len = std.math.cast(usize, wire_len_u64) orelse return error.OutOfMemory;
        const out = try s.gpa.alloc(u8, wire_len);
        errdefer s.gpa.free(out);

        var wrapped_dek: Key = undefined;
        var wrap_tag: Tag = undefined;
        var wrap_ad_buf: [36 + blob_store.max_key_len]u8 = undefined;
        const wrap_ad = buildWrapAd(&wrap_ad_buf, kek_id, default_chunk_size, plaintext.len, base_nonce, object_key);
        Aes256Gcm.encrypt(&wrapped_dek, &wrap_tag, &dek, wrap_ad, wrap_nonce, kek);

        encodeHeader(out[0..header_len], .{
            .kek_id = kek_id,
            .chunk_size = default_chunk_size,
            .plaintext_len = plaintext.len,
            .wrap_nonce = wrap_nonce,
            .wrapped_dek = wrapped_dek,
            .wrap_tag = wrap_tag,
            .base_nonce = base_nonce,
        });

        const total_chunks = chunkCount(plaintext.len);
        var chunk_ad_buf: [17 + blob_store.max_key_len]u8 = undefined;
        var wire_pos: usize = header_len;
        var chunk_idx: u64 = 0;
        while (chunk_idx < total_chunks) : (chunk_idx += 1) {
            const plain_start: usize = @intCast(chunk_idx * default_chunk_size);
            const plain_end: usize = @min(plaintext.len, plain_start + default_chunk_size);
            const chunk_plain = plaintext[plain_start..plain_end];
            const is_last = (chunk_idx + 1 == total_chunks);
            const chunk_ad = buildChunkAd(&chunk_ad_buf, chunk_idx, is_last, object_key);
            const nonce = deriveChunkNonce(base_nonce, chunk_idx);

            var tag: Tag = undefined;
            const cipher_dst = out[wire_pos + Aes256Gcm.tag_length ..][0..chunk_plain.len];
            Aes256Gcm.encrypt(cipher_dst, &tag, chunk_plain, chunk_ad, nonce, dek);
            @memcpy(out[wire_pos..][0..Aes256Gcm.tag_length], &tag);
            wire_pos += Aes256Gcm.tag_length + chunk_plain.len;
        }
        std.debug.assert(wire_pos == out.len);
        return out;
    }

    fn decryptAllChunks(
        _: *EncryptedBlobStore,
        gpa: Allocator,
        hdr: EnvelopeHeader,
        dek: Key,
        object_key: []const u8,
        raw_bytes: []const u8,
    ) blob_store.Error![]u8 {
        if (raw_bytes.len != plaintextToWireSize(hdr.plaintext_len)) return error.AccessDenied;
        const plain_len = std.math.cast(usize, hdr.plaintext_len) orelse return error.OutOfMemory;
        const out = try gpa.alloc(u8, plain_len);
        errdefer gpa.free(out);

        const total_chunks = chunkCount(hdr.plaintext_len);
        var chunk_ad_buf: [17 + blob_store.max_key_len]u8 = undefined;
        var wire_pos: usize = header_len;
        var chunk_idx: u64 = 0;
        while (chunk_idx < total_chunks) : (chunk_idx += 1) {
            const plain_start: usize = @intCast(chunk_idx * default_chunk_size);
            const plain_end: usize = @min(plain_len, plain_start + default_chunk_size);
            const chunk_plain_len = plain_end - plain_start;
            if (wire_pos + Aes256Gcm.tag_length + chunk_plain_len > raw_bytes.len) return error.AccessDenied;

            var tag: Tag = undefined;
            @memcpy(&tag, raw_bytes[wire_pos..][0..Aes256Gcm.tag_length]);
            const cipher_slice = raw_bytes[wire_pos + Aes256Gcm.tag_length ..][0..chunk_plain_len];
            const is_last = (chunk_idx + 1 == total_chunks);
            const chunk_ad = buildChunkAd(&chunk_ad_buf, chunk_idx, is_last, object_key);
            const nonce = deriveChunkNonce(hdr.base_nonce, chunk_idx);

            Aes256Gcm.decrypt(out[plain_start..plain_end], cipher_slice, tag, chunk_ad, nonce, dek) catch {
                std.crypto.secureZero(u8, out);
                return error.AccessDenied;
            };
            wire_pos += Aes256Gcm.tag_length + chunk_plain_len;
        }
        return out;
    }

    const vtable: BlobStore.VTable = .{
        .head = headImpl,
        .read = readImpl,
        .get = getImpl,
        .put = putImpl,
        .delete = deleteImpl,
        .list = listImpl,
    };

    fn headImpl(ctx: *anyopaque, key: []const u8) blob_store.Error!Info {
        const s: *EncryptedBlobStore = @ptrCast(@alignCast(ctx));
        const raw = try s.inner.head(key);
        return .{
            .size = try wireToPlaintextSize(raw.size),
            .etag = raw.etag,
        };
    }

    fn readImpl(ctx: *anyopaque, key: []const u8, offset: u64, buffer: []u8) blob_store.Error!usize {
        const s: *EncryptedBlobStore = @ptrCast(@alignCast(ctx));
        if (buffer.len == 0) {
            _ = try headImpl(ctx, key);
            return 0;
        }

        // Read envelope header; coalesce with chunk 0..last_chunk when starting near offset 0!
        const first_chunk = offset / default_chunk_size;
        const req_end_excl = offset +| buffer.len;
        const last_chunk_est = (req_end_excl - 1) / default_chunk_size;
        const wire_chunks_start: u64 = header_len + first_chunk * chunk_wire_len;
        const wire_chunks_max_end: u64 = header_len + (last_chunk_est + 1) * chunk_wire_len;

        var hdr: EnvelopeHeader = undefined;
        var chunk_wire_buf: []u8 = &.{};
        defer if (chunk_wire_buf.len > 0) s.gpa.free(chunk_wire_buf);

        if (first_chunk == 0) {
            const combined_cap = std.math.cast(usize, wire_chunks_max_end) orelse return error.OutOfMemory;
            const combined = try s.gpa.alloc(u8, combined_cap);
            defer s.gpa.free(combined);
            const got = try s.inner.read(key, 0, combined);
            hdr = try decodeHeader(combined[0..got]);
            if (offset >= hdr.plaintext_len) return 0;

            const total_chunks = chunkCount(hdr.plaintext_len);
            const actual_last_chunk = @min(last_chunk_est, total_chunks - 1);
            const expected_wire_end = blk: {
                const last_plain_start = actual_last_chunk * default_chunk_size;
                const last_plain_len = @min(@as(u64, default_chunk_size), hdr.plaintext_len - last_plain_start);
                break :blk header_len + actual_last_chunk * chunk_wire_len + Aes256Gcm.tag_length + last_plain_len;
            };
            if (got < expected_wire_end) return error.AccessDenied;
            chunk_wire_buf = try s.gpa.dupe(u8, combined[header_len..@intCast(expected_wire_end)]);
        } else {
            var hdr_bytes: [header_len]u8 = undefined;
            const got_hdr = try s.inner.read(key, 0, &hdr_bytes);
            hdr = try decodeHeader(hdr_bytes[0..got_hdr]);
            if (offset >= hdr.plaintext_len) return 0;

            const total_chunks = chunkCount(hdr.plaintext_len);
            const actual_last_chunk = @min(last_chunk_est, total_chunks - 1);
            const expected_wire_end = blk: {
                const last_plain_start = actual_last_chunk * default_chunk_size;
                const last_plain_len = @min(@as(u64, default_chunk_size), hdr.plaintext_len - last_plain_start);
                break :blk header_len + actual_last_chunk * chunk_wire_len + Aes256Gcm.tag_length + last_plain_len;
            };
            const needed_wire = std.math.cast(usize, expected_wire_end - wire_chunks_start) orelse return error.OutOfMemory;
            chunk_wire_buf = try s.gpa.alloc(u8, needed_wire);
            const got_chunks = try s.inner.read(key, wire_chunks_start, chunk_wire_buf);
            if (got_chunks != needed_wire) return error.AccessDenied;
        }

        var dek = try s.unwrapDek(hdr, key);
        defer std.crypto.secureZero(u8, &dek);

        const total_chunks = chunkCount(hdr.plaintext_len);
        const actual_last_chunk = @min(last_chunk_est, total_chunks - 1);
        const actual_end = @min(hdr.plaintext_len, req_end_excl);
        const copy_total: usize = @intCast(actual_end - offset);

        var scratch: [default_chunk_size]u8 = undefined;
        defer std.crypto.secureZero(u8, &scratch);

        var chunk_ad_buf: [17 + blob_store.max_key_len]u8 = undefined;
        var wire_rel: usize = 0;
        var written: usize = 0;
        var c_idx = first_chunk;
        while (c_idx <= actual_last_chunk) : (c_idx += 1) {
            const c_plain_start = c_idx * default_chunk_size;
            const c_plain_len: usize = @intCast(@min(@as(u64, default_chunk_size), hdr.plaintext_len - c_plain_start));
            if (wire_rel + Aes256Gcm.tag_length + c_plain_len > chunk_wire_buf.len) return error.AccessDenied;

            var tag: Tag = undefined;
            @memcpy(&tag, chunk_wire_buf[wire_rel..][0..Aes256Gcm.tag_length]);
            const cipher_slice = chunk_wire_buf[wire_rel + Aes256Gcm.tag_length ..][0..c_plain_len];
            const is_last = (c_idx + 1 == total_chunks);
            const chunk_ad = buildChunkAd(&chunk_ad_buf, c_idx, is_last, key);
            const nonce = deriveChunkNonce(hdr.base_nonce, c_idx);

            Aes256Gcm.decrypt(scratch[0..c_plain_len], cipher_slice, tag, chunk_ad, nonce, dek) catch {
                return error.AccessDenied;
            };
            wire_rel += Aes256Gcm.tag_length + c_plain_len;

            const slice_from: usize = if (offset > c_plain_start) @intCast(offset - c_plain_start) else 0;
            const c_plain_end = c_plain_start + c_plain_len;
            const slice_to: usize = if (actual_end < c_plain_end) @intCast(actual_end - c_plain_start) else c_plain_len;
            const n_copy = slice_to - slice_from;
            @memcpy(buffer[written .. written + n_copy], scratch[slice_from..slice_to]);
            written += n_copy;
        }
        std.debug.assert(written == copy_total);
        return written;
    }

    fn getImpl(ctx: *anyopaque, gpa: Allocator, key: []const u8) blob_store.Error!BlobStore.Object {
        const s: *EncryptedBlobStore = @ptrCast(@alignCast(ctx));
        const raw = try s.inner.get(s.gpa, key);
        defer s.gpa.free(raw.bytes);

        const hdr = try decodeHeader(raw.bytes);
        var dek = try s.unwrapDek(hdr, key);
        defer std.crypto.secureZero(u8, &dek);

        const plain = try s.decryptAllChunks(gpa, hdr, dek, key, raw.bytes);
        return .{
            .bytes = plain,
            .etag = raw.etag,
        };
    }

    fn putImpl(ctx: *anyopaque, key: []const u8, bytes: []const u8, condition: Condition) blob_store.Error!Etag {
        const s: *EncryptedBlobStore = @ptrCast(@alignCast(ctx));
        const active = s.keyring.getActive();
        const encrypted = try s.encryptObject(key, bytes, active.id, active.key);
        defer s.gpa.free(encrypted);
        return s.inner.put(key, encrypted, condition);
    }

    fn deleteImpl(ctx: *anyopaque, key: []const u8) blob_store.Error!void {
        const s: *EncryptedBlobStore = @ptrCast(@alignCast(ctx));
        return s.inner.delete(key);
    }

    fn listImpl(ctx: *anyopaque, gpa: Allocator, prefix: []const u8) blob_store.Error![]Listed {
        const s: *EncryptedBlobStore = @ptrCast(@alignCast(ctx));
        const items = try s.inner.list(gpa, prefix);
        errdefer BlobStore.freeList(gpa, items);
        for (items) |*item| {
            item.size = try wireToPlaintextSize(item.size);
        }
        return items;
    }
};

const testing = std.testing;
const Column = @import("../protocol.zig").Column;
const Database = @import("../database.zig").Database;
const Diagnostics = @import("../diag.zig").Diagnostics;
const FakeS3 = @import("../s3/fake.zig").FakeS3;
const Interrupt = @import("../interrupt.zig").Interrupt;
const MemoryBlobStore = blob_store.MemoryBlobStore;
const page_size = @import("../page.zig").size;
const parser = @import("../parser.zig");
const Report = @import("../diag.zig").Report;
const Sim = @import("../sim.zig").Sim;
const statement = @import("../statement.zig");
const Transaction = @import("../transaction.zig").Transaction;
const s3_client = @import("../s3/client.zig");
const s3_creds = @import("../s3/credentials.zig");
const s3_store = @import("../s3/store.zig");

const RowCollector = struct {
    arena: Allocator,
    rows: *std.ArrayList([]const u8),

    pub fn rowDescription(_: RowCollector, _: []const Column) !void {}
    pub fn dataRow(c: RowCollector, values: []const ?[]const u8) !void {
        var line: std.ArrayList(u8) = .empty;
        for (values, 0..) |v, i| {
            if (i > 0) line.append(c.arena, '|') catch return error.WriteFailed;
            line.appendSlice(c.arena, v orelse "NULL") catch return error.WriteFailed;
        }
        c.rows.append(c.arena, line.toOwnedSlice(c.arena) catch return error.WriteFailed) catch return error.WriteFailed;
    }
    pub fn report(_: RowCollector, _: Report) !void {}
};

fn runSql(io: Io, db: *Database, diag: *Diagnostics, arena: Allocator, sql: []const u8) ![]const []const u8 {
    var interrupt: Interrupt = .{ .io = io };
    var tx: Transaction = undefined;
    tx.init(testing.allocator, &db.catalog, &db.transactions, &db.locks, &interrupt, 1);
    defer tx.deinit();
    errdefer tx.rollback();

    var rows: std.ArrayList([]const u8) = .empty;
    const statements = try parser.parse(diag, arena, sql);
    for (statements) |stmt| {
        var ctx: statement.Context = .{
            .gpa = testing.allocator,
            .rt = .{
                .diag = diag,
                .arena = arena,
                .interrupt = &interrupt,
                .catalog = &tx.catalog,
                .user = "postgres",
                .database = "postgres",
            },
            .tx = &tx,
            .search_path = "public",
        };
        _ = try statement.run(&ctx, RowCollector{ .arena = arena, .rows = &rows }, stmt.kind, sql);
    }
    try tx.commit(diag);
    return rows.items;
}

test "wave 095: envelope encryption leaves zero plaintext in bucket, guards against tampering, and rotates keys" {
    var sim: Sim = .init(testing.allocator, 950);
    defer sim.deinit();

    var raw_blobs: MemoryBlobStore = .init(testing.allocator, sim.io());
    defer raw_blobs.deinit();

    const k1: Key = @splat(0x11);
    const k2: Key = @splat(0x22);
    const k3: Key = @splat(0x33);
    var keyring: KeyRing = try .init(testing.allocator, sim.io(), 1, k1);
    defer keyring.deinit();

    var enc: EncryptedBlobStore = .init(testing.allocator, sim.io(), raw_blobs.store(), &keyring);
    const bs = enc.store();

    // Multi-chunk object (> 128 KiB) + empty object + key-swap tamper check.
    var large_plain = try testing.allocator.alloc(u8, 150_000);
    defer testing.allocator.free(large_plain);
    const secret_marker = "TOP-SECRET-CUSTOMER-SSN-999-88-7777";
    for (0..large_plain.len) |i| large_plain[i] = @intCast((i * 13 + 7) & 0xff);
    @memcpy(large_plain[65520 .. 65520 + secret_marker.len], secret_marker); // Straddles chunk boundary 65536!

    _ = try bs.put("layers/big", large_plain, .absent);
    _ = try bs.put("empty", "", .absent);

    // 1. Verify head() and list() project exact plaintext sizes.
    try testing.expectEqual(@as(u64, 150_000), (try bs.head("layers/big")).size);
    try testing.expectEqual(@as(u64, 0), (try bs.head("empty")).size);
    const listed = try bs.list(testing.allocator, "");
    defer BlobStore.freeList(testing.allocator, listed);
    try testing.expectEqual(@as(usize, 2), listed.len);

    // 2. Verify ZERO plaintext in underlying bucket!
    const raw_big = try raw_blobs.store().get(testing.allocator, "layers/big");
    defer testing.allocator.free(raw_big.bytes);
    try testing.expect(std.mem.find(u8, raw_big.bytes, secret_marker) == null);
    try testing.expectEqualStrings(magic, raw_big.bytes[0..8]);

    // 3. Cross-chunk range read works accurately!
    var slice_buf: [secret_marker.len]u8 = undefined;
    const n_read = try bs.read("layers/big", 65520, &slice_buf);
    try testing.expectEqual(secret_marker.len, n_read);
    try testing.expectEqualStrings(secret_marker, &slice_buf);

    // Read in chunk 2 (> 65536 offset, testing non-zero first_chunk path).
    var tail_buf: [128]u8 = undefined;
    const n_tail = try bs.read("layers/big", 131_100, &tail_buf);
    try testing.expectEqual(@as(usize, 128), n_tail);
    try testing.expectEqualSlices(u8, large_plain[131_100..131_228], &tail_buf);

    // 4. Key-swap attack: copying raw encrypted bytes of `layers/big` under another key fails AEAD!
    _ = try raw_blobs.store().put("layers/swapped", raw_big.bytes, .none);
    try testing.expectError(error.AccessDenied, bs.get(testing.allocator, "layers/swapped"));
    try raw_blobs.store().delete("layers/swapped");

    // 5. Rotate keys (k1 -> k2 via fast DEK re-wrap), retire k1, verify reads still work!
    try keyring.addKey(2, k2);
    try keyring.setActiveKey(2);
    const rep1 = try enc.rotateKeys(.{ .mode = .rewrap_dek });
    try testing.expectEqual(@as(usize, 2), rep1.rotated);
    try keyring.retireKey(1);

    try testing.expectEqual(@as(u32, 2), try enc.objectKekId("layers/big"));
    const got_after_k2 = try bs.get(testing.allocator, "layers/big");
    defer testing.allocator.free(got_after_k2.bytes);
    try testing.expectEqualSlices(u8, large_plain, got_after_k2.bytes);

    // 6. Rotate keys again (k2 -> k3 via full payload re-encryption), retire k2!
    try keyring.addKey(3, k3);
    try keyring.setActiveKey(3);
    const rep2 = try enc.rotateKeys(.{ .mode = .reencrypt_payload });
    try testing.expectEqual(@as(usize, 2), rep2.rotated);
    try keyring.retireKey(2);

    const got_after_k3 = try bs.get(testing.allocator, "layers/big");
    defer testing.allocator.free(got_after_k3.bytes);
    try testing.expectEqualSlices(u8, large_plain, got_after_k3.bytes);
}

test "wave 095: end-to-end Database over encrypted S3 bucket with SSE options and live key rotation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var sim: Sim = .init(testing.allocator, 951);
    defer sim.deinit();

    var service: FakeS3 = .init(testing.allocator, sim.io(), 951);
    defer service.deinit();
    service.require_sse = true;

    const sources = [_]s3_creds.Source{.{ .static = .{ .access_key = "key", .secret_key = "secret" } }};
    var provider: s3_creds.Provider = .init(testing.allocator, sim.io(), service.transport(), &sources);
    defer provider.deinit();

    // Test SSE-KMS and SSE-C enforcement on FakeS3 + Client.
    const sse_c_key: [32]u8 = @splat(0x7a);
    var client: s3_client.Client = .{
        .io = sim.io(),
        .gpa = testing.allocator,
        .transport = service.transport(),
        .endpoint = try .init(arena.allocator(), .{
            .bucket = FakeS3.bucket,
            .prefix = "encdb/",
            .url = "https://" ++ FakeS3.host,
        }),
        .credentials = &provider,
        .options = .{
            .part_size = 64 * 1024, // Also exercises multipart SSE-C if objects exceed 64 KiB!
            .sse = .{ .customer_key = sse_c_key },
        },
    };
    const raw_s3 = s3_store.store(&client);

    // Also wrap with client-side envelope encryption!
    var keyring: KeyRing = try .init(testing.allocator, sim.io(), 10, @splat(0xa5));
    defer keyring.deinit();
    var enc_store: EncryptedBlobStore = .init(testing.allocator, sim.io(), raw_s3, &keyring);

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    const db_opts: @import("../database.zig").Options = .{
        .cache_size = 16 * page_size,
        .segment_blocks = 4,
        .wal = .{ .segment_size = 32_768, .buffer_size = 2 * @import("../wal.zig").max_record_len },
        .s3 = .{
            .blob_store = enc_store.store(),
            .commit_durability = .remote,
            .disk_cache_size = 0,
        },
    };

    try Database.create(sim.io(), testing.allocator, &diag, sim.files(), db_opts);
    {
        var db: Database = undefined;
        try db.open(sim.io(), testing.allocator, &diag, sim.files(), db_opts);
        defer db.close();

        _ = try runSql(sim.io(), &db, &diag, arena.allocator(), "create table secrets (id int, token text)");
        _ = try runSql(sim.io(), &db, &diag, arena.allocator(), "insert into secrets values (1, 'CLASSIFIED-ALPHA-TOKEN')");
        try db.checkpoint(&diag);
        _ = try runSql(sim.io(), &db, &diag, arena.allocator(), "insert into secrets values (2, 'CLASSIFIED-BRAVO-TOKEN')");
    }

    // Inspect EVERY raw object stored inside FakeS3:
    //  - None may contain "CLASSIFIED-ALPHA-TOKEN", "CLASSIFIED-BRAVO-TOKEN", "DGRSMAN", "DGRSLYR", or "DGRSWAL"!
    //  - Every object must carry SSE-C metadata in FakeS3!
    try testing.expect(service.objects.count() > 0);
    for (service.objects.values()) |obj| {
        try testing.expectEqualStrings("SSE-C", obj.sse.algorithm);
        try testing.expect(obj.sse.customer_key_md5.len > 0);
        try testing.expectEqualStrings(magic, obj.bytes[0..8]);
        try testing.expect(std.mem.find(u8, obj.bytes, "CLASSIFIED") == null);
        try testing.expect(std.mem.find(u8, obj.bytes, "DGRSMAN") == null);
        try testing.expect(std.mem.find(u8, obj.bytes, "DGRSLYR") == null);
        try testing.expect(std.mem.find(u8, obj.bytes, "DGRSWAL") == null);
    }

    // Without matching SSE-C key, S3 itself denies reads.
    var wrong_client = client;
    wrong_client.options.sse = .none;
    try testing.expectError(error.AccessDenied, s3_store.store(&wrong_client).get(testing.allocator, "manifest"));

    // Rotate client-side master key (10 -> 20) and retire key 10, then cold-boot Database into a fresh machine!
    try keyring.addKey(20, @splat(0x5c));
    try keyring.setActiveKey(20);
    const rot = try enc_store.rotateKeys(.{ .mode = .rewrap_dek });
    try testing.expect(rot.rotated > 0);
    try keyring.retireKey(10);

    var sim2: Sim = .init(testing.allocator, 952);
    defer sim2.deinit();
    var db2: Database = undefined;
    try db2.open(sim2.io(), testing.allocator, &diag, sim2.files(), db_opts);
    defer db2.close();

    const rows = try runSql(sim2.io(), &db2, &diag, arena.allocator(), "select id, token from secrets order by id");
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("1|CLASSIFIED-ALPHA-TOKEN", rows[0]);
    try testing.expectEqualStrings("2|CLASSIFIED-BRAVO-TOKEN", rows[1]);
}
