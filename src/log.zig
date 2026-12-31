//! Leveled logs, one line per entry, with `key=value` fields.

const std = @import("std");
const Io = std.Io;
const Writer = std.Io.Writer;

pub const Level = enum {
    debug,
    info,
    warning,
    err,

    fn text(level: Level) []const u8 {
        return switch (level) {
            .debug => "DEBUG",
            .info => "INFO",
            .warning => "WARNING",
            .err => "ERROR",
        };
    }
};

/// Wraps sensitive bytes so that printing them, in a log or any other text, hides them.
pub const Secret = struct {
    bytes: []const u8,

    pub fn format(_: Secret, writer: *Writer) Writer.Error!void {
        try writer.writeAll("[redacted]");
    }
};

pub const Logger = struct {
    io: Io,
    writer: *Writer,
    min_level: Level = .info,
    mutex: Io.Mutex = .init,

    /// Logs without session context. `fields` is a struct such as `.{ .port = 5432 }`.
    pub fn log(logger: *Logger, level: Level, message: []const u8, fields: anytype) void {
        logger.write(level, null, message, fields);
    }

    pub fn session(logger: *Logger, id: u32) SessionLogger {
        return .{ .logger = logger, .id = id };
    }

    fn write(logger: *Logger, level: Level, session_id: ?u32, message: []const u8, fields: anytype) void {
        if (@intFromEnum(level) < @intFromEnum(logger.min_level)) return;
        const now = Io.Clock.real.now(logger.io);

        logger.mutex.lockUncancelable(logger.io);
        defer logger.mutex.unlock(logger.io);
        // There is nowhere to report a failure to log.
        writeEntry(logger.writer, now, level, session_id, message, fields) catch {};
        logger.writer.flush() catch {};
    }
};

pub const SessionLogger = struct {
    logger: *Logger,
    id: u32,

    pub fn log(s: SessionLogger, level: Level, message: []const u8, fields: anytype) void {
        s.logger.write(level, s.id, message, fields);
    }
};

fn writeEntry(
    w: *Writer,
    now: Io.Timestamp,
    level: Level,
    session_id: ?u32,
    message: []const u8,
    fields: anytype,
) Writer.Error!void {
    try writeTime(w, now);
    try w.print(" {s}", .{level.text()});
    if (session_id) |id| try w.print(" session={d}", .{id});
    try w.writeByte(' ');
    try writeEscaped(w, message);
    inline for (@typeInfo(@TypeOf(fields)).@"struct".fields) |field| {
        try w.print(" {s}=", .{field.name});
        try writeValue(w, @field(fields, field.name));
    }
    try w.writeByte('\n');
}

fn writeTime(w: *Writer, now: Io.Timestamp) Writer.Error!void {
    const ms: u64 = @intCast(@max(0, now.toMilliseconds()));
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = seconds.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,         month_day.month.numeric(), month_day.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
        ms % 1000,
    });
}

fn writeValue(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == Secret) return value.format(w);
    switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float => try w.print("{d}", .{value}),
        .bool => try w.print("{}", .{value}),
        .@"enum", .error_set => try w.print("{t}", .{value}),
        else => {
            try w.writeByte('"');
            try writeEscaped(w, value);
            try w.writeByte('"');
        },
    }
}

/// Keeps an entry on one line, so that logged data cannot pose as another entry.
fn writeEscaped(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |c| switch (c) {
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0...8, 11, 12, 14...31, 127 => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
}

test "entry format" {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const time: Io.Timestamp = .{ .nanoseconds = 1_700_000_000_123 * std.time.ns_per_ms };
    try writeEntry(&w, time, .warning, 7, "slow\nquery", .{
        .ms = 12,
        .sql = "SELECT \"a\"",
        .ok = false,
        .cause = error.Timeout,
    });
    try std.testing.expectEqualStrings(
        "2023-11-14T22:13:20.123Z WARNING session=7 slow\\nquery ms=12 " ++
            "sql=\"SELECT \\\"a\\\"\" ok=false cause=Timeout\n",
        w.buffered(),
    );
}

test "secrets never reach the output" {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var logger: Logger = .{ .io = std.testing.io, .writer = &w };
    const secret: Secret = .{ .bytes = "hunter2" };

    logger.log(.err, "login failed", .{ .password = secret });
    try w.print("{f}", .{secret});
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "password=[redacted]") != null);
}

test "entries below the minimum level are dropped" {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var logger: Logger = .{ .io = std.testing.io, .writer = &w };
    logger.session(1).log(.debug, "hidden", .{});
    try std.testing.expectEqualStrings("", w.buffered());
}
