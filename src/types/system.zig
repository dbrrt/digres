//! Functions about the session, and `void`, the type of functions that return nothing.

const std = @import("std");
const Writer = std.Io.Writer;
const SqlError = @import("../diag.zig").Error;
const value = @import("../value.zig");
const implement = value.implement;
const Runtime = value.Runtime;
const Value = value.Value;
const version = @import("build_options").version;

pub const types = [_]value.Type{.{
    .oid = 2278,
    .storage = .bytes,
    .input = read,
    .output = write,
    .receive = read,
    .send = write,
}};

fn read(_: *Runtime, _: []const u8) SqlError!Value {
    return .{ .bytes = "" };
}

fn write(_: *Runtime, _: *Writer, _: Value) Writer.Error!void {}

const ops = struct {
    fn serverVersion(_: *Runtime) []const u8 {
        return "PostgreSQL 17.0 (Digres " ++ version ++ ")";
    }

    fn currentDatabase(rt: *Runtime) []const u8 {
        return rt.database;
    }

    fn currentUser(rt: *Runtime) []const u8 {
        return rt.user;
    }

    fn currentSchema(rt: *Runtime) ?[]const u8 {
        return rt.schema;
    }

    fn processId(rt: *Runtime) i32 {
        return @bitCast(rt.process_id);
    }

    fn sleep(rt: *Runtime, seconds: f64) SqlError!Value {
        // Also false for NaN.
        if (seconds > 0) try rt.interrupt.sleep(rt.diag, .fromMilliseconds(@intFromFloat(@min(seconds, 1e9) * 1000)));
        return .{ .bytes = "" };
    }
};

pub const functions = [_]value.Implementation{
    implement("pgsql_version", ops.serverVersion),
    implement("current_database", ops.currentDatabase),
    implement("current_user", ops.currentUser),
    implement("session_user", ops.currentUser),
    implement("current_schema", ops.currentSchema),
    implement("pg_backend_pid", ops.processId),
    implement("pg_sleep", ops.sleep),
};
