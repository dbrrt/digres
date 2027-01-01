//! How changes to single pages are logged and found again. What a change does is the business of
//! its resource, such as the heap.
//!
//! The payload of a record is
//!
//!     relation u32 | fork u8 | block u32 | start u8 | page kind u8 | [image] | data
//!
//! The first change to a page after a checkpoint brings an image of the page before the change. A
//! crash can tear the page in storage, and then recovery starts from the image.

const std = @import("std");
const buffer_pool = @import("buffer_pool.zig");
const Buffer = buffer_pool.Buffer;
const BufferPool = buffer_pool.BufferPool;
const encoding = @import("encoding.zig");
const page_mod = @import("page.zig");
const Lsn = page_mod.Lsn;
const Page = page_mod.Page;
const PageId = @import("page_store.zig").PageId;
const Fork = @import("page_store.zig").Fork;
const wal_mod = @import("wal.zig");

pub const Error = buffer_pool.Error;

/// What the change is applied to.
const Start = enum(u8) {
    /// The page in storage.
    stored = 0,
    /// The image in the record.
    image = 1,
    /// An empty page.
    empty = 2,
};

const header_len = 11;

/// Logs a change to a page and returns the page, ready for the change. An error means that there
/// must be no change. A new page is initialized. The bytes between slots and items do not survive,
/// so pages that use them (see `Page.body`) cannot be logged like this.
pub fn begin(buffer: Buffer, page_kind: u8, resource: wal_mod.Resource, kind: u8, data: [2][]const u8) Error!*Page {
    // The page must count as changed before the record exists. Otherwise a checkpoint that begins
    // in between would neither replay the record nor write the page.
    const page = buffer.pageMut();
    const is_new = page.isNew();
    var end: Lsn = 0;
    if (buffer.pool.wal) |wal| end = while (true) {
        const redo = wal.redo.load(.acquire);
        const start: Start = if (is_new) .empty else if (page.lsn() <= redo) .image else .stored;
        const id = buffer.id();
        var header_buffer: [header_len + 4]u8 = undefined;
        var header: encoding.Encoder = .{ .buffer = &header_buffer };
        header.int(u32, id.relation.id);
        header.int(u8, @intFromEnum(id.relation.fork));
        header.int(u32, id.block);
        header.int(u8, @intFromEnum(start));
        header.int(u8, page_kind);
        var image: [2][]const u8 = .{ "", "" };
        if (start == .image) {
            const hole = page.hole();
            header.int(u16, hole.start);
            header.int(u16, hole.end);
            image = .{ page.bytes[0..hole.start], page.bytes[hole.end..] };
        }
        const parts = [_][]const u8{ header.written(), image[0], image[1], data[0], data[1] };
        if (try wal.appendSince(redo, resource, kind, &parts)) |range| break range.end;
    };
    if (is_new) page.init(page_kind);
    if (end > 0) page.setLsn(end);
    return page;
}

/// A change from the log.
pub const Change = struct {
    id: PageId,
    start: Start,
    page_kind: u8,
    hole_start: u16 = 0,
    hole_end: u16 = 0,
    image: []const u8 = "",
    data: []const u8,

    pub fn decode(payload: []const u8) encoding.Decoder.Error!Change {
        var d: encoding.Decoder = .{ .buffer = payload };
        const relation = try d.int(u32);
        const fork = std.enums.fromInt(Fork, try d.int(u8)) orelse return error.Corrupt;
        const block = try d.int(u32);
        const start = std.enums.fromInt(Start, try d.int(u8)) orelse return error.Corrupt;
        var change: Change = .{
            .id = .{ .relation = .{ .id = relation, .fork = fork }, .block = block },
            .start = start,
            .page_kind = try d.int(u8),
            .data = "",
        };
        if (start == .image) {
            change.hole_start = try d.int(u16);
            change.hole_end = try d.int(u16);
            if (change.hole_start > change.hole_end or change.hole_end > page_mod.size) return error.Corrupt;
            change.image = try d.raw(@as(usize, change.hole_start) + page_mod.size - change.hole_end);
        }
        change.data = payload[d.pos..];
        return change;
    }

    /// The page, ready for the change, or null if it has the change already. `end` is that of the
    /// record. The relation must exist.
    pub fn open(change: Change, pool: *BufferPool, end: Lsn) Error!?Buffer {
        try pool.ensureBlocks(change.id.relation, change.id.block + 1);
        const buffer = if (change.start == .stored)
            try pool.get(change.id, .exclusive)
        else
            try pool.getToReplace(change.id);
        errdefer buffer.release();
        switch (change.start) {
            .stored => {
                if (buffer.page().isNew()) return error.Corrupt;
                if (buffer.page().lsn() >= end) {
                    buffer.release();
                    return null;
                }
            },
            // Even if the page is newer: later records bring it forward again.
            .image => {
                const bytes = &buffer.pageMut().bytes;
                @memcpy(bytes[0..change.hole_start], change.image[0..change.hole_start]);
                @memset(bytes[change.hole_start..change.hole_end], 0);
                @memcpy(bytes[change.hole_end..], change.image[change.hole_start..]);
            },
            .empty => buffer.pageMut().init(change.page_kind),
        }
        buffer.pageMut().setLsn(end);
        return buffer;
    }
};
