//! Just enough XML to read the answers of S3: elements and their text. Attributes are skipped.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidXml, OutOfMemory };

/// The text of the first element called `name`, without what is around it.
pub fn find(arena: Allocator, document: []const u8, name: []const u8) Error!?[]const u8 {
    var elements = iterate(document, name);
    return if (try elements.next()) |content| try decode(arena, content) else null;
}

/// Goes through the elements called `name`, wherever they are. They can't contain each other.
pub fn iterate(document: []const u8, name: []const u8) Iterator {
    return .{ .rest = document, .name = name };
}

pub const Iterator = struct {
    rest: []const u8,
    name: []const u8,

    /// What is between the tags, not decoded.
    pub fn next(it: *Iterator) error{InvalidXml}!?[]const u8 {
        while (try it.nextTag()) |tag| {
            if (tag.kind == .close or !std.mem.eql(u8, tag.name, it.name)) continue;
            if (tag.kind == .empty) return "";
            const content = it.rest;
            while (try it.nextTag()) |end| {
                if (end.kind != .close or !std.mem.eql(u8, end.name, it.name)) continue;
                return content[0 .. content.len - it.rest.len - end.len];
            }
            return error.InvalidXml;
        }
        return null;
    }

    const Tag = struct { kind: enum { open, close, empty, other }, name: []const u8, len: usize };

    fn nextTag(it: *Iterator) error{InvalidXml}!?Tag {
        const start = std.mem.findScalar(u8, it.rest, '<') orelse return null;
        const end = std.mem.findScalarPos(u8, it.rest, start, '>') orelse return error.InvalidXml;
        const inside = it.rest[start + 1 .. end];
        it.rest = it.rest[end + 1 ..];
        if (inside.len == 0) return error.InvalidXml;
        const len = end + 1 - start;
        if (inside[0] == '?' or inside[0] == '!') return .{ .kind = .other, .name = "", .len = len };
        if (inside[0] == '/') return .{ .kind = .close, .name = std.mem.trimEnd(u8, inside[1..], " "), .len = len };
        const name_end = std.mem.findAny(u8, inside, " \t\r\n/") orelse inside.len;
        return .{
            .kind = if (inside[inside.len - 1] == '/') .empty else .open,
            .name = inside[0..name_end],
            .len = len,
        };
    }
};

pub fn decode(arena: Allocator, text: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '&')) |start| {
        try out.appendSlice(arena, rest[0..start]);
        const end = std.mem.findScalarPos(u8, rest, start, ';') orelse return error.InvalidXml;
        const name = rest[start + 1 .. end];
        rest = rest[end + 1 ..];
        const named = [_]struct { []const u8, u8 }{ .{ "lt", '<' }, .{ "gt", '>' }, .{ "amp", '&' }, .{ "quot", '"' }, .{ "apos", '\'' } };
        for (named) |entity| {
            if (!std.mem.eql(u8, name, entity[0])) continue;
            try out.append(arena, entity[1]);
            break;
        } else {
            if (name.len < 2 or name[0] != '#') return error.InvalidXml;
            const point = (if (name[1] == 'x') std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10)) catch
                return error.InvalidXml;
            var buffer: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(point, &buffer) catch return error.InvalidXml;
            try out.appendSlice(arena, buffer[0..len]);
        }
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

pub fn appendEncoded(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| switch (c) {
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '&' => try out.appendSlice(arena, "&amp;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        else => try out.append(arena, c),
    };
}

test "read elements" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const document =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<List xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Token/><Name>a</Name>
        \\<Item><Key>x&amp;y&#x41;&#10;</Key><Size>3</Size></Item><Item ><Key>b</Key></Item></List>
    ;
    try testing.expectEqualStrings("a", (try find(arena, document, "Name")).?);
    try testing.expectEqualStrings("", (try find(arena, document, "Token")).?);
    try testing.expectEqual(null, try find(arena, document, "Nam"));
    var items = iterate(document, "Item");
    try testing.expectEqualStrings("x&yA\n", (try find(arena, (try items.next()).?, "Key")).?);
    try testing.expectEqualStrings("b", (try find(arena, (try items.next()).?, "Key")).?);
    try testing.expectEqual(null, try items.next());
    for ([_][]const u8{ "<a>", "<a", "<>", "<a><b></a" }) |bad| try testing.expectError(error.InvalidXml, find(arena, bad, "a"));
    for ([_][]const u8{ "&x;", "&lt", "&#;", "&#xD800;" }) |bad| try testing.expectError(error.InvalidXml, decode(arena, bad));
}
