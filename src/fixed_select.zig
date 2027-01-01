//! Answers SELECT without tables for constants and a few functions, until there is an executor.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Column = @import("protocol.zig").Column;
const Diagnostics = @import("diag.zig").Diagnostics;
const Error = @import("diag.zig").Error;
const Interrupt = @import("interrupt.zig").Interrupt;
const characterPosition = @import("lexer.zig").characterPosition;
const version = @import("build_options").version;

pub const Context = struct {
    diag: *Diagnostics,
    arena: Allocator,
    source: []const u8,
    interrupt: *Interrupt,
    user: []const u8,
    database: []const u8,
    process_id: u32,
};

pub const Row = struct { columns: []const Column, values: []const ?[]const u8 };

const Type = struct {
    id: u32,
    len: i16,

    const boolean: Type = .{ .id = 16, .len = 1 };
    const int8: Type = .{ .id = 20, .len = 8 };
    const int4: Type = .{ .id = 23, .len = 4 };
    const text: Type = .{ .id = 25, .len = -1 };
    const name: Type = .{ .id = 19, .len = 64 };
    const numeric: Type = .{ .id = 1700, .len = -1 };
    const void_type: Type = .{ .id = 2278, .len = 4 };
};

const Value = struct { type: Type, text: ?[]const u8, name: []const u8 = "?column?" };

pub fn run(c: *const Context, select: *const ast.Select) Error!Row {
    const is_simple = select.with == null and select.body == .select and select.order_by.len == 0 and
        select.limit == null and select.offset == null and select.locking.len == 0;
    if (!is_simple) return unsupported(c, select.pos);
    const core = select.body.select;
    if (core.into != null or core.from.len > 0 or core.where != null or core.group_by.len > 0 or core.having != null or
        core.distinct != .none or core.windows.len > 0) return unsupported(c, select.pos);

    const columns = c.arena.alloc(Column, core.targets.len) catch return c.diag.outOfMemory();
    const values = c.arena.alloc(?[]const u8, core.targets.len) catch return c.diag.outOfMemory();
    for (core.targets, columns, values) |target, *column, *text| {
        const value = try evaluate(c, &target.expr);
        column.* = .{ .name = target.alias orelse value.name, .type_id = value.type.id, .type_len = value.type.len };
        text.* = value.text;
    }
    return .{ .columns = columns, .values = values };
}

fn unsupported(c: *const Context, pos: u32) Error {
    return c.diag.failAt(.feature_not_supported, characterPosition(c.source, pos), "this query is not supported yet", .{});
}

fn evaluate(c: *const Context, expr: *const ast.Expr) Error!Value {
    switch (expr.node) {
        .null => return .{ .type = .text, .text = null },
        .boolean => |b| return .{ .type = .boolean, .text = if (b) "t" else "f" },
        .string => |text| return .{ .type = .text, .text = text },
        .integer => |digits| {
            const number = std.fmt.parseInt(i64, digits, 10) catch return .{ .type = .numeric, .text = digits };
            const is_small = std.math.cast(i32, number) != null;
            const text = std.fmt.allocPrint(c.arena, "{d}", .{number}) catch return c.diag.outOfMemory();
            return .{ .type = if (is_small) .int4 else .int8, .text = text };
        },
        .decimal => |digits| return .{ .type = .numeric, .text = digits },
        .special => |special| if (special.arguments.len == 0) switch (special.function) {
            .current_user, .session_user => return .{ .type = .name, .text = c.user, .name = @tagName(special.function) },
            .current_catalog => return .{ .type = .name, .text = c.database, .name = "current_catalog" },
            else => {},
        },
        .call => |call| if (call.name.parts.len == 1) return callFunction(c, expr.pos, call),
        .column => |name| if (name.parts.len == 1) return c.diag.failAt(
            .undefined_column,
            characterPosition(c.source, expr.pos),
            "column \"{s}\" does not exist",
            .{name.parts[0]},
        ),
        else => {},
    }
    return unsupported(c, expr.pos);
}

fn callFunction(c: *const Context, pos: u32, call: ast.Call) Error!Value {
    const Function = enum { version, current_database, pg_backend_pid, pg_sleep };
    const function = std.meta.stringToEnum(Function, call.name.parts[0]) orelse return unsupported(c, pos);
    const is_plain = !call.star and !call.distinct and !call.variadic and call.order_by.len == 0 and
        !call.within_group and call.filter == null and call.over == null;
    if (!is_plain) return unsupported(c, pos);
    const argument_count: usize = if (function == .pg_sleep) 1 else 0;
    if (call.arguments.len != argument_count) return unsupported(c, pos);
    const name = @tagName(function);
    switch (function) {
        .version => return .{ .type = .text, .name = name, .text = "PostgreSQL 17.0 (Digres " ++ version ++ ")" },
        .current_database => return .{ .type = .name, .name = name, .text = c.database },
        .pg_backend_pid => return .{
            .type = .int4,
            .name = name,
            .text = std.fmt.allocPrint(c.arena, "{d}", .{c.process_id}) catch return c.diag.outOfMemory(),
        },
        .pg_sleep => {
            const text = switch (call.arguments[0].value.node) {
                .integer, .decimal, .string => |text| text,
                else => return unsupported(c, pos),
            };
            const seconds = std.fmt.parseFloat(f64, text) catch return unsupported(c, pos);
            // Also false for NaN.
            if (seconds > 0) {
                try c.interrupt.sleep(c.diag, .fromMilliseconds(@intFromFloat(@min(seconds, 1e9) * 1000)));
            }
            return .{ .type = .void_type, .name = name, .text = "" };
        },
    }
}
