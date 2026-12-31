//! Server settings. A value comes from the highest source that sets it: flag, file, or default.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;

pub const Source = enum { default, file, flag };

const Unit = enum { none, bytes, milliseconds };

const Kind = union(enum) {
    boolean: bool,
    integer: struct { default: i64, min: i64, max: i64, unit: Unit = .none },
    string: []const u8,
    choice: struct { default: []const u8, values: []const []const u8 },
};

const Definition = struct {
    name: []const u8,
    kind: Kind,
    description: []const u8,
};

const kib = 1024;
const mib = 1024 * kib;

pub const definitions = [_]Definition{
    .{
        .name = "listen_address",
        .kind = .{ .string = "127.0.0.1" },
        .description = "Address the server listens on",
    },
    .{
        .name = "port",
        .kind = .{ .integer = .{ .default = 5432, .min = 1, .max = 65535 } },
        .description = "TCP port the server listens on",
    },
    .{
        .name = "max_connections",
        .kind = .{ .integer = .{ .default = 100, .min = 1, .max = 10_000 } },
        .description = "Maximum number of concurrent connections",
    },
    .{
        .name = "shared_buffers",
        .kind = .{ .integer = .{ .default = 128 * mib, .min = 128 * kib, .max = 1 << 44, .unit = .bytes } },
        .description = "Memory for the shared page cache",
    },
    .{
        .name = "query_memory_limit",
        .kind = .{ .integer = .{ .default = 256 * mib, .min = 64 * kib, .max = 1 << 44, .unit = .bytes } },
        .description = "Memory one query may use",
    },
    .{
        .name = "statement_timeout",
        .kind = .{ .integer = .{ .default = 0, .min = 0, .max = 1 << 31, .unit = .milliseconds } },
        .description = "Time a statement may run, 0 for no limit",
    },
    .{
        .name = "log_level",
        .kind = .{ .choice = .{ .default = "info", .values = &.{ "debug", "info", "warning", "error" } } },
        .description = "Lowest level that is logged",
    },
    .{
        .name = "fsync",
        .kind = .{ .boolean = true },
        .description = "Wait for data to reach stable storage",
    },
};

pub const Value = union(enum) {
    boolean: bool,
    integer: i64,
    string: []const u8,
};

const Setting = struct { value: Value, source: Source };

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    settings: [definitions.len]Setting,

    pub fn init(gpa: Allocator) Config {
        var settings: [definitions.len]Setting = undefined;
        for (definitions, &settings) |definition, *setting| {
            setting.* = .{ .source = .default, .value = switch (definition.kind) {
                .boolean => |default| .{ .boolean = default },
                .integer => |integer| .{ .integer = integer.default },
                .string => |default| .{ .string = default },
                .choice => |choice| .{ .string = choice.default },
            } };
        }
        return .{ .arena = .init(gpa), .settings = settings };
    }

    pub fn deinit(config: *Config) void {
        config.arena.deinit();
        config.* = undefined;
    }

    pub fn getBoolean(config: *const Config, comptime name: []const u8) bool {
        return config.settings[comptime indexOf(name).?].value.boolean;
    }

    pub fn getInteger(config: *const Config, comptime name: []const u8) i64 {
        return config.settings[comptime indexOf(name).?].value.integer;
    }

    pub fn getString(config: *const Config, comptime name: []const u8) []const u8 {
        return config.settings[comptime indexOf(name).?].value.string;
    }

    /// Sets a value from text. A value from a higher source stays, but the text is still checked.
    pub fn set(config: *Config, diag: *Diagnostics, name: []const u8, text: []const u8, source: Source) Error!void {
        const index = indexOf(name) orelse
            return diag.fail(.undefined_object, "unrecognized configuration parameter \"{s}\"", .{name});
        var value = try parseValue(diag, definitions[index], text);
        if (@intFromEnum(source) < @intFromEnum(config.settings[index].source)) return;
        if (value == .string) {
            value.string = config.arena.allocator().dupe(u8, value.string) catch return diag.outOfMemory();
        }
        config.settings[index] = .{ .value = value, .source = source };
    }

    /// Applies the text of a settings file: `name = value` lines with `#` comments.
    pub fn applyFile(config: *Config, diag: *Diagnostics, text: []const u8) Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        while (lines.next()) |raw| {
            number += 1;
            config.applyLine(diag, raw) catch |err| {
                diag.setDetail("Line {d} of the configuration file.", .{number});
                return err;
            };
        }
    }

    fn applyLine(config: *Config, diag: *Diagnostics, raw: []const u8) Error!void {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') return;

        const equals = std.mem.indexOfScalar(u8, line, '=') orelse
            return diag.fail(.config_file_error, "expected \"name = value\"", .{});
        const name = std.mem.trim(u8, line[0..equals], " \t");
        const rest = std.mem.trim(u8, line[equals + 1 ..], " \t");

        if (rest.len == 0 or rest[0] != '\'') {
            const end = std.mem.indexOfScalar(u8, rest, '#') orelse rest.len;
            return config.set(diag, name, std.mem.trim(u8, rest[0..end], " \t"), .file);
        }

        // Quoted: two quotes in a row stand for one.
        var buffer: [1024]u8 = undefined;
        var len: usize = 0;
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (rest[i] == '\'') {
                if (i + 1 == rest.len or rest[i + 1] != '\'') break;
                i += 1;
            }
            if (len == buffer.len) return diag.fail(.config_file_error, "value is too long", .{});
            buffer[len] = rest[i];
            len += 1;
        } else return diag.fail(.config_file_error, "unterminated quoted value", .{});

        const tail = std.mem.trim(u8, rest[i + 1 ..], " \t");
        if (tail.len != 0 and tail[0] != '#') {
            return diag.fail(.config_file_error, "unexpected text after quoted value", .{});
        }
        return config.set(diag, name, buffer[0..len], .file);
    }
};

fn indexOf(name: []const u8) ?usize {
    @setEvalBranchQuota(10_000);
    for (definitions, 0..) |definition, i| {
        if (std.ascii.eqlIgnoreCase(definition.name, name)) return i;
    }
    return null;
}

fn parseValue(diag: *Diagnostics, definition: Definition, text: []const u8) Error!Value {
    switch (definition.kind) {
        .boolean => {
            for ([_][]const u8{ "on", "true", "yes", "1" }) |word| {
                if (std.ascii.eqlIgnoreCase(text, word)) return .{ .boolean = true };
            }
            for ([_][]const u8{ "off", "false", "no", "0" }) |word| {
                if (std.ascii.eqlIgnoreCase(text, word)) return .{ .boolean = false };
            }
            return diag.fail(.invalid_parameter_value, "parameter \"{s}\" requires a Boolean value", .{definition.name});
        },
        .integer => |integer| {
            const number = parseInteger(text, integer.unit) orelse return invalidValue(diag, definition, text);
            if (number < integer.min or number > integer.max) {
                return diag.fail(
                    .invalid_parameter_value,
                    "{d} is outside the valid range for parameter \"{s}\" ({d} .. {d})",
                    .{ number, definition.name, integer.min, integer.max },
                );
            }
            return .{ .integer = number };
        },
        .string => return .{ .string = text },
        .choice => |choice| {
            for (choice.values) |value| {
                if (std.ascii.eqlIgnoreCase(text, value)) return .{ .string = value };
            }
            return invalidValue(diag, definition, text);
        },
    }
}

fn invalidValue(diag: *Diagnostics, definition: Definition, text: []const u8) Error {
    return diag.fail(
        .invalid_parameter_value,
        "invalid value for parameter \"{s}\": \"{s}\"",
        .{ definition.name, text },
    );
}

/// Without a suffix, the number is in the base unit: bytes or milliseconds.
fn parseInteger(text: []const u8, unit: Unit) ?i64 {
    const digits_end = std.mem.indexOfNone(u8, text, "-0123456789") orelse text.len;
    const number = std.fmt.parseInt(i64, text[0..digits_end], 10) catch return null;
    const suffix = std.mem.trim(u8, text[digits_end..], " ");
    if (suffix.len == 0) return number;

    const Suffix = struct { []const u8, i64 };
    const suffixes: []const Suffix = switch (unit) {
        .none => &.{},
        .bytes => &.{ .{ "B", 1 }, .{ "kB", kib }, .{ "MB", mib }, .{ "GB", 1024 * mib }, .{ "TB", 1024 * 1024 * mib } },
        .milliseconds => &.{ .{ "ms", 1 }, .{ "s", 1000 }, .{ "min", 60_000 }, .{ "h", 3_600_000 }, .{ "d", 86_400_000 } },
    };
    for (suffixes) |entry| {
        if (std.mem.eql(u8, suffix, entry[0])) return std.math.mul(i64, number, entry[1]) catch null;
    }
    return null;
}

test "flags win over the file, which wins over defaults" {
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    var config: Config = .init(std.testing.allocator);
    defer config.deinit();

    try std.testing.expectEqual(5432, config.getInteger("port"));
    try config.set(&diag, "port", "6000", .flag);
    try config.applyFile(&diag,
        \\# comment
        \\port = 7000
        \\shared_buffers = 64MB   # trailing comment
        \\statement_timeout = '2 min'
        \\listen_address = 'it''s # here'
        \\FSYNC = off
    );
    try std.testing.expectEqual(6000, config.getInteger("port"));
    try std.testing.expectEqual(64 * mib, config.getInteger("shared_buffers"));
    try std.testing.expectEqual(120_000, config.getInteger("statement_timeout"));
    try std.testing.expectEqualStrings("it's # here", config.getString("listen_address"));
    try std.testing.expectEqual(false, config.getBoolean("fsync"));
    try std.testing.expectEqualStrings("info", config.getString("log_level"));
}

test "invalid settings are refused with the right code" {
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    var config: Config = .init(std.testing.allocator);
    defer config.deinit();

    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "nope", "1", "42704" },
        .{ "port", "0", "22023" },
        .{ "port", "abc", "22023" },
        .{ "port", "10MB", "22023" },
        .{ "port", "", "22023" },
        .{ "shared_buffers", "9223372036854775807TB", "22023" },
        .{ "fsync", "maybe", "22023" },
        .{ "log_level", "loud", "22023" },
    };
    for (cases) |case| {
        try std.testing.expectError(error.SqlError, config.set(&diag, case[0], case[1], .file));
        try std.testing.expectEqualStrings(case[2], diag.report.?.state.code());
    }
    try std.testing.expectEqual(5432, config.getInteger("port"));

    for ([_][]const u8{ "\nport 1", "\nlisten_address = 'x", "\nlisten_address = 'x' y" }) |text| {
        try std.testing.expectError(error.SqlError, config.applyFile(&diag, text));
        try std.testing.expectEqualStrings("F0000", diag.report.?.state.code());
        try std.testing.expectEqualStrings("Line 2 of the configuration file.", diag.report.?.detail.?);
    }
}
