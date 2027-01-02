//! Server settings. A value comes from the highest source that sets it: flag, file, or default.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;
const checks = @import("setting_checks.zig");

pub const Source = enum { default, file, flag };

const Unit = enum { none, bytes, milliseconds };

const Kind = union(enum) {
    boolean: bool,
    integer: struct { default: i64, min: i64, max: i64, unit: Unit = .none },
    string: []const u8,
    choice: struct { default: []const u8, values: []const []const u8, aliases: []const Alias = &.{} },
};

const Alias = struct { []const u8, []const u8 };

pub const Definition = struct {
    name: []const u8,
    kind: Kind,
    description: []const u8,
    /// Who may change it: nobody, whoever starts the server, or also a session.
    context: enum { internal, server, session } = .session,
    /// Clients are told its value at login and after each change.
    is_reported: bool = false,
    /// How SET joins several values. With `quoted`, each one is an identifier.
    list: enum { none, plain, quoted } = .none,
    check: ?*const checks.Check = null,
};

const kib = 1024;
const mib = 1024 * kib;
const max_timeout = std.math.maxInt(i32);

fn boolean(name: []const u8, default: bool, description: []const u8) Definition {
    return .{ .name = name, .kind = .{ .boolean = default }, .description = description };
}

fn string(name: []const u8, default: []const u8, description: []const u8) Definition {
    return .{ .name = name, .kind = .{ .string = default }, .description = description };
}

fn choice(name: []const u8, default: []const u8, values: []const []const u8, description: []const u8) Definition {
    return .{ .name = name, .kind = .{ .choice = .{ .default = default, .values = values } }, .description = description };
}

fn timeout(name: []const u8, default: i64, max: i64, description: []const u8) Definition {
    return .{
        .name = name,
        .kind = .{ .integer = .{ .default = default, .min = 0, .max = max, .unit = .milliseconds } },
        .description = description,
    };
}

fn onServer(definition: Definition) Definition {
    var d = definition;
    d.context = .server;
    return d;
}

fn fixed(name: []const u8, value: []const u8, description: []const u8) Definition {
    var d = string(name, value, description);
    d.context = .internal;
    return d;
}

fn reported(definition: Definition) Definition {
    var d = definition;
    d.is_reported = true;
    return d;
}

fn checked(definition: Definition, check: *const checks.Check) Definition {
    var d = definition;
    d.check = check;
    return d;
}

const isolation_levels: []const []const u8 = &.{ "serializable", "repeatable read", "read committed", "read uncommitted" };

/// The version of PostgreSQL whose behavior is followed. Clients adapt to it.
const postgres_version = "17.0";

pub const definitions = [_]Definition{
    onServer(string("listen_address", "127.0.0.1", "Address the server listens on, * for all, or empty for no TCP")),
    .{
        .name = "port",
        .kind = .{ .integer = .{ .default = 5432, .min = 1, .max = 65535 } },
        .description = "TCP port the server listens on, also part of the name of the Unix socket",
        .context = .server,
    },
    onServer(string("unix_socket_directory", "/tmp", "Directory of the Unix socket, or empty for none")),
    .{
        .name = "max_connections",
        .kind = .{ .integer = .{ .default = 100, .min = 1, .max = 10_000 } },
        .description = "Maximum number of concurrent connections",
        .context = .server,
    },
    onServer(timeout("authentication_timeout", 60_000, max_timeout, "Time a client may take to log in, 0 for no limit")),
    onServer(timeout("shutdown_timeout", 10_000, max_timeout, "Time running statements get to finish when the server stops")),
    .{
        .name = "shared_buffers",
        .kind = .{ .integer = .{ .default = 128 * mib, .min = 128 * kib, .max = 1 << 44, .unit = .bytes } },
        .description = "Memory for the shared page cache",
        .context = .server,
    },
    .{
        .name = "query_memory_limit",
        .kind = .{ .integer = .{ .default = 256 * mib, .min = 64 * kib, .max = 1 << 44, .unit = .bytes } },
        .description = "Memory one query may use",
        .context = .server,
    },
    onServer(timeout("checkpoint_timeout", 5 * 60_000, max_timeout, "Longest time between checkpoints")),
    .{
        .name = "max_wal_size",
        .kind = .{ .integer = .{ .default = 1024 * mib, .min = 32 * mib, .max = 1 << 44, .unit = .bytes } },
        .description = "Size of the write-ahead log that checkpoints aim for",
        .context = .server,
    },
    onServer(choice("log_level", "info", &.{ "debug", "info", "warning", "error" }, "Lowest level that is logged")),
    onServer(boolean("fsync", true, "Wait for data to reach stable storage")),

    onServer(string("s3_bucket", "", "S3 bucket for layered page storage, or empty for local storage")),
    onServer(string("s3_prefix", "", "Prefix added to S3 keys")),
    onServer(string("s3_region", "us-east-1", "AWS region for S3 requests")),
    onServer(string("s3_endpoint", "", "Custom S3 endpoint URL, or empty for AWS S3")),
    onServer(choice("s3_path_style", "auto", &.{ "auto", "true", "false" }, "Use path-style S3 URLs (auto, true, false)")),
    onServer(choice("commit_durability", "remote", &.{ "remote", "local" }, "Where committed transactions must be durable: remote or local")),
    .{
        .name = "disk_cache_size",
        .kind = .{ .integer = .{ .default = 64 * mib, .min = 0, .max = 1 << 44, .unit = .bytes } },
        .description = "Size of the local disk cache for S3 layer indexes and pages",
        .context = .server,
    },
    .{
        .name = "wal_upload_batch_size",
        .kind = .{ .integer = .{ .default = 1 * mib, .min = 1 * kib, .max = 1 << 30, .unit = .bytes } },
        .description = "WAL batch size before uploading to S3 in local commit durability mode",
        .context = .server,
    },
    onServer(timeout("wal_upload_interval", 200, max_timeout, "Maximum time between WAL uploads to S3 in local commit durability mode")),
    .{
        .name = "compaction_threshold",
        .kind = .{ .integer = .{ .default = 8, .min = 2, .max = 10_000 } },
        .description = "Minimum number of S3 layers before compaction runs",
        .context = .server,
    },

    timeout("statement_timeout", 0, max_timeout, "Time a statement may run, 0 for no limit"),
    timeout("lock_timeout", 0, max_timeout, "Time a statement may wait for a lock, 0 for no limit"),
    .{
        .name = "deadlock_timeout",
        .kind = .{ .integer = .{ .default = 1000, .min = 1, .max = max_timeout, .unit = .milliseconds } },
        .description = "Time to wait for a lock before looking for a deadlock",
    },
    timeout("idle_session_timeout", 0, max_timeout, "Time a session may be idle, 0 for no limit"),
    timeout("idle_in_transaction_session_timeout", 0, max_timeout, "Time a session may be idle in a transaction, 0 for no limit"),
    timeout("transaction_timeout", 0, 0, "Time a transaction may take; only 0, no limit, is supported"),

    reported(string("application_name", "", "Name the client gives itself")),
    reported(checked(string("client_encoding", "UTF8", "Encoding of text to and from the client"), checks.clientEncoding)),
    .{
        .name = "DateStyle",
        .kind = .{ .string = "ISO, MDY" },
        .description = "Format of dates and times, and the order of day, month and year in input",
        .is_reported = true,
        .list = .plain,
        .check = checks.dateStyle,
    },
    reported(choice("IntervalStyle", "postgres", &.{ "postgres", "postgres_verbose", "sql_standard", "iso_8601" }, "Format of intervals")),
    reported(checked(string("TimeZone", "UTC", "Time zone for display and for input without a zone"), checks.timeZone)),
    .{
        .name = "search_path",
        .kind = .{ .string = "\"$user\", public" },
        .description = "Schemas where names without a schema are looked up",
        .list = .quoted,
    },
    .{
        .name = "extra_float_digits",
        .kind = .{ .integer = .{ .default = 1, .min = -15, .max = 3 } },
        .description = "Digits shown for floating-point numbers; above 0, the shortest exact form",
    },
    choice("bytea_output", "hex", &.{ "escape", "hex" }, "Format of binary strings"),
    .{
        .name = "client_min_messages",
        .kind = .{ .choice = .{
            .default = "notice",
            .values = &.{ "debug5", "debug4", "debug3", "debug2", "debug1", "log", "notice", "warning", "error" },
            .aliases = &.{ .{ "debug", "debug2" }, .{ "info", "info" } },
        } },
        .description = "Lowest level of messages sent to the client",
    },
    reported(checked(boolean("standard_conforming_strings", true, "Backslashes in plain strings are ordinary; cannot be turned off"), checks.onlyOn)),

    choice("default_transaction_isolation", "read committed", isolation_levels, "Isolation level of new transactions"),
    reported(boolean("default_transaction_read_only", false, "New transactions are read-only")),
    boolean("default_transaction_deferrable", false, "New transactions are deferrable"),
    choice("transaction_isolation", "read committed", isolation_levels, "Isolation level of the current transaction"),
    boolean("transaction_read_only", false, "The current transaction is read-only"),
    boolean("transaction_deferrable", false, "The current transaction is deferrable"),

    // Dump files set these. They select the only behavior there is.
    boolean("row_security", true, "Apply row security policies"),
    boolean("check_function_bodies", true, "Check function bodies when functions are created"),
    boolean("synchronize_seqscans", true, "Let concurrent table scans share their position"),
    choice("xmloption", "content", &.{ "content", "document" }, "Kind of XML data"),
    checked(string("default_tablespace", "", "Tablespace of new tables"), checks.onlyEmpty),
    choice("default_table_access_method", "heap", &.{"heap"}, "Storage of new tables"),

    reported(fixed("server_version", postgres_version ++ " (Digres " ++ @import("build_options").version ++ ")", "Version of the server")),
    fixed("server_version_num", "170000", "Version of the server as a number"),
    reported(fixed("server_encoding", "UTF8", "Encoding of stored text")),
    reported(fixed("integer_datetimes", "on", "Times are stored as integers")),
    reported(fixed("in_hot_standby", "off", "The server is a standby")),
    reported(fixed("is_superuser", "on", "The user has all rights")),
    reported(fixed("session_authorization", "", "User that logged in")),
    fixed("role", "none", "Role in use"),
    fixed("max_identifier_length", "63", "Longest name in bytes"),
    fixed("block_size", "8192", "Size of a page in bytes"),
};

pub const Value = union(enum) {
    boolean: bool,
    integer: i64,
    string: []const u8,
};

const Setting = struct { value: Value, source: Source };

/// The settings the server runs with. They are also the defaults of its sessions.
pub const Config = struct {
    io: Io,
    arena: std.heap.ArenaAllocator,
    settings: [definitions.len]Setting,

    pub fn init(io: Io, gpa: Allocator) Config {
        var settings: [definitions.len]Setting = undefined;
        for (definitions, &settings) |definition, *setting| {
            setting.* = .{ .source = .default, .value = switch (definition.kind) {
                .boolean => |default| .{ .boolean = default },
                .integer => |kind| .{ .integer = kind.default },
                .string => |default| .{ .string = default },
                .choice => |kind| .{ .string = kind.default },
            } };
        }
        return .{ .io = io, .arena = .init(gpa), .settings = settings };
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
        const index = try find(diag, name);
        if (definitions[index].context == .internal) return cannotChange(diag, index);
        const setting = &config.settings[index];
        const value = try parseValue(diag, config.io, config.arena.allocator(), index, text, setting.value);
        if (@intFromEnum(source) >= @intFromEnum(setting.source)) setting.* = .{ .value = value, .source = source };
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

    pub fn formatFlagSettings(config: *const Config, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (definitions, config.settings, 0..) |definition, setting, i| {
            if (setting.source != .flag) continue;
            const formatted = try formatValue(a, i, setting.value);
            try out.appendSlice(gpa, definition.name);
            try out.appendSlice(gpa, " = '");
            for (formatted) |c| {
                if (c == '\'') try out.append(gpa, '\'');
                try out.append(gpa, c);
            }
            try out.appendSlice(gpa, "'\n");
        }
        return out.toOwnedSlice(gpa);
    }
};

pub fn indexOf(name: []const u8) ?usize {
    @setEvalBranchQuota(100_000);
    for (definitions, 0..) |definition, i| {
        if (std.ascii.eqlIgnoreCase(definition.name, name)) return i;
    }
    return null;
}

pub fn find(diag: *Diagnostics, name: []const u8) Error!usize {
    return indexOf(name) orelse
        diag.fail(.undefined_object, "unrecognized configuration parameter \"{s}\"", .{name});
}

pub fn cannotChange(diag: *Diagnostics, index: usize) Error {
    const definition = definitions[index];
    return diag.fail(.cant_change_runtime_param, "parameter \"{s}\" cannot be changed{s}", .{
        definition.name,
        if (definition.context == .server) " without restarting the server" else "",
    });
}

/// Reads and checks a value. Its text, if any, is allocated in `arena`.
pub fn parseValue(diag: *Diagnostics, io: Io, arena: Allocator, index: usize, text: []const u8, current: Value) Error!Value {
    const definition = definitions[index];
    const value: Value = switch (definition.kind) {
        .boolean => .{ .boolean = parseBoolean(text) orelse
            return diag.fail(.invalid_parameter_value, "parameter \"{s}\" requires a Boolean value", .{definition.name}) },
        .integer => |kind| .{ .integer = try parseInteger(diag, definition, kind, text) },
        .string => .{ .string = text },
        .choice => |kind| choice: {
            for (kind.values) |v| if (std.ascii.eqlIgnoreCase(text, v)) return .{ .string = v };
            for (kind.aliases) |alias| if (std.ascii.eqlIgnoreCase(text, alias[0])) break :choice .{ .string = alias[1] };
            const err = invalidValue(diag, definition.name, text);
            var buffer: [256]u8 = undefined;
            var list: Io.Writer = .fixed(&buffer);
            for (kind.values, 0..) |v, i| list.print("{s}{s}", .{ if (i == 0) "" else ", ", v }) catch break;
            diag.setHint("Available values: {s}.", .{list.buffered()});
            return err;
        },
    };
    if (definition.check) |check| return check(diag, io, arena, definition.name, value, current);
    if (value != .string or definition.kind == .choice) return value;
    return .{ .string = arena.dupe(u8, text) catch return diag.outOfMemory() };
}

pub fn invalidValue(diag: *Diagnostics, name: []const u8, text: []const u8) Error {
    return diag.fail(.invalid_parameter_value, "invalid value for parameter \"{s}\": \"{s}\"", .{ name, text });
}

/// Accepts what PostgreSQL does: any start of a word that is not ambiguous.
pub fn parseBoolean(text: []const u8) ?bool {
    if (text.len == 0) return null;
    const words = [_]struct { []const u8, usize, bool }{
        .{ "true", 1, true }, .{ "false", 1, false }, .{ "yes", 1, true }, .{ "no", 1, false },
        .{ "on", 2, true },   .{ "off", 2, false },   .{ "1", 1, true },   .{ "0", 1, false },
    };
    for (words) |word| {
        if (text.len >= word[1] and std.ascii.startsWithIgnoreCase(word[0], text)) return word[2];
    }
    return null;
}

const UnitName = struct { []const u8, f64 };

/// From small to large.
fn unitNames(unit: Unit) []const UnitName {
    return switch (unit) {
        .none => &.{},
        .bytes => &.{ .{ "B", 1 }, .{ "kB", kib }, .{ "MB", mib }, .{ "GB", 1024 * mib }, .{ "TB", 1024 * 1024 * mib } },
        .milliseconds => &.{ .{ "us", 0.001 }, .{ "ms", 1 }, .{ "s", 1000 }, .{ "min", 60_000 }, .{ "h", 3_600_000 }, .{ "d", 86_400_000 } },
    };
}

/// Without a suffix, the number is in the base unit: bytes or milliseconds. Fractions are rounded.
fn parseInteger(diag: *Diagnostics, definition: Definition, kind: @FieldType(Kind, "integer"), text: []const u8) Error!i64 {
    const trimmed = std.mem.trim(u8, text, " \t");
    const number_end = std.mem.indexOfNone(u8, trimmed, "+-.0123456789") orelse trimmed.len;
    const number = std.fmt.parseFloat(f64, trimmed[0..number_end]) catch return invalidValue(diag, definition.name, text);
    const suffix = std.mem.trim(u8, trimmed[number_end..], " ");
    const names = unitNames(kind.unit);
    const factor = if (suffix.len == 0) 1 else for (names) |name| {
        if (std.mem.eql(u8, suffix, name[0])) break name[1];
    } else {
        const err = invalidValue(diag, definition.name, text);
        switch (kind.unit) {
            .none => {},
            .bytes => diag.setHint("Valid units for this parameter are \"B\", \"kB\", \"MB\", \"GB\", and \"TB\".", .{}),
            .milliseconds => diag.setHint("Valid units for this parameter are \"us\", \"ms\", \"s\", \"min\", \"h\", and \"d\".", .{}),
        }
        return err;
    };
    const value = @round(number * factor);
    if (value < @as(f64, @floatFromInt(kind.min)) or value > @as(f64, @floatFromInt(kind.max))) {
        const base = switch (kind.unit) {
            .none => "",
            .bytes => " B",
            .milliseconds => " ms",
        };
        return diag.fail(
            .invalid_parameter_value,
            "{d}{s} is outside the valid range for parameter \"{s}\" ({d}{s} .. {d}{s})",
            .{ value, base, definition.name, kind.min, base, kind.max, base },
        );
    }
    return @intFromFloat(value);
}

/// The value as SHOW gives it. A number with a unit gets the largest one that divides it.
pub fn formatValue(arena: Allocator, index: usize, value: Value) Allocator.Error![]const u8 {
    const number = switch (value) {
        .boolean => |b| return if (b) "on" else "off",
        .string => |text| return text,
        .integer => |number| number,
    };
    var unit: []const u8 = "";
    var shown = number;
    if (number != 0) for (unitNames(definitions[index].kind.integer.unit)) |name| {
        if (name[1] < 1) continue;
        const factor: i64 = @intFromFloat(name[1]);
        if (@rem(number, factor) != 0) break;
        unit = name[0];
        shown = @divExact(number, factor);
    };
    return std.fmt.allocPrint(arena, "{d}{s}", .{ shown, unit });
}

test "flags win over the file, which wins over defaults" {
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    var config: Config = .init(std.testing.io, std.testing.allocator);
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
    var config: Config = .init(std.testing.io, std.testing.allocator);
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
        .{ "statement_timeout", "5 parsecs", "22023" },
        .{ "standard_conforming_strings", "off", "0A000" },
        .{ "server_version", "1", "55P02" },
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

test "values are shown as PostgreSQL shows them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(std.testing.allocator);
    defer diag.deinit();
    for ([_][3][]const u8{
        .{ "statement_timeout", "90000", "90s" },
        .{ "statement_timeout", "1500ms", "1500ms" },
        .{ "statement_timeout", "1.6", "2ms" },
        .{ "statement_timeout", "24 h", "1d" },
        .{ "statement_timeout", "0", "0" },
        .{ "shared_buffers", "1.5MB", "1536kB" },
        .{ "extra_float_digits", "-3", "-3" },
        .{ "fsync", "of", "off" },
        .{ "fsync", "T", "on" },
        .{ "client_min_messages", "Debug", "debug2" },
        .{ "client_encoding", "utf-8", "UTF8" },
        .{ "client_encoding", "sql_ascii", "SQL_ASCII" },
        .{ "datestyle", "german", "German, DMY" },
        .{ "datestyle", "iso, us", "ISO, MDY" },
        .{ "datestyle", "ymd", "ISO, YMD" },
        .{ "timezone", "utc", "UTC" },
        .{ "timezone", "2", "<+02>-02" },
        .{ "timezone", "-3.5", "<-03:30>+03:30" },
    }) |case| {
        const index = indexOf(case[0]).?;
        const default: Value = switch (definitions[index].kind) {
            .string => |text| .{ .string = text },
            else => .{ .boolean = false },
        };
        const value = try parseValue(&diag, std.testing.io, arena.allocator(), index, case[1], default);
        try std.testing.expectEqualStrings(case[2], try formatValue(arena.allocator(), index, value));
    }
}
