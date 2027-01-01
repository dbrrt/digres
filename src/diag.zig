//! Errors and notices as PostgreSQL clients see them.
//!
//! Zig errors carry no data, so a failing function records a `Report` in the session's
//! `Diagnostics` and returns `error.SqlError`. The top level turns the report into a reply.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{SqlError};

pub const Severity = enum {
    debug,
    log,
    info,
    notice,
    warning,
    err,
    fatal,
    panic,

    pub fn text(severity: Severity) []const u8 {
        return switch (severity) {
            .debug => "DEBUG",
            .log => "LOG",
            .info => "INFO",
            .notice => "NOTICE",
            .warning => "WARNING",
            .err => "ERROR",
            .fatal => "FATAL",
            .panic => "PANIC",
        };
    }
};

/// Condition names from the PostgreSQL error code table. Add codes when they are first used.
pub const SqlState = enum {
    successful_completion,
    connection_exception,
    protocol_violation,
    feature_not_supported,
    string_data_right_truncation,
    numeric_value_out_of_range,
    substring_error,
    division_by_zero,
    invalid_argument_for_logarithm,
    invalid_argument_for_power_function,
    invalid_row_count_in_limit_clause,
    invalid_row_count_in_result_offset_clause,
    character_not_in_repertoire,
    invalid_parameter_value,
    invalid_escape_sequence,
    invalid_text_representation,
    invalid_binary_representation,
    not_null_violation,
    active_sql_transaction,
    read_only_sql_transaction,
    no_active_sql_transaction,
    in_failed_sql_transaction,
    idle_in_transaction_session_timeout,
    invalid_authorization_specification,
    invalid_password,
    dependent_objects_still_exist,
    invalid_savepoint_specification,
    serialization_failure,
    deadlock_detected,
    invalid_catalog_name,
    invalid_schema_name,
    insufficient_privilege,
    syntax_error,
    duplicate_column,
    undefined_column,
    ambiguous_column,
    undefined_object,
    duplicate_object,
    duplicate_alias,
    ambiguous_function,
    grouping_error,
    datatype_mismatch,
    wrong_object_type,
    cannot_coerce,
    undefined_function,
    undefined_parameter,
    undefined_table,
    duplicate_table,
    invalid_column_reference,
    windowing_error,
    invalid_table_definition,
    out_of_memory,
    too_many_connections,
    configuration_limit_exceeded,
    program_limit_exceeded,
    statement_too_complex,
    too_many_columns,
    object_in_use,
    cant_change_runtime_param,
    lock_not_available,
    query_canceled,
    admin_shutdown,
    idle_session_timeout,
    io_error,
    config_file_error,
    internal_error,
    data_corrupted,

    pub fn code(state: SqlState) *const [5]u8 {
        return switch (state) {
            .successful_completion => "00000",
            .connection_exception => "08000",
            .protocol_violation => "08P01",
            .feature_not_supported => "0A000",
            .string_data_right_truncation => "22001",
            .numeric_value_out_of_range => "22003",
            .substring_error => "22011",
            .division_by_zero => "22012",
            .invalid_argument_for_logarithm => "2201E",
            .invalid_argument_for_power_function => "2201F",
            .invalid_row_count_in_limit_clause => "2201W",
            .invalid_row_count_in_result_offset_clause => "2201X",
            .character_not_in_repertoire => "22021",
            .invalid_parameter_value => "22023",
            .invalid_escape_sequence => "22025",
            .invalid_text_representation => "22P02",
            .invalid_binary_representation => "22P03",
            .not_null_violation => "23502",
            .active_sql_transaction => "25001",
            .read_only_sql_transaction => "25006",
            .no_active_sql_transaction => "25P01",
            .in_failed_sql_transaction => "25P02",
            .idle_in_transaction_session_timeout => "25P03",
            .invalid_authorization_specification => "28000",
            .invalid_password => "28P01",
            .dependent_objects_still_exist => "2BP01",
            .invalid_savepoint_specification => "3B001",
            .serialization_failure => "40001",
            .deadlock_detected => "40P01",
            .invalid_catalog_name => "3D000",
            .invalid_schema_name => "3F000",
            .insufficient_privilege => "42501",
            .syntax_error => "42601",
            .duplicate_column => "42701",
            .undefined_column => "42703",
            .ambiguous_column => "42702",
            .undefined_object => "42704",
            .duplicate_object => "42710",
            .duplicate_alias => "42712",
            .ambiguous_function => "42725",
            .grouping_error => "42803",
            .datatype_mismatch => "42804",
            .wrong_object_type => "42809",
            .cannot_coerce => "42846",
            .undefined_function => "42883",
            .undefined_parameter => "42P02",
            .undefined_table => "42P01",
            .duplicate_table => "42P07",
            .invalid_column_reference => "42P10",
            .windowing_error => "42P20",
            .invalid_table_definition => "42P16",
            .out_of_memory => "53200",
            .too_many_connections => "53300",
            .configuration_limit_exceeded => "53400",
            .program_limit_exceeded => "54000",
            .statement_too_complex => "54001",
            .too_many_columns => "54011",
            .object_in_use => "55006",
            .cant_change_runtime_param => "55P02",
            .lock_not_available => "55P03",
            .query_canceled => "57014",
            .admin_shutdown => "57P01",
            .idle_session_timeout => "57P05",
            .io_error => "58030",
            .config_file_error => "F0000",
            .internal_error => "XX000",
            .data_corrupted => "XX001",
        };
    }
};

pub const Report = struct {
    severity: Severity,
    state: SqlState,
    message: []const u8,
    detail: ?[]const u8 = null,
    hint: ?[]const u8 = null,
    /// Position in the query text in characters, starting at 1.
    position: ?u32 = null,
};

pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,
    report: ?Report = null,

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(d: *Diagnostics) void {
        d.arena.deinit();
        d.* = undefined;
    }

    pub fn clear(d: *Diagnostics) void {
        d.report = null;
        _ = d.arena.reset(.retain_capacity);
    }

    /// Records an error, replacing any earlier one, and returns the error to propagate.
    pub fn fail(d: *Diagnostics, state: SqlState, comptime fmt: []const u8, args: anytype) Error {
        d.clear();
        d.report = if (d.print(fmt, args)) |message|
            .{ .severity = .err, .state = state, .message = message }
        else
            .{ .severity = .err, .state = .out_of_memory, .message = "out of memory" };
        return error.SqlError;
    }

    pub fn failAt(
        d: *Diagnostics,
        state: SqlState,
        position: u32,
        comptime fmt: []const u8,
        args: anytype,
    ) Error {
        const err = d.fail(state, fmt, args);
        d.report.?.position = position;
        return err;
    }

    /// Adds detail to the recorded error. Dropped if memory is exhausted.
    pub fn setDetail(d: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        d.report.?.detail = d.print(fmt, args);
    }

    /// Adds a hint to the recorded error. Dropped if memory is exhausted.
    pub fn setHint(d: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        d.report.?.hint = d.print(fmt, args);
    }

    pub fn outOfMemory(d: *Diagnostics) Error {
        d.clear();
        d.report = .{ .severity = .err, .state = .out_of_memory, .message = "out of memory" };
        return error.SqlError;
    }

    fn print(d: *Diagnostics, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        return std.fmt.allocPrint(d.arena.allocator(), fmt, args) catch null;
    }
};

fn failDeep(d: *Diagnostics, depth: usize) Error!void {
    if (depth > 0) return failDeep(d, depth - 1);
    const err = d.failAt(.undefined_object, 8, "type \"{s}\" does not exist", .{"foo"});
    d.setDetail("detail {d}", .{1});
    d.setHint("hint {d}", .{2});
    return err;
}

test "every field survives propagation" {
    var d: Diagnostics = .init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expectError(error.SqlError, failDeep(&d, 5));

    const report = d.report.?;
    try std.testing.expectEqual(Severity.err, report.severity);
    try std.testing.expectEqualStrings("42704", report.state.code());
    try std.testing.expectEqualStrings("type \"foo\" does not exist", report.message);
    try std.testing.expectEqualStrings("detail 1", report.detail.?);
    try std.testing.expectEqualStrings("hint 2", report.hint.?);
    try std.testing.expectEqual(8, report.position.?);

    d.clear();
    try std.testing.expectEqual(null, d.report);
}

test "a new error drops the fields of the old one" {
    var d: Diagnostics = .init(std.testing.allocator);
    defer d.deinit();
    failDeep(&d, 0) catch {};
    d.fail(.syntax_error, "syntax error", .{}) catch {};
    try std.testing.expectEqual(null, d.report.?.detail);
    try std.testing.expectEqual(null, d.report.?.position);
}

test "running out of memory while reporting still gives a report" {
    var d: Diagnostics = .init(std.testing.failing_allocator);
    defer d.deinit();
    d.fail(.syntax_error, "syntax error at {s}", .{"x"}) catch {};
    try std.testing.expectEqual(SqlState.out_of_memory, d.report.?.state);
}

test "codes are well formed and unique" {
    const states = std.enums.values(SqlState);
    for (states, 0..) |a, i| {
        for (a.code()) |c| try std.testing.expect(std.ascii.isDigit(c) or std.ascii.isUpper(c));
        // Every class but the internal ones starts with a digit.
        try std.testing.expect(std.ascii.isDigit(a.code()[0]) or std.mem.indexOfScalar(u8, "FHPX", a.code()[0]) != null);
        try std.testing.expect(std.ascii.isDigit(a.code()[4]) or a.code()[0] != 'F');
        for (states[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.code(), b.code()));
    }
}
