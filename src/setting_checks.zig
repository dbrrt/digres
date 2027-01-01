//! Checks for settings whose values need more than their kind. Each returns the value to keep.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;
const Value = @import("config.zig").Value;
const invalidValue = @import("config.zig").invalidValue;

pub const Check = fn (diag: *Diagnostics, io: Io, arena: Allocator, name: []const u8, value: Value, current: Value) Error!Value;

pub fn onlyOn(diag: *Diagnostics, _: Io, _: Allocator, name: []const u8, value: Value, _: Value) Error!Value {
    if (value.boolean) return value;
    return diag.fail(.feature_not_supported, "parameter \"{s}\" cannot be turned off", .{name});
}

pub fn onlyEmpty(diag: *Diagnostics, _: Io, _: Allocator, name: []const u8, value: Value, _: Value) Error!Value {
    if (value.string.len == 0) return .{ .string = "" };
    return invalidValue(diag, name, value.string);
}

/// Case and punctuation do not matter in names of encodings.
pub fn clientEncoding(diag: *Diagnostics, _: Io, _: Allocator, name: []const u8, value: Value, _: Value) Error!Value {
    var buffer: [16]u8 = undefined;
    var len: usize = 0;
    for (value.string) |c| if (std.ascii.isAlphanumeric(c)) {
        if (len == buffer.len) break;
        buffer[len] = std.ascii.toLower(c);
        len += 1;
    };
    const known = [_][2][]const u8{ .{ "utf8", "UTF8" }, .{ "unicode", "UTF8" }, .{ "sqlascii", "SQL_ASCII" } };
    for (known) |entry| if (std.mem.eql(u8, buffer[0..len], entry[0])) return .{ .string = entry[1] };
    const err = invalidValue(diag, name, value.string);
    diag.setHint("Only UTF8 and SQL_ASCII are supported.", .{});
    return err;
}

/// A style, an order, or both. What is not given stays, but German dates start with the day.
pub fn dateStyle(diag: *Diagnostics, _: Io, arena: Allocator, name: []const u8, value: Value, current: Value) Error!Value {
    const comma = std.mem.indexOf(u8, current.string, ", ").?;
    var style = current.string[0..comma];
    var order = current.string[comma + 2 ..];
    var has_order = false;

    const words = [_]struct { []const u8, enum { style, order }, []const u8 }{
        .{ "iso", .style, "ISO" },       .{ "sql", .style, "SQL" },      .{ "postgres", .style, "Postgres" },
        .{ "german", .style, "German" }, .{ "ymd", .order, "YMD" },      .{ "dmy", .order, "DMY" },
        .{ "euro", .order, "DMY" },      .{ "european", .order, "DMY" }, .{ "mdy", .order, "MDY" },
        .{ "us", .order, "MDY" },        .{ "noneuro", .order, "MDY" },  .{ "noneuropean", .order, "MDY" },
    };
    var parts = std.mem.splitScalar(u8, value.string, ',');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\"");
        if (std.ascii.eqlIgnoreCase(part, "default")) {
            style = "ISO";
            order = "MDY";
            continue;
        }
        const word = for (words) |word| {
            if (std.ascii.eqlIgnoreCase(part, word[0])) break word;
        } else {
            const err = invalidValue(diag, name, value.string);
            diag.setDetail("Unrecognized key word: \"{s}\".", .{part});
            return err;
        };
        switch (word[1]) {
            .style => {
                style = word[2];
                if (!has_order and std.mem.eql(u8, style, "German")) order = "DMY";
            },
            .order => {
                order = word[2];
                has_order = true;
            },
        }
    }
    return .{ .string = std.fmt.allocPrint(arena, "{s}, {s}", .{ style, order }) catch return diag.outOfMemory() };
}

/// UTC, a number of hours, or a name that the system's time zone data knows.
pub fn timeZone(diag: *Diagnostics, io: Io, arena: Allocator, name: []const u8, value: Value, _: Value) Error!Value {
    const text = value.string;
    for ([_][]const u8{ "UTC", "GMT" }) |zone| if (std.ascii.eqlIgnoreCase(text, zone)) return .{ .string = zone };

    if (std.fmt.parseFloat(f64, text)) |hours| {
        if (!(@abs(hours) < 168)) return invalidValue(diag, name, text);
        const minutes: u32 = @intFromFloat(@round(@abs(hours) * 60));
        const sign: u8, const opposite: u8 = if (hours < 0) .{ '-', '+' } else .{ '+', '-' };
        // The form of POSIX, where zones east of Greenwich are negative.
        const zone = if (minutes % 60 == 0)
            std.fmt.allocPrint(arena, "<{c}{d:0>2}>{c}{d:0>2}", .{ sign, minutes / 60, opposite, minutes / 60 })
        else
            std.fmt.allocPrint(arena, "<{c}{d:0>2}:{d:0>2}>{c}{d:0>2}:{d:0>2}", .{ sign, minutes / 60, minutes % 60, opposite, minutes / 60, minutes % 60 });
        return .{ .string = zone catch return diag.outOfMemory() };
    } else |_| {}

    // The name becomes part of a path.
    if (text.len == 0 or text.len > 64 or text[0] == '/') return invalidValue(diag, name, text);
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "/_+-", c) == null) {
        return invalidValue(diag, name, text);
    };
    var buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "/usr/share/zoneinfo/{s}", .{text}) catch unreachable;
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return invalidValue(diag, name, text);
    if (stat.kind != .file) return invalidValue(diag, name, text);
    return .{ .string = arena.dupe(u8, text) catch return diag.outOfMemory() };
}

test "names of time zones cannot leave their directory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    for ([_][]const u8{ "../../../etc/passwd", "/etc/passwd", "Nope/Zone", "", "nan", "1e9", "a\x00b" }) |text| {
        const value: Value = .{ .string = text };
        try std.testing.expectError(error.SqlError, timeZone(&diag, std.testing.io, arena.allocator(), "TimeZone", value, value));
        try std.testing.expectEqualStrings("22023", diag.report.?.state.code());
    }
}
