//! Gives names and types in expressions their meaning, by the rules of PostgreSQL. Queries are in
//! `bind_query.zig`, other statements in `bind_statement.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const bound = @import("bound.zig");
const Expr = bound.Expr;
const builtins = @import("builtins.zig");
const Catalog = @import("catalog.zig").Catalog;
const Oid = @import("catalog.zig").Oid;
const Relation = @import("catalog.zig").Relation;
const rows = @import("catalog_rows.zig");
const SqlError = @import("diag.zig").Error;
const SqlState = @import("diag.zig").SqlState;
const characterPosition = @import("lexer.zig").characterPosition;
const resolve = @import("resolve.zig");
const types = resolve.types;
const type_names = @import("type_names.zig");
const registry = @import("type_registry.zig");
const value = @import("value.zig");
const Runtime = value.Runtime;

/// A table that names can refer to.
pub const Table = struct {
    name: []const u8,
    is_aliased: bool,
    /// Null for VALUES.
    relation: ?*const Relation,
    columns: []const Column,

    pub const Column = struct {
        name: []const u8,
        type_id: Oid,
        modifier: i32,
        /// Place in the row of all tables of the query.
        index: u32,
        attribute: u16,
    };
};

/// Where an expression is, which decides whether it can have aggregates.
pub const Place = enum {
    targets,
    having,
    order_by,
    where,
    join,
    group_by,
    values,
    limit,
    offset,
    update,
    default,
    aggregate_argument,
    filter,

    pub fn name(place: Place) []const u8 {
        return switch (place) {
            .targets => "SELECT",
            .having => "HAVING",
            .order_by => "ORDER BY",
            .where => "WHERE",
            .join => "JOIN conditions",
            .group_by => "GROUP BY",
            .values => "VALUES",
            .limit => "LIMIT",
            .offset => "OFFSET",
            .update => "UPDATE",
            .default => "DEFAULT expressions",
            .aggregate_argument, .filter => "FILTER",
        };
    }
};

pub const Binder = struct {
    /// Its arena holds what the binder makes.
    rt: *Runtime,
    source: []const u8,
    search_path: []const Oid,
    tables: std.ArrayList(Table) = .empty,
    /// Tables before this one can't be used here, and the row starts with `row_start`.
    first_table: usize = 0,
    row_start: u32 = 0,
    /// Number of values in the row of all tables so far.
    row_width: u32 = 0,
    place: Place = .targets,
    aggregates: std.ArrayList(bound.Aggregate) = .empty,
    /// What FOR UPDATE and the like say, and the tables that they apply to.
    locking: []const ast.Locking = &.{},
    locked: std.ArrayList(bound.LockedTable) = .empty,

    pub fn arena(b: *const Binder) Allocator {
        return b.rt.arena;
    }

    fn resolver(b: *const Binder) resolve.Resolver {
        return .{ .catalog = b.rt.catalog, .arena = b.rt.arena };
    }

    // Errors

    pub fn failAt(b: *Binder, state: SqlState, pos: u32, comptime fmt: []const u8, args: anytype) SqlError {
        return b.rt.diag.failAt(state, characterPosition(b.source, pos), fmt, args);
    }

    pub fn unsupported(b: *Binder, pos: u32, what: []const u8) SqlError {
        return b.failAt(.feature_not_supported, pos, "{s} is not supported yet", .{what});
    }

    pub fn typeName(b: *Binder, oid: Oid) SqlError![]const u8 {
        return type_names.format(b.arena(), b.rt.catalog, oid) catch b.rt.diag.outOfMemory();
    }

    pub fn joined(b: *Binder, parts: []const []const u8) SqlError![]const u8 {
        return std.mem.join(b.arena(), ".", parts) catch b.rt.diag.outOfMemory();
    }

    pub fn create(b: *Binder, item: anytype) SqlError!*const @TypeOf(item) {
        const copy = b.arena().create(@TypeOf(item)) catch return b.rt.diag.outOfMemory();
        copy.* = item;
        return copy;
    }

    pub fn dupe(b: *Binder, comptime T: type, items: []const T) SqlError![]const T {
        return b.arena().dupe(T, items) catch b.rt.diag.outOfMemory();
    }

    /// The code for a type whose values have to be looked into.
    pub fn typeCode(b: *Binder, oid: Oid, pos: u32) SqlError!*const value.Type {
        return registry.typeByOid(oid) orelse
            b.failAt(.feature_not_supported, pos, "type {s} is not supported yet", .{try b.typeName(oid)});
    }

    // Expressions

    /// For errors about the whole expression it starts with its leftmost operand.
    pub fn expr(b: *Binder, e: *const ast.Expr) SqlError!Expr {
        var result = try b.bindNode(e);
        var first = e;
        while (true) {
            first = switch (first.node) {
                .binary => |binary| binary.left,
                .logical => |logical| &logical.operands[0],
                .like => |like| like.operand,
                .cast => |cast| cast.operand,
                inline .is, .between, .in_list, .collate => |node| node.operand,
                .is_distinct => |distinct| distinct.left,
                else => break,
            };
            result.pos = @min(result.pos, first.pos);
        }
        return result;
    }

    fn bindNode(b: *Binder, e: *const ast.Expr) SqlError!Expr {
        const pos = e.pos;
        switch (e.node) {
            .null => return .{ .type_id = types.unknown, .pos = pos, .node = .{ .constant = .null } },
            .boolean => |x| return boolean(pos, .{ .constant = .{ .boolean = x } }),
            .integer, .decimal => |digits| {
                if (e.node == .integer) if (std.fmt.parseInt(i64, digits, 10)) |number| {
                    const is_small = std.math.cast(i32, number) != null;
                    return .{ .type_id = if (is_small) types.int4 else types.int8, .pos = pos, .node = .{ .constant = .{ .int = number } } };
                } else |_| {};
                return b.literal(pos, digits, types.numeric);
            },
            .string => |text| return .{ .type_id = types.unknown, .pos = pos, .node = .{ .constant = .{ .bytes = text } } },
            .bit_string, .hex_string => return b.unsupported(pos, "a bit string"),
            .parameter => |number| return b.failAt(.undefined_parameter, pos, "there is no parameter ${d}", .{number}),
            .default => return b.failAt(.syntax_error, pos, "DEFAULT is not allowed in this context", .{}),
            .column => |name| return b.column(name),
            .star => return b.failAt(.syntax_error, pos, "* is not allowed in this context", .{}),
            .unary => |unary| return b.operator(unary.operator, null, try b.expr(unary.operand)),
            .binary => |binary| return b.operator(binary.operator, try b.expr(binary.left), try b.expr(binary.right)),
            .logical => |logical| {
                const operands = try b.rt.alloc(Expr, logical.operands.len);
                const name = if (logical.operator == .@"and") "AND" else "OR";
                for (logical.operands, operands) |*operand, *result| result.* = try b.condition(operand, name);
                return boolean(pos, if (logical.operator == .@"and") .{ .all = operands } else .{ .any = operands });
            },
            .not => |operand| return boolean(pos, .{ .not = try b.create(try b.condition(operand, "NOT")) }),
            .is => |is| {
                const names: []const []const u8 = if (is.negated) &.{ "", "IS NOT TRUE", "IS NOT FALSE", "IS NOT UNKNOWN" } else &.{ "", "IS TRUE", "IS FALSE", "IS UNKNOWN" };
                const operand = if (is.what == .null) try b.expr(is.operand) else try b.condition(is.operand, names[@intFromEnum(is.what)]);
                return boolean(pos, .{ .is = .{ .operand = try b.create(operand), .what = is.what, .negated = is.negated } });
            },
            .is_distinct => |distinct| {
                const call = (try b.operator(.{ .pos = pos, .name = "=" }, try b.expr(distinct.left), try b.expr(distinct.right))).node.call;
                return boolean(pos, .{ .is_distinct = .{
                    .left = &call.arguments[0],
                    .right = &call.arguments[1],
                    .equals = call.function,
                    .negated = distinct.negated,
                } });
            },
            .between => |between| return b.bindBetween(pos, between),
            .in_list => |in| return b.inList(pos, in.operand, in.list, in.negated),
            .like => |like| {
                const name = switch (like.kind) {
                    .like => if (like.negated) "!~~" else "~~",
                    .ilike => if (like.negated) "!~~*" else "~~*",
                    .similar => return b.unsupported(pos, "SIMILAR TO"),
                };
                if (like.escape != null) return b.unsupported(pos, "LIKE with ESCAPE");
                return b.operator(.{ .pos = pos, .name = name }, try b.expr(like.operand), try b.expr(like.pattern));
            },
            .cast => |cast| {
                const target = try type_names.resolve(b, &cast.type);
                const operand = try b.expr(cast.operand);
                var result = try b.coerce(operand, target.oid, target.modifier, .explicit) orelse
                    return b.failAt(.cannot_coerce, pos, "cannot cast type {s} to {s}", .{ try b.typeName(operand.type_id), try b.typeName(target.oid) });
                if (result.modifier != target.modifier) {
                    result.modifier = target.modifier;
                    withoutOrigin(&result);
                }
                return result;
            },
            .collate => |collate| {
                for ([_][]const u8{ "C", "POSIX", "default" }) |name| {
                    if (std.mem.eql(u8, collate.name.last(), name)) break;
                } else return b.failAt(.undefined_object, pos, "collation \"{s}\" for encoding \"UTF8\" does not exist", .{collate.name.last()});
                const operand = try b.expr(collate.operand);
                switch (operand.type_id) {
                    types.text, types.varchar, types.bpchar, types.name, types.unknown => return operand,
                    else => return b.failAt(.datatype_mismatch, pos, "collations are not supported by type {s}", .{try b.typeName(operand.type_id)}),
                }
            },
            .call => |*call| return b.callFunction(pos, call),
            .special => |special| return b.specialFunction(pos, special.function, special.arguments),
            .case => |case| return b.bindCase(pos, case.operand, case.whens, case.otherwise),
            .in_query, .query, .exists, .array_query => return b.unsupported(pos, "a subquery in an expression"),
            .quantified => |quantified| return b.unsupported(quantified.operator.pos, "ANY or ALL"),
            .array, .subscript => return b.unsupported(pos, "an array"),
            .row, .field => return b.unsupported(pos, "a row value"),
            .grouping => return b.unsupported(pos, "GROUPING"),
            .current_of => return b.unsupported(pos, "WHERE CURRENT OF"),
        }
    }

    fn boolean(pos: u32, node: Expr.Node) Expr {
        return .{ .type_id = types.boolean, .pos = pos, .node = node };
    }

    /// Reads a constant as a value of this type.
    fn literal(b: *Binder, pos: u32, text: []const u8, type_id: Oid) SqlError!Expr {
        const code = try b.typeCode(type_id, pos);
        const constant = code.input(b.rt, text) catch |err| {
            b.rt.diag.report.?.position = characterPosition(b.source, pos);
            return err;
        };
        return .{ .type_id = type_id, .pos = pos, .node = .{ .constant = constant } };
    }

    /// An expression that must be boolean. `name` is what needs it.
    pub fn condition(b: *Binder, e: *const ast.Expr, name: []const u8) SqlError!Expr {
        const operand = try b.expr(e);
        return try b.coerce(operand, types.boolean, -1, .assignment) orelse
            b.failAt(.datatype_mismatch, operand.pos, "argument of {s} must be type boolean, not type {s}", .{ name, try b.typeName(operand.type_id) });
    }

    pub fn column(b: *Binder, name: ast.Name) SqlError!Expr {
        const last = name.last();
        if (b.place == .default) return b.failAt(.feature_not_supported, name.pos, "cannot use column reference in DEFAULT expression", .{});
        if (name.parts.len == 1) {
            if (try b.findColumn(last, name.pos)) |found| return found;
            for (b.tables.items[b.first_table..]) |*table| {
                if (std.mem.eql(u8, table.name, last)) return b.unsupported(name.pos, "a row value");
            }
            const err = b.failAt(.undefined_column, name.pos, "column \"{s}\" does not exist", .{last});
            for (b.tables.items[0..b.first_table]) |table| for (table.columns) |c| {
                if (std.mem.eql(u8, c.name, last)) b.rt.diag.setDetail("There is a column named \"{s}\" in table \"{s}\", but it cannot be referenced from this part of the query.", .{ last, table.name });
            };
            return err;
        }
        const prefix: ast.Name = .{ .pos = name.pos, .parts = name.parts[0 .. name.parts.len - 1] };
        const table = try b.findTable(prefix);
        var found: ?Expr = null;
        for (table.columns) |*c| {
            if (!std.mem.eql(u8, c.name, last)) continue;
            if (found != null) return b.failAt(.ambiguous_column, name.pos, "column reference \"{s}\" is ambiguous", .{last});
            found = try b.columnExpr(table, c, name.pos);
        }
        return found orelse b.failAt(.undefined_column, name.pos, "column {s}.{s} does not exist", .{ table.name, last });
    }

    /// Looks for a column by its name alone.
    pub fn findColumn(b: *Binder, name: []const u8, pos: u32) SqlError!?Expr {
        var found: ?Expr = null;
        for (b.tables.items[b.first_table..]) |*table| for (table.columns) |*c| {
            if (!std.mem.eql(u8, c.name, name)) continue;
            if (found != null) return b.failAt(.ambiguous_column, pos, "column reference \"{s}\" is ambiguous", .{name});
            found = try b.columnExpr(table, c, pos);
        };
        return found;
    }

    pub fn columnExpr(b: *Binder, table: *const Table, c: *const Table.Column, pos: u32) SqlError!Expr {
        return .{ .type_id = c.type_id, .modifier = c.modifier, .pos = pos, .node = .{ .column = .{
            .index = c.index - b.row_start,
            .name = try b.joined(&.{ table.name, c.name }),
            .table_id = if (table.relation) |relation| relation.class.oid else 0,
            .attribute = c.attribute,
        } } };
    }

    /// The table that `t` in `t.a` or `t.*` stands for.
    pub fn findTable(b: *Binder, name: ast.Name) SqlError!*const Table {
        const last = name.last();
        if (name.parts.len > 2) return b.unsupported(name.pos, "a name with so many parts");
        for (b.tables.items[b.first_table..]) |*table| {
            if (!std.mem.eql(u8, table.name, last)) continue;
            if (name.parts.len == 1) return table;
            const relation = table.relation orelse continue;
            if (!table.is_aliased and b.rt.catalog.findNamespace(name.parts[0]) == relation.class.relnamespace) return table;
        }
        for (b.tables.items) |*table| {
            const is_hidden = std.mem.eql(u8, table.name, last);
            const relation = table.relation orelse continue;
            if (!is_hidden and !std.mem.eql(u8, relation.class.relname, last)) continue;
            const err = b.failAt(.undefined_table, name.pos, "invalid reference to FROM-clause entry for table \"{s}\"", .{last});
            if (is_hidden) {
                b.rt.diag.setDetail("There is an entry for table \"{s}\", but it cannot be referenced from this part of the query.", .{last});
            } else b.rt.diag.setHint("Perhaps you meant to reference the table alias \"{s}\".", .{table.name});
            return err;
        }
        return b.failAt(.undefined_table, name.pos, "missing FROM-clause entry for table \"{s}\"", .{last});
    }

    // Conversions

    /// Null if there is no such conversion. A constant of unknown type always works, or fails with
    /// an error about its text.
    pub fn coerce(b: *Binder, operand: Expr, target: Oid, modifier: i32, context: resolve.Context) SqlError!?Expr {
        const source = operand.type_id;
        var result = operand;
        if (source == target) {
            // Only the modifier may differ.
        } else if (target == types.any) {
            return operand;
        } else if (source == types.unknown) {
            result = if (operand.isNull())
                .{ .type_id = target, .pos = operand.pos, .node = .{ .constant = .null } }
            else
                try b.literal(operand.pos, operand.node.constant.bytes, target);
        } else {
            result.type_id = target;
            result.modifier = -1;
            switch (b.resolver().conversion(source, target, context)) {
                .none => return null,
                .relabel => {
                    withoutOrigin(&result);
                    const from = storageOf(b.rt.catalog, source);
                    const to = storageOf(b.rt.catalog, target);
                    if (from == .int and to == .int and from.int.is_signed != to.int.is_signed) {
                        result.node = .{ .reinterpret = .{ .operand = try b.create(operand), .is_signed = to.int.is_signed } };
                    }
                },
                .function => |f| result.node = try b.conversionCall(f, operand, modifier, context),
                .text => result.node = .{ .through_text = .{
                    .operand = try b.create(operand),
                    .from = try b.typeCode(source, operand.pos),
                    .to = try b.typeCode(target, operand.pos),
                } },
                .array => return b.unsupported(operand.pos, "conversion of arrays"),
            }
        }
        if (modifier == -1 or result.modifier == modifier) return result;
        for (&builtins.casts) |cast| if (cast.source == target and cast.target == target) {
            result.node = try b.conversionCall(resolve.functionByOid(cast.function).?, result, modifier, context);
            break;
        };
        result.modifier = modifier;
        return result;
    }

    /// Once converted, it is no longer the column itself for the client.
    fn withoutOrigin(operand: *Expr) void {
        if (operand.node != .column) return;
        operand.node.column.table_id = 0;
        operand.node.column.attribute = 0;
    }

    /// Conversion functions may also take the modifier, and whether the conversion is explicit.
    fn conversionCall(b: *Binder, f: *const builtins.Function, operand: Expr, modifier: i32, context: resolve.Context) SqlError!Expr.Node {
        const all = [_]Expr{
            operand,
            .{ .type_id = types.int4, .pos = operand.pos, .node = .{ .constant = .{ .int = modifier } } },
            boolean(operand.pos, .{ .constant = .{ .boolean = context == .explicit } }),
        };
        return b.callNode(f, try b.dupe(Expr, all[0..f.arguments.len]), operand.pos);
    }

    fn callNode(b: *Binder, f: *const builtins.Function, arguments: []const Expr, pos: u32) SqlError!Expr.Node {
        const code = registry.functionBySource(f.source) orelse
            return b.failAt(.feature_not_supported, pos, "function {s} is not supported yet", .{f.name});
        return .{ .call = .{ .function = code, .is_strict = f.is_strict, .arguments = arguments } };
    }

    /// Constants whose type nothing decides are text.
    pub fn withoutUnknown(b: *Binder, operand: Expr) SqlError!Expr {
        return if (operand.type_id == types.unknown) (try b.coerce(operand, types.text, -1, .implicit)).? else operand;
    }

    /// Converts all to the type they have in common. `name` is what needs it.
    pub fn unify(b: *Binder, operands: []Expr, name: []const u8) SqlError!void {
        if (operands.len == 0) return;
        const oids = try b.rt.alloc(Oid, operands.len);
        for (operands, oids) |operand, *oid| oid.* = operand.type_id;
        const common = b.resolver().commonType(oids) orelse {
            var count: usize = 2;
            while (b.resolver().commonType(oids[0..count]) != null) count += 1;
            const before = b.resolver().commonType(oids[0 .. count - 1]).?;
            return b.failAt(.datatype_mismatch, operands[count - 1].pos, "{s} types {s} and {s} cannot be matched", .{
                name, try b.typeName(before), try b.typeName(oids[count - 1]),
            });
        };
        var modifier = operands[0].modifier;
        for (operands) |operand| if (operand.type_id != common or operand.modifier != modifier) {
            modifier = -1;
        };
        for (operands) |*operand| {
            operand.* = try b.coerce(operand.*, common, -1, .implicit) orelse
                return b.failAt(.cannot_coerce, operand.pos, "{s} could not convert type {s} to {s}", .{
                    name, try b.typeName(operand.type_id), try b.typeName(common),
                });
            operand.modifier = modifier;
        }
    }

    // Operators and functions

    fn operator(b: *Binder, name: ast.Operator, left: ?Expr, right: Expr) SqlError!Expr {
        const left_type = if (left) |l| l.type_id else 0;
        const is_system = if (name.schema) |schema| std.mem.eql(u8, schema, "pg_catalog") else true;
        const found = (if (is_system) b.resolver().operator(name.name, left_type, right.type_id) else error.NotFound) catch |err| {
            if (err == error.OutOfMemory) return b.rt.diag.outOfMemory();
            const left_name = if (left != null) try b.typeName(left_type) else "";
            const space = if (left != null) " " else "";
            const args = .{ left_name, space, name.name, try b.typeName(right.type_id) };
            if (err == error.NotFound) {
                b.failAt(.undefined_function, name.pos, "operator does not exist: {s}{s}{s} {s}", args) catch {};
                b.rt.diag.setHint("No operator matches the given name and argument types. You might need to add explicit type casts.", .{});
            } else {
                b.failAt(.ambiguous_function, name.pos, "operator is not unique: {s}{s}{s} {s}", args) catch {};
                b.rt.diag.setHint("Could not choose a best candidate operator. You might need to add explicit type casts.", .{});
            }
            return error.SqlError;
        };
        const f = resolve.functionByOid(found.function) orelse
            return b.failAt(.feature_not_supported, name.pos, "operator {s} is not supported yet", .{name.name});
        const both = [_]Expr{ left orelse right, right };
        return b.applyFunction(f, f.arguments, if (left == null) both[1..] else &both, name.pos);
    }

    /// `declared` are the types of the parameters for each argument.
    fn applyFunction(b: *Binder, f: *const builtins.Function, declared: []const Oid, arguments: []const Expr, pos: u32) SqlError!Expr {
        const wanted = b.arena().dupe(Oid, declared) catch return b.rt.diag.outOfMemory();
        const actual = try b.rt.alloc(Oid, arguments.len);
        for (arguments, actual) |argument, *oid| oid.* = argument.type_id;
        if (std.mem.eql(u8, f.name, "textanycat") or std.mem.eql(u8, f.name, "anytextcat")) {
            // SQL in PostgreSQL: `$1 || $2::pg_catalog.text`
            const texts = try b.rt.alloc(Expr, arguments.len);
            for (arguments, texts) |argument, *text| {
                text.* = try b.coerce(argument, types.text, -1, .explicit) orelse return b.unsupported(argument.pos, "this conversion to text");
            }
            const concatenation = &builtins.functions[resolve.functionsNamed("textcat")[0]];
            return .{ .type_id = types.text, .pos = pos, .node = try b.callNode(concatenation, texts, pos) };
        }
        const result = b.resolver().instantiate(actual, wanted, f.result) catch |err| switch (err) {
            error.Undetermined => return b.failAt(.datatype_mismatch, pos, "could not determine polymorphic type because input has type unknown", .{}),
            error.NoArrayType => return b.failAt(.undefined_object, pos, "could not find array type", .{}),
        };
        const converted = try b.rt.alloc(Expr, arguments.len);
        for (arguments, wanted, converted) |argument, oid, *c| {
            c.* = try b.coerce(argument, oid, -1, .implicit) orelse
                return b.failAt(.cannot_coerce, argument.pos, "cannot cast type {s} to {s}", .{ try b.typeName(argument.type_id), try b.typeName(oid) });
        }
        return .{ .type_id = result, .pos = pos, .node = try b.callNode(f, converted, pos) };
    }

    fn callFunction(b: *Binder, pos: u32, c: *const ast.Call) SqlError!Expr {
        const name = c.name.last();
        if (c.over != null) return b.unsupported(pos, "a window function");
        if (c.within_group or c.order_by.len > 0) return b.unsupported(pos, "an ordered aggregate");
        const is_system = switch (c.name.parts.len) {
            1 => true,
            2 => if (b.rt.catalog.findNamespace(c.name.parts[0])) |namespace| namespace == rows.catalog_namespace else return b.failAt(.invalid_schema_name, pos, "schema \"{s}\" does not exist", .{c.name.parts[0]}),
            else => return b.failAt(.syntax_error, pos, "improper qualified name (too many dotted names): {s}", .{try b.joined(c.name.parts)}),
        };
        const named = resolve.functionsNamed(name);
        const is_aggregate = is_system and named.len > 0 and builtins.functions[named[0]].kind == .aggregate;

        const place = b.place;
        if (is_aggregate) b.place = .aggregate_argument;
        const arguments = try b.rt.alloc(Expr, c.arguments.len);
        const oids = try b.rt.alloc(Oid, c.arguments.len);
        for (c.arguments, arguments, oids) |*argument, *result, *oid| {
            if (argument.name != null) return b.unsupported(argument.value.pos, "a named argument");
            result.* = try b.expr(&argument.value);
            oid.* = result.type_id;
        }
        b.place = place;

        const called = (if (is_system) b.resolver().function(name, oids, c.variadic) else error.NotFound) catch |err| {
            if (err == error.OutOfMemory) return b.rt.diag.outOfMemory();
            var list: std.ArrayList([]const u8) = .empty;
            for (oids) |oid| list.append(b.arena(), try b.typeName(oid)) catch return b.rt.diag.outOfMemory();
            const shown = std.mem.join(b.arena(), ", ", list.items) catch return b.rt.diag.outOfMemory();
            const full_name = try b.joined(c.name.parts);
            if (err == error.NotFound) {
                b.failAt(.undefined_function, pos, "function {s}({s}) does not exist", .{ full_name, shown }) catch {};
                b.rt.diag.setHint("No function matches the given name and argument types. You might need to add explicit type casts.", .{});
            } else {
                b.failAt(.ambiguous_function, pos, "function {s}({s}) is not unique", .{ full_name, shown }) catch {};
                b.rt.diag.setHint("Could not choose a best candidate function. You might need to add explicit type casts.", .{});
            }
            return error.SqlError;
        };
        const f = switch (called) {
            .cast => |target| return try b.coerce(arguments[0], target, -1, .explicit) orelse
                b.failAt(.cannot_coerce, pos, "cannot cast type {s} to {s}", .{ try b.typeName(oids[0]), try b.typeName(target) }),
            .function => |f| f,
        };
        if (f.function.returns_set) return b.unsupported(pos, "a function that returns a set");
        if (f.variadic_from != null or c.variadic or arguments.len < f.function.arguments.len) return b.unsupported(pos, "this way to call a function");
        switch (f.function.kind) {
            .aggregate => return b.aggregate(pos, c, f.function, arguments),
            .window => return b.failAt(.windowing_error, pos, "window function {s} requires an OVER clause", .{name}),
            .function => {},
        }
        const state: SqlState = .wrong_object_type;
        if (c.star) return b.failAt(state, pos, "{s}(*) specified, but {s} is not an aggregate function", .{ name, name });
        if (c.distinct) return b.failAt(state, pos, "DISTINCT specified, but {s} is not an aggregate function", .{name});
        if (c.filter != null) return b.failAt(state, pos, "FILTER specified, but {s} is not an aggregate function", .{name});
        return b.applyFunction(f.function, f.declared, arguments, pos);
    }

    fn aggregate(b: *Binder, pos: u32, c: *const ast.Call, f: *const builtins.Function, arguments: []const Expr) SqlError!Expr {
        switch (b.place) {
            .targets, .having, .order_by => {},
            .aggregate_argument => return b.failAt(.grouping_error, pos, "aggregate function calls cannot be nested", .{}),
            else => return b.failAt(.grouping_error, pos, "aggregate functions are not allowed in {s}", .{b.place.name()}),
        }
        if (arguments.len == 0 and !c.star) {
            return b.failAt(.wrong_object_type, pos, "{s}(*) must be used to call a parameterless aggregate function", .{f.name});
        }
        var result: bound.Aggregate = .{ .kind = .count, .argument = null, .is_distinct = c.distinct };
        const name = f.source;
        if (arguments.len > 1) return b.failAt(.feature_not_supported, pos, "function {s} is not supported yet", .{f.name});
        if (arguments.len == 1) {
            const argument = try b.withoutUnknown((try b.coerce(arguments[0], f.arguments[0], -1, .implicit)).?);
            result.argument = argument;
            const needs_code = c.distinct or !std.mem.eql(u8, f.name, "count");
            if (needs_code) result.argument_type = try b.typeCode(argument.type_id, pos);
            if (c.distinct) _ = try b.comparison(argument.type_id, pos, .equality);
            const Kind = bound.Aggregate.Kind;
            const is_sum = std.mem.eql(u8, f.name, "sum");
            const kind: ?Kind = if (std.mem.eql(u8, f.name, "count"))
                .count
            else if (std.mem.eql(u8, f.name, "min"))
                .min
            else if (std.mem.eql(u8, f.name, "max"))
                .max
            else if (is_sum or std.mem.eql(u8, f.name, "avg")) switch (argument.type_id) {
                types.int2, types.int4 => if (is_sum) .sum_int else .avg_int,
                types.int8 => if (is_sum) .sum_bigint else .avg_int,
                types.float4 => if (is_sum) .sum_float4 else .avg_float,
                types.float8 => if (is_sum) .sum_float8 else .avg_float,
                types.numeric => if (is_sum) .sum_numeric else .avg_numeric,
                else => null,
            } else null;
            result.kind = kind orelse return b.failAt(.feature_not_supported, pos, "function {s} is not supported yet", .{name});
        }
        if (c.filter) |filter| {
            const place = b.place;
            b.place = .filter;
            defer b.place = place;
            result.filter = try b.condition(filter, "FILTER");
        }
        b.aggregates.append(b.arena(), result) catch return b.rt.diag.outOfMemory();
        return .{ .type_id = f.result, .pos = pos, .node = .{ .aggregate = @intCast(b.aggregates.items.len - 1) } };
    }

    pub fn comparison(b: *Binder, oid: Oid, pos: u32, what: enum { equality, ordering }) SqlError!*const value.Type {
        const code = try b.typeCode(oid, pos);
        if (code.compare != null and code.hash != null) return code;
        const err = b.failAt(.undefined_function, pos, "could not identify an {t} operator for type {s}", .{ what, try b.typeName(oid) });
        if (what == .ordering) b.rt.diag.setHint("Use an explicit ordering operator or modify the query.", .{});
        return err;
    }

    fn specialFunction(b: *Binder, pos: u32, function: ast.Special, arguments: []const ast.Expr) SqlError!Expr {
        const operands = try b.rt.alloc(Expr, arguments.len);
        for (arguments, operands) |*argument, *operand| operand.* = try b.expr(argument);
        switch (function) {
            .coalesce => {
                try b.unify(operands, "COALESCE");
                return .{ .type_id = operands[0].type_id, .modifier = operands[0].modifier, .pos = pos, .node = .{ .coalesce = operands } };
            },
            .greatest, .least => {
                try b.unify(operands, if (function == .greatest) "GREATEST" else "LEAST");
                const oid = operands[0].type_id;
                return .{ .type_id = oid, .modifier = operands[0].modifier, .pos = pos, .node = .{ .extreme = .{
                    .operands = operands,
                    .compare = (try b.comparison(oid, pos, .ordering)).compare.?,
                    .is_greatest = function == .greatest,
                } } };
            },
            .nullif => {
                const equals = (try b.operator(.{ .pos = pos, .name = "=" }, operands[0], operands[1])).node.call;
                const first = equals.arguments[0];
                const again: Expr = .{ .type_id = first.type_id, .modifier = first.modifier, .pos = pos, .node = .let_value };
                const body: Expr = .{ .type_id = first.type_id, .pos = pos, .node = .{ .case = .{
                    .whens = try b.dupe(Expr.When, &.{.{
                        .condition = boolean(pos, .{ .call = .{
                            .function = equals.function,
                            .is_strict = equals.is_strict,
                            .arguments = try b.dupe(Expr, &.{ again, equals.arguments[1] }),
                        } }),
                        .result = .{ .type_id = first.type_id, .pos = pos, .node = .{ .constant = .null } },
                    }}),
                    .otherwise = try b.create(again),
                } } };
                return b.let(first, body);
            },
            .current_date, .current_time, .current_timestamp, .localtime, .localtimestamp, .system_user => return b.unsupported(pos, "this function"),
            .current_user, .session_user, .current_schema, .current_catalog => {
                const name = if (function == .current_catalog) "current_database" else @tagName(function);
                const f = &builtins.functions[resolve.functionsNamed(name)[0]];
                return b.applyFunction(f, &.{}, &.{}, pos);
            },
        }
    }

    fn let(b: *Binder, bound_value: Expr, body: Expr) SqlError!Expr {
        return .{ .type_id = body.type_id, .modifier = body.modifier, .pos = body.pos, .node = .{ .let = .{
            .value = try b.create(bound_value),
            .body = try b.create(body),
        } } };
    }

    fn letValue(of: Expr) Expr {
        return .{ .type_id = of.type_id, .modifier = of.modifier, .pos = of.pos, .node = .let_value };
    }

    fn bindCase(b: *Binder, pos: u32, operand: ?*const ast.Expr, whens: []const ast.When, otherwise: ?*const ast.Expr) SqlError!Expr {
        const tested = if (operand) |o| try b.withoutUnknown(try b.expr(o)) else null;
        const conditions = try b.rt.alloc(Expr, whens.len);
        // PostgreSQL looks at ELSE first, which matters for errors.
        const results = try b.rt.alloc(Expr, whens.len + 1);
        for (whens, conditions, results[1..]) |*when, *c, *result| {
            c.* = if (tested) |t|
                try b.operator(.{ .pos = when.pos, .name = "=" }, letValue(t), try b.expr(&when.condition))
            else
                try b.condition(&when.condition, "CASE/WHEN");
            result.* = try b.expr(&when.result);
        }
        results[0] = if (otherwise) |o| try b.expr(o) else .{ .type_id = types.unknown, .pos = pos, .node = .{ .constant = .null } };
        try b.unify(results, "CASE");
        const all = try b.rt.alloc(Expr.When, whens.len);
        for (all, conditions, results[1..]) |*when, c, result| when.* = .{ .condition = c, .result = result };
        const case: Expr = .{ .type_id = results[0].type_id, .modifier = results[0].modifier, .pos = pos, .node = .{ .case = .{
            .whens = all,
            .otherwise = &results[0],
        } } };
        return if (tested) |t| b.let(t, case) else case;
    }

    fn inList(b: *Binder, pos: u32, operand: *const ast.Expr, list: []const ast.Expr, negated: bool) SqlError!Expr {
        // First the tested value, then the items.
        const all = try b.rt.alloc(Expr, list.len + 1);
        all[0] = try b.expr(operand);
        for (list, all[1..]) |*item, *result| result.* = try b.expr(item);
        const oids = try b.rt.alloc(Oid, all.len);
        for (all, oids) |item, *oid| oid.* = item.type_id;
        // Without a common type each comparison has to find its own.
        if (b.resolver().commonType(oids)) |common| {
            const can_convert = for (oids) |oid| {
                if (!b.resolver().canConvert(oid, common, .implicit)) break false;
            } else true;
            if (can_convert) try b.unify(all, "IN");
        }
        all[0] = try b.withoutUnknown(all[0]);
        const comparisons = try b.rt.alloc(Expr, list.len);
        for (all[1..], comparisons) |item, *result| {
            result.* = try b.operator(.{ .pos = pos, .name = "=" }, letValue(all[0]), item);
        }
        var body = boolean(pos, .{ .any = comparisons });
        if (negated) body = boolean(pos, .{ .not = try b.create(body) });
        return b.let(all[0], body);
    }

    fn bindBetween(b: *Binder, pos: u32, between: @FieldType(ast.Expr.Node, "between")) SqlError!Expr {
        const tested = try b.expr(between.operand);
        const limits = [_]Expr{ try b.expr(between.low), try b.expr(between.high) };
        const again = letValue(tested);
        // An unknown constant takes its type from what it is compared with, so it is not shared.
        const left = if (tested.type_id == types.unknown) tested else again;
        var ranges: [2]Expr = undefined;
        for (&ranges, 0..) |*range, i| range.* = boolean(pos, .{ .all = try b.dupe(Expr, &.{
            try b.operator(.{ .pos = pos, .name = ">=" }, left, limits[i]),
            try b.operator(.{ .pos = pos, .name = "<=" }, left, limits[1 - i]),
        }) });
        var body = if (between.symmetric) boolean(pos, .{ .any = try b.dupe(Expr, &ranges) }) else ranges[0];
        if (between.negated) body = boolean(pos, .{ .not = try b.create(body) });
        return if (tested.type_id == types.unknown) body else b.let(tested, body);
    }
};

/// How values of a type are stored, also for types that don't work otherwise.
pub fn storageOf(catalog: *const Catalog, oid: Oid) value.Storage {
    if (registry.typeByOid(oid)) |code| return code.storage;
    const t = catalog.typeOf(oid).?;
    if (!t.typbyval) return .bytes;
    return switch (t.typlen) {
        1, 2, 4, 8 => |len| .{ .int = .{ .len = @intCast(len), .is_signed = len != 4 } },
        else => .bytes,
    };
}
