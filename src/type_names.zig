//! Names of types in statements and messages, with their modifiers, and the schema search path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Binder = @import("binder.zig").Binder;
const Catalog = @import("catalog.zig").Catalog;
const Oid = @import("catalog.zig").Oid;
const rows = @import("catalog_rows.zig");
const SqlError = @import("diag.zig").Error;
const types = @import("resolve.zig").types;

/// The name that SQL uses for a type, such as `integer` for `int4`.
pub fn format(arena: Allocator, catalog: *const Catalog, oid: Oid) Allocator.Error![]const u8 {
    const standard: ?[]const u8 = switch (oid) {
        types.boolean => "boolean",
        types.char => "\"char\"",
        types.int2 => "smallint",
        types.int4 => "integer",
        types.int8 => "bigint",
        types.float4 => "real",
        types.float8 => "double precision",
        types.bpchar => "character",
        types.varchar => "character varying",
        types.time => "time without time zone",
        types.timetz => "time with time zone",
        types.timestamp => "timestamp without time zone",
        types.timestamptz => "timestamp with time zone",
        1562 => "bit varying",
        else => null,
    };
    if (standard) |name| return name;
    const t = catalog.typeOf(oid) orelse return std.fmt.allocPrint(arena, "{d}", .{oid});
    if (t.typcategory == 'A' and t.typlen == -1) {
        return std.fmt.allocPrint(arena, "{s}[]", .{try format(arena, catalog, t.typelem)});
    }
    return t.typname;
}

pub const Resolved = struct { oid: Oid, modifier: i32 = -1 };

pub fn resolve(b: *Binder, name: *const ast.TypeName) SqlError!Resolved {
    if (name.is_set or name.of_column) return b.unsupported(name.name.pos, "this kind of type");
    const parts = name.name.parts;
    const last = name.name.last();
    const catalog = b.rt.catalog;
    const found = switch (parts.len) {
        1 => catalog.findType(rows.catalog_namespace, last) orelse for (b.search_path) |namespace| {
            if (catalog.findType(namespace, last)) |t| break t;
        } else null,
        2 => if (catalog.findNamespace(parts[0])) |namespace| catalog.findType(namespace, last) else return b.failAt(.invalid_schema_name, name.name.pos, "schema \"{s}\" does not exist", .{parts[0]}),
        else => null,
    } orelse {
        for ([_][]const u8{ "serial", "bigserial", "smallserial", "serial2", "serial4", "serial8" }) |serial| {
            if (std.mem.eql(u8, last, serial)) return b.unsupported(name.name.pos, "a serial column");
        }
        return b.failAt(.undefined_object, name.name.pos, "type \"{s}\" does not exist", .{try b.joined(parts)});
    };
    const oid = if (name.dimensions == 0) found.oid else found.typarray;
    if (oid == 0) return b.unsupported(name.name.pos, "an array of this type");
    return .{ .oid = oid, .modifier = try modifier(b, name, found.oid) };
}

fn modifier(b: *Binder, name: *const ast.TypeName, oid: Oid) SqlError!i32 {
    const list = name.modifiers;
    if (list.len == 0) return -1;
    const pos = name.name.pos;
    var numbers: [2]i32 = .{ 0, 0 };
    for (list, 0..) |*item, i| {
        if (item.node != .integer) return b.failAt(.syntax_error, item.pos, "type modifiers must be simple constants or identifiers", .{});
        const number = std.fmt.parseInt(i32, item.node.integer, 10) catch
            return b.failAt(.numeric_value_out_of_range, item.pos, "value \"{s}\" is out of range for type integer", .{item.node.integer});
        if (i < 2) numbers[i] = number;
    }
    switch (oid) {
        types.varchar, types.bpchar => {
            const shown = if (oid == types.varchar) "varchar" else "char";
            if (list.len != 1) return b.failAt(.invalid_parameter_value, pos, "invalid type modifier", .{});
            if (numbers[0] < 1) return b.failAt(.invalid_parameter_value, pos, "length for type {s} must be at least 1", .{shown});
            if (numbers[0] > 10_485_760) {
                return b.failAt(.invalid_parameter_value, pos, "length for type {s} cannot exceed 10485760", .{shown});
            }
            return numbers[0] + 4;
        },
        types.numeric => {
            if (list.len > 2) return b.failAt(.invalid_parameter_value, pos, "invalid NUMERIC type modifier", .{});
            if (numbers[0] < 1 or numbers[0] > 1000) {
                return b.failAt(.invalid_parameter_value, pos, "NUMERIC precision {d} must be between 1 and 1000", .{numbers[0]});
            }
            if (numbers[1] < -1000 or numbers[1] > 1000) {
                return b.failAt(.invalid_parameter_value, pos, "NUMERIC scale {d} must be between -1000 and 1000", .{numbers[1]});
            }
            return (numbers[0] << 16 | (numbers[1] & 0x7ff)) + 4;
        },
        else => {
            if (@import("type_registry.zig").typeByOid(oid) == null) return b.unsupported(pos, "this type");
            return b.failAt(.syntax_error, pos, "type modifier is not allowed for type \"{s}\"", .{name.name.last()});
        },
    }
}

/// The schemas in a `search_path` setting that exist. `pg_catalog` is left out, since it comes
/// first anyway.
pub fn searchPath(arena: Allocator, catalog: *const Catalog, text: []const u8, user: []const u8) Allocator.Error![]const Oid {
    var path: std.ArrayList(Oid) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == ',' or std.ascii.isWhitespace(text[i])) {
            i += 1;
            continue;
        }
        var name: std.ArrayList(u8) = .empty;
        if (text[i] == '"') {
            i += 1;
            while (i < text.len) : (i += 1) {
                if (text[i] == '"') {
                    if (i + 1 == text.len or text[i + 1] != '"') break;
                    i += 1;
                }
                try name.append(arena, text[i]);
            }
            i += 1;
        } else while (i < text.len and text[i] != ',' and !std.ascii.isWhitespace(text[i])) : (i += 1) {
            try name.append(arena, std.ascii.toLower(text[i]));
        }
        const wanted = if (std.mem.eql(u8, name.items, "$user")) user else name.items;
        const oid = catalog.findNamespace(wanted) orelse continue;
        if (oid != rows.catalog_namespace and std.mem.indexOfScalar(Oid, path.items, oid) == null) try path.append(arena, oid);
    }
    return path.items;
}

test "a search path skips what does not exist" {
    var f: @import("catalog.zig").Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const Oid }{
        .{ "\"$user\", public", &.{2200} },
        .{ "pg_catalog, PUBLIC ,public", &.{2200} },
        .{ "\"Public\", \"a\"\"b\"", &.{} },
        .{ "pg_toast,public", &.{ 99, 2200 } },
        .{ "", &.{} },
    }) |case| try std.testing.expectEqualSlices(Oid, case[1], try searchPath(arena.allocator(), &f.tx.catalog, case[0], "ann"));
}
