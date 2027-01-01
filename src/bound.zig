//! Statements after names and types are resolved: what the executor works on.

const std = @import("std");
const LockMode = @import("locks.zig").Mode;
const IsTest = @import("ast.zig").IsTest;
const Oid = @import("catalog.zig").Oid;
const NewTable = @import("catalog.zig").NewTable;
const Relation = @import("catalog.zig").Relation;
const value = @import("value.zig");
const Value = value.Value;
const WaitPolicy = @import("ast.zig").WaitPolicy;

pub const Expr = struct {
    type_id: Oid,
    modifier: i32 = -1,
    /// In bytes, for errors.
    pos: u32,
    node: Node,

    pub const Node = union(enum) {
        constant: Value,
        column: Column,
        /// Place in the list of aggregates of the query.
        aggregate: u32,
        call: Call,
        /// The value as text, read as another type.
        through_text: struct { operand: *const Expr, from: *const value.Type, to: *const value.Type },
        /// The same 32 bits with or without a sign.
        reinterpret: struct { operand: *const Expr, is_signed: bool },
        all: []const Expr,
        any: []const Expr,
        not: *const Expr,
        is: struct { operand: *const Expr, what: IsTest, negated: bool },
        is_distinct: struct { left: *const Expr, right: *const Expr, equals: value.Call, negated: bool },
        case: struct { whens: []const When, otherwise: *const Expr },
        coalesce: []const Expr,
        extreme: struct { operands: []const Expr, compare: *const fn (Value, Value) std.math.Order, is_greatest: bool },
        /// Makes `value` known as `.let_value` in `body`, so that it is computed once.
        let: struct { value: *const Expr, body: *const Expr },
        let_value,
    };

    pub const Column = struct {
        /// Place in the row.
        index: u32,
        /// As errors name it.
        name: []const u8,
        table_id: Oid = 0,
        attribute: u16 = 0,
    };

    pub const Call = struct { function: value.Call, is_strict: bool, arguments: []const Expr };
    pub const When = struct { condition: Expr, result: Expr };

    pub fn isNull(expr: *const Expr) bool {
        return expr.node == .constant and expr.node.constant == .null;
    }

    /// Whether both always give the same value. Positions don't matter.
    pub fn eql(a: *const Expr, b: *const Expr) bool {
        if (a.type_id != b.type_id or a.modifier != b.modifier) return false;
        if (a.node == .column and b.node == .column) return a.node.column.index == b.node.column.index;
        return eqlAny(Node, a.node, b.node);
    }

    fn eqlAny(comptime T: type, a: T, b: T) bool {
        if (T == Expr) return a.eql(&b);
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                inline for (info.fields) |field| if (!eqlAny(field.type, @field(a, field.name), @field(b, field.name))) return false;
                return true;
            },
            .@"union" => |info| {
                if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
                inline for (info.fields) |field| {
                    if (a == @field(info.tag_type.?, field.name)) return eqlAny(field.type, @field(a, field.name), @field(b, field.name));
                }
                unreachable;
            },
            .pointer => |info| {
                if (info.size == .slice) {
                    if (a.len != b.len) return false;
                    for (a, b) |x, y| if (!eqlAny(info.child, x, y)) return false;
                    return true;
                }
                return if (info.child == Expr) a.eql(b) else a == b;
            },
            .void => return true,
            // Bits, so that a NaN equals itself.
            .float => return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b)),
            else => return a == b,
        }
    }
};

/// What gives rows. A row is a list of values that the expressions above it refer to by place.
pub const Plan = struct {
    /// Number of values in a row.
    width: u32,
    node: Node,

    pub const Node = union(enum) {
        /// Of rows of expressions. `SELECT 1` has one row without values.
        values: []const []const Expr,
        scan: Scan,
        /// The values of the left side, then those of the right.
        join: struct { left: *const Plan, right: *const Plan, condition: ?*const Expr },
        filter: struct { input: *const Plan, condition: *const Expr },
        project: struct { input: *const Plan, exprs: []const Expr },
        aggregate: GroupBy,
        /// The first row of each set of equal ones.
        distinct: struct { input: *const Plan, types: []const *const value.Type },
        sort: struct { input: *const Plan, keys: []const SortKey },
        limit: struct { input: *const Plan, limit: ?*const Expr, offset: ?*const Expr },
        lock: struct { input: *const Plan, tables: []const LockedTable },
    };

    pub const Scan = struct {
        relation: *const Relation,
        /// Adds the `TupleId` of the row as a number after the columns.
        has_id: bool = false,
        /// Place in the list of tables of the query.
        table: u32,
    };
};

/// A table whose rows a query locks.
pub const LockedTable = struct {
    relation: *const Relation,
    /// Place in the list of tables of the query.
    table: u32,
    /// Where the row has the `TupleId`.
    index: u32,
    mode: LockMode,
    wait: WaitPolicy,
};

/// Gives the keys, then the results of the aggregates.
pub const GroupBy = struct {
    input: *const Plan,
    keys: []const Expr,
    key_types: []const *const value.Type,
    aggregates: []const Aggregate,
    /// Without GROUP BY there is one group, even for no rows.
    is_single: bool,
};

pub const Aggregate = struct {
    kind: Kind,
    /// Null for `count(*)`.
    argument: ?Expr,
    argument_type: ?*const value.Type = null,
    filter: ?Expr = null,
    is_distinct: bool = false,

    pub const Kind = enum { count, min, max, sum_int, sum_bigint, sum_float4, sum_float8, sum_numeric, avg_int, avg_float, avg_numeric };
};

pub const SortKey = struct {
    index: u32,
    compare: *const fn (Value, Value) std.math.Order,
    is_descending: bool,
    nulls_first: bool,
};

pub const Output = struct {
    name: []const u8,
    type_id: Oid,
    modifier: i32,
    table_id: Oid,
    attribute: u16,
    pos: u32,
    /// The value if it is always the same. INSERT converts a constant of unknown type itself.
    constant: ?Value,
};

pub const Query = struct {
    plan: *const Plan,
    /// The plan may give more values than these.
    outputs: []const Output,
    locks_rows: bool,
};

pub const Insert = struct {
    relation: *Relation,
    /// Gives one value for each column of the table, in order.
    plan: *const Plan,
};

pub const Update = struct {
    relation: *Relation,
    /// Gives the new values of all columns, then the `TupleId`.
    plan: *const Plan,
};

pub const Delete = struct {
    relation: *Relation,
    /// Gives the `TupleId`.
    plan: *const Plan,
};

pub const CreateTable = union(enum) {
    new: NewTable,
    /// The name of a table that is there already, with IF NOT EXISTS.
    exists: []const u8,
};

pub const DropTable = struct {
    relations: []const *Relation,
    /// What does not exist, as messages, with IF EXISTS.
    skipped: []const []const u8,
};
