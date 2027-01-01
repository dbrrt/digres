//! Syntax trees: what the parser makes of SQL text, before any name is looked up.
//!
//! `pos` fields are byte offsets in the source, for error messages.

const std = @import("std");

/// A name with its qualifiers, outermost first: `schema.table`.
pub const Name = struct {
    pos: u32,
    parts: []const []const u8,

    pub fn last(name: Name) []const u8 {
        return name.parts[name.parts.len - 1];
    }
};

/// Built-in SQL type names are resolved here: `int` becomes `pg_catalog.int4`.
pub const TypeName = struct {
    name: Name,
    /// `numeric(10, 2)` has two.
    modifiers: []const Expr = &.{},
    /// Array dimensions; the sizes have no effect, as in PostgreSQL.
    dimensions: u8 = 0,
    is_set: bool = false,
    /// `table.column%TYPE`
    of_column: bool = false,
};

pub const Expr = struct {
    pos: u32,
    /// Levels of nesting, limited so that recursion over a tree is safe.
    height: u16,
    node: Node,

    pub const Node = union(enum) {
        null,
        boolean: bool,
        /// Decimal digits with an optional minus sign.
        integer: []const u8,
        decimal: []const u8,
        string: []const u8,
        bit_string: []const u8,
        hex_string: []const u8,
        parameter: u32,
        /// `DEFAULT` in VALUES and SET.
        default,
        column: Name,
        /// `*` or `t.*`; the name is without the star.
        star: Name,
        unary: Unary,
        binary: Binary,
        /// AND and OR with two or more operands.
        logical: struct { operator: enum { @"and", @"or" }, operands: []const Expr },
        not: *const Expr,
        is: struct { operand: *const Expr, what: IsTest, negated: bool },
        is_distinct: struct { left: *const Expr, right: *const Expr, negated: bool },
        between: struct { operand: *const Expr, low: *const Expr, high: *const Expr, symmetric: bool, negated: bool },
        in_list: struct { operand: *const Expr, list: []const Expr, negated: bool },
        in_query: struct { operand: *const Expr, query: *const Select, negated: bool },
        /// `x = ANY (...)`; the right side is an array or a query.
        quantified: struct { operator: Operator, left: *const Expr, right: *const Expr, all: bool },
        like: struct { kind: LikeKind, operand: *const Expr, pattern: *const Expr, escape: ?*const Expr, negated: bool },
        cast: struct { operand: *const Expr, type: TypeName },
        collate: struct { operand: *const Expr, name: Name },
        call: Call,
        /// Functions with a grammar or evaluation of their own.
        special: struct { function: Special, arguments: []const Expr },
        case: struct { operand: ?*const Expr, whens: []const When, otherwise: ?*const Expr },
        query: *const Select,
        exists: *const Select,
        array: []const Expr,
        array_query: *const Select,
        row: []const Expr,
        subscript: struct { base: *const Expr, lower: ?*const Expr, upper: ?*const Expr, is_slice: bool },
        /// `(expr).name`; the name is null for `(expr).*`.
        field: struct { base: *const Expr, name: ?[]const u8 },
        grouping: []const Expr,
        /// `CURRENT OF cursor`
        current_of: []const u8,
    };
};

/// An operator name, with a schema when written as `OPERATOR(schema.+)`.
pub const Operator = struct { pos: u32, schema: ?[]const u8 = null, name: []const u8 };

pub const Unary = struct { operator: Operator, operand: *const Expr };
pub const Binary = struct { operator: Operator, left: *const Expr, right: *const Expr };
pub const IsTest = enum { null, true, false, unknown };
pub const LikeKind = enum { like, ilike, similar };
pub const When = struct { pos: u32, condition: Expr, result: Expr };

pub const Special = enum {
    coalesce,
    nullif,
    greatest,
    least,
    current_date,
    current_time,
    current_timestamp,
    localtime,
    localtimestamp,
    current_user,
    session_user,
    system_user,
    current_catalog,
    current_schema,
};

pub const Call = struct {
    name: Name,
    arguments: []const Argument = &.{},
    /// `count(*)`
    star: bool = false,
    distinct: bool = false,
    /// The last argument is an array that stands for the variadic arguments.
    variadic: bool = false,
    order_by: []const SortItem = &.{},
    within_group: bool = false,
    filter: ?*const Expr = null,
    over: ?Window = null,
};

pub const Argument = struct { name: ?[]const u8 = null, value: Expr };

pub const Window = struct {
    /// A window from the WINDOW clause: used as is, or extended.
    base: ?[]const u8 = null,
    /// `OVER name`, without parentheses.
    is_reference: bool = false,
    partition_by: []const Expr = &.{},
    order_by: []const SortItem = &.{},
    frame: ?Frame = null,
};

pub const Frame = struct {
    mode: enum { rows, range, groups },
    start: Bound,
    /// Without one, the frame ends at the current row.
    end: ?Bound = null,
    exclude: enum { no_others, current_row, group, ties } = .no_others,

    pub const Bound = union(enum) {
        unbounded_preceding,
        preceding: *const Expr,
        current_row,
        following: *const Expr,
        unbounded_following,
    };
};

pub const SortItem = struct {
    expr: Expr,
    direction: union(enum) { ascending, descending, using: Operator } = .ascending,
    nulls: enum { default, first, last } = .default,
};

pub const Select = struct {
    pos: u32,
    height: u16 = 0,
    with: ?With = null,
    body: Body,
    order_by: []const SortItem = &.{},
    limit: ?*const Expr = null,
    with_ties: bool = false,
    offset: ?*const Expr = null,
    locking: []const Locking = &.{},

    pub const Body = union(enum) {
        select: SelectCore,
        values: []const []const Expr,
        set_operation: SetOperation,
    };
};

pub const SetOperation = struct {
    kind: enum { @"union", intersect, except },
    all: bool,
    left: *const Select,
    right: *const Select,
};

pub const SelectCore = struct {
    distinct: union(enum) { none, all, on: []const Expr } = .none,
    targets: []const Target = &.{},
    /// `SELECT ... INTO table`
    into: ?Into = null,
    from: []const FromItem = &.{},
    where: ?*const Expr = null,
    group_distinct: bool = false,
    group_by: []const GroupItem = &.{},
    having: ?*const Expr = null,
    windows: []const NamedWindow = &.{},
};

pub const Into = struct { name: Name, persistence: Persistence };
pub const Target = struct { expr: Expr, alias: ?[]const u8 = null };
pub const NamedWindow = struct { pos: u32, name: []const u8, window: Window };

pub const GroupItem = union(enum) {
    expr: Expr,
    /// `()`
    empty,
    rollup: []const []const Expr,
    cube: []const []const Expr,
    sets: []const GroupItem,
    /// `(a, b)` as one member
    list: []const Expr,
};

pub const Locking = struct {
    pos: u32,
    strength: enum { update, no_key_update, share, key_share },
    of: []const Name = &.{},
    wait: WaitPolicy = .block,
};

pub const WaitPolicy = enum { block, skip_locked, nowait };

pub const With = struct { recursive: bool, tables: []const CommonTable };

pub const CommonTable = struct {
    pos: u32,
    name: []const u8,
    columns: []const []const u8,
    materialized: ?bool,
    statement: *const Statement,
    search: ?struct { breadth: bool, columns: []const []const u8, into: []const u8 } = null,
    cycle: ?struct {
        columns: []const []const u8,
        mark: []const u8,
        value: ?*const Expr,
        default: ?*const Expr,
        path: []const u8,
    } = null,
};

pub const Alias = struct {
    name: []const u8,
    columns: []const []const u8 = &.{},
};

pub const FromItem = union(enum) {
    table: Table,
    query: struct { pos: u32, lateral: bool, select: *const Select, alias: ?Alias },
    function: FunctionTable,
    join: *const Join,

    pub const Table = struct {
        name: Name,
        only: bool = false,
        alias: ?Alias = null,
        sample: ?struct { method: Name, arguments: []const Expr, seed: ?*const Expr } = null,
    };

    pub const FunctionTable = struct {
        pos: u32,
        lateral: bool,
        /// More than one for `ROWS FROM (...)`.
        calls: []const Expr,
        ordinality: bool,
        alias: ?Alias,
        columns: []const ColumnDefinition,
    };
};

pub const Join = struct {
    pos: u32,
    height: u16 = 0,
    kind: enum { cross, inner, left, right, full },
    left: FromItem,
    right: FromItem,
    condition: union(enum) {
        none,
        natural,
        on: Expr,
        using: struct { columns: []const []const u8, alias: ?[]const u8 },
    },
    alias: ?Alias = null,
};

pub const Assignment = struct {
    pos: u32,
    /// Several for `(a, b) = ...`.
    targets: []const ColumnTarget,
    value: Expr,
    /// The value is a row or query that gives one value for each target.
    is_row: bool,
};

/// `a`, `a[1]`, or `a.field`
pub const ColumnTarget = struct {
    pos: u32,
    name: []const u8,
    path: []const PathStep = &.{},

    pub const PathStep = union(enum) {
        field: []const u8,
        subscript: struct { lower: ?*const Expr, upper: ?*const Expr, is_slice: bool },
    };
};

pub const Insert = struct {
    with: ?With = null,
    table: Name,
    alias: ?[]const u8 = null,
    columns: []const ColumnTarget = &.{},
    overriding: enum { none, user, system } = .none,
    /// Null for DEFAULT VALUES.
    source: ?*const Select,
    on_conflict: ?OnConflict = null,
    returning: []const Target = &.{},
};

pub const OnConflict = struct {
    pos: u32,
    target: union(enum) {
        none,
        constraint: []const u8,
        index: struct { elements: []const IndexElement, where: ?*const Expr },
    },
    /// Null for DO NOTHING.
    update: ?struct { sets: []const Assignment, where: ?*const Expr },
};

pub const Update = struct {
    with: ?With = null,
    table: FromItem.Table,
    sets: []const Assignment,
    from: []const FromItem = &.{},
    where: ?*const Expr = null,
    returning: []const Target = &.{},
};

pub const Delete = struct {
    with: ?With = null,
    table: FromItem.Table,
    using: []const FromItem = &.{},
    where: ?*const Expr = null,
    returning: []const Target = &.{},
};

pub const Merge = struct {
    with: ?With = null,
    table: FromItem.Table,
    source: FromItem,
    condition: Expr,
    whens: []const MergeWhen,
    returning: []const Target = &.{},
};

pub const MergeWhen = struct {
    pos: u32,
    match: enum { matched, not_matched_by_source, not_matched_by_target },
    condition: ?Expr,
    action: union(enum) {
        nothing,
        delete,
        update: []const Assignment,
        insert: struct {
            columns: []const ColumnTarget,
            overriding: @FieldType(Insert, "overriding"),
            /// Null for DEFAULT VALUES.
            values: ?[]const Expr,
        },
    },
};

pub const Persistence = enum { permanent, temporary, unlogged };
pub const Behavior = enum { restrict, cascade };

/// `name = value` in WITH (...) and similar lists.
pub const Option = struct { pos: u32, name: []const u8, value: ?[]const u8 };

pub const ColumnDefinition = struct {
    pos: u32,
    name: []const u8,
    /// Null in `CREATE TABLE t PARTITION OF` and typed tables.
    type: ?TypeName,
    collation: ?Name = null,
    constraints: []const Constraint = &.{},
};

pub const Constraint = struct {
    pos: u32,
    name: ?[]const u8 = null,
    kind: Kind,
    deferrable: bool = false,
    initially_deferred: bool = false,
    not_valid: bool = false,
    no_inherit: bool = false,

    pub const Kind = union(enum) {
        null,
        not_null: ?[]const u8,
        default: Expr,
        check: Expr,
        generated: struct { expr: Expr, stored: bool },
        identity: struct { always: bool, options: []const SequenceOption },
        /// The columns are empty in a column constraint.
        unique: Key,
        primary_key: Key,
        foreign_key: ForeignKey,
        exclusion: struct { method: []const u8, elements: []const Exclusion, where: ?Expr },
    };

    pub const Key = struct {
        columns: []const []const u8 = &.{},
        include: []const []const u8 = &.{},
        nulls_not_distinct: bool = false,
        /// `USING INDEX name`
        index: ?[]const u8 = null,
    };

    pub const Exclusion = struct { element: IndexElement, operator: Operator };

    pub const ForeignKey = struct {
        columns: []const []const u8,
        table: Name,
        table_columns: []const []const u8,
        match: enum { simple, full, partial } = .simple,
        on_delete: Action = .{},
        on_update: Action = .{},

        pub const Action = struct {
            kind: enum { no_action, restrict, cascade, set_null, set_default } = .no_action,
            columns: []const []const u8 = &.{},
        };
    };
};

pub const SequenceOption = union(enum) {
    type: TypeName,
    increment: []const u8,
    min_value: ?[]const u8,
    max_value: ?[]const u8,
    start: []const u8,
    restart: ?[]const u8,
    cache: []const u8,
    cycle: bool,
    /// Null for OWNED BY NONE.
    owned_by: ?Name,
};

pub const CreateTable = struct {
    name: Name,
    if_not_exists: bool = false,
    persistence: Persistence = .permanent,
    columns: []const ColumnDefinition = &.{},
    constraints: []const Constraint = &.{},
    likes: []const Like = &.{},
    inherits: []const Name = &.{},
    partition_of: ?struct { parent: Name, bound: PartitionBound } = null,
    partition_by: ?PartitionBy = null,
    options: []const Option = &.{},
    on_commit: enum { preserve, delete, drop } = .preserve,

    pub const Like = struct { name: Name, including: []const []const u8, excluding: []const []const u8 };
};

pub const PartitionBy = struct { strategy: []const u8, elements: []const IndexElement };

pub const PartitionBound = union(enum) {
    default,
    in: []const Expr,
    /// MINVALUE and MAXVALUE are columns of that name.
    range: struct { from: []const Expr, to: []const Expr },
    hash: struct { modulus: u32, remainder: u32 },
};

pub const CreateTableAs = struct {
    name: Name,
    if_not_exists: bool = false,
    persistence: Persistence = .permanent,
    is_materialized_view: bool = false,
    columns: []const []const u8 = &.{},
    options: []const Option = &.{},
    query: *const Statement,
    with_data: bool = true,
};

pub const IndexElement = struct {
    expr: Expr,
    collation: ?Name = null,
    operator_class: ?Name = null,
    descending: bool = false,
    nulls: @FieldType(SortItem, "nulls") = .default,
};

pub const CreateIndex = struct {
    pos: u32,
    name: ?[]const u8,
    table: Name,
    only: bool = false,
    unique: bool = false,
    concurrently: bool = false,
    if_not_exists: bool = false,
    method: []const u8 = "btree",
    elements: []const IndexElement,
    include: []const []const u8 = &.{},
    nulls_not_distinct: bool = false,
    options: []const Option = &.{},
    where: ?Expr = null,
};

pub const CreateSchema = struct {
    /// Null for the name of the owner.
    name: ?[]const u8,
    owner: ?[]const u8 = null,
    if_not_exists: bool = false,
    elements: []const Statement = &.{},
};

pub const CreateView = struct {
    name: Name,
    or_replace: bool = false,
    persistence: Persistence = .permanent,
    recursive: bool = false,
    columns: []const []const u8 = &.{},
    options: []const Option = &.{},
    query: *const Select,
    /// The text of the query.
    source: []const u8,
    check_option: enum { none, local, cascaded } = .none,
};

pub const CreateSequence = struct {
    name: Name,
    if_not_exists: bool = false,
    persistence: Persistence = .permanent,
    options: []const SequenceOption = &.{},
};

pub const ObjectKind = enum {
    table,
    index,
    schema,
    view,
    materialized_view,
    sequence,
    type,
    domain,
    function,
    procedure,
    routine,
    trigger,
    policy,
    role,
    database,
    extension,
    publication,
    subscription,
    column,
    constraint,
};

pub const Drop = struct {
    kind: ObjectKind,
    objects: []const Object,
    if_exists: bool = false,
    concurrently: bool = false,
    behavior: Behavior = .restrict,

    pub const Object = struct {
        name: Name,
        /// For functions; null if not written.
        arguments: ?[]const TypeName = null,
        /// The table, for triggers and policies.
        on: ?Name = null,
    };
};

pub const AlterTable = struct {
    kind: ObjectKind,
    name: Name,
    if_exists: bool = false,
    only: bool = false,
    actions: []const Action,

    pub const Action = union(enum) {
        add_column: struct { column: ColumnDefinition, if_not_exists: bool },
        drop_column: struct { pos: u32, name: []const u8, if_exists: bool, behavior: Behavior },
        set_type: struct { pos: u32, column: []const u8, type: TypeName, collation: ?Name, using: ?Expr },
        /// Null drops the default.
        set_default: struct { pos: u32, column: []const u8, expr: ?Expr },
        set_not_null: struct { pos: u32, column: []const u8, value: bool },
        drop_expression: struct { pos: u32, column: []const u8, if_exists: bool },
        add_identity: struct { pos: u32, column: []const u8, always: bool, options: []const SequenceOption },
        drop_identity: struct { pos: u32, column: []const u8, if_exists: bool },
        set_statistics: struct { pos: u32, column: []const u8, target: i32 },
        set_storage: struct { pos: u32, column: []const u8, storage: []const u8 },
        add_constraint: Constraint,
        validate_constraint: []const u8,
        drop_constraint: struct { pos: u32, name: []const u8, if_exists: bool, behavior: Behavior },
        rename_column: struct { pos: u32, from: []const u8, to: []const u8 },
        rename_constraint: struct { pos: u32, from: []const u8, to: []const u8 },
        rename: []const u8,
        set_schema: []const u8,
        set_owner: []const u8,
        set_options: []const Option,
        reset_options: []const Option,
        set_logged: bool,
        /// Trigger name, or `all` or `user`.
        enable_trigger: struct { name: []const u8, enable: bool },
        row_security: enum { enable, disable, force, no_force },
        replica_identity: struct { kind: enum { default, full, nothing, index }, index: ?[]const u8 },
        attach_partition: struct { name: Name, bound: PartitionBound },
        detach_partition: struct { name: Name, concurrently: bool },
        inherit: Name,
        no_inherit: Name,
    };
};

/// A table with ONLY for itself without the tables that inherit from it.
pub const TableTarget = struct { name: Name, only: bool };

pub const Truncate = struct {
    tables: []const TableTarget,
    restart_identity: bool = false,
    behavior: Behavior = .restrict,
};

pub const IsolationLevel = enum { read_uncommitted, read_committed, repeatable_read, serializable };

pub const TransactionModes = struct {
    isolation: ?IsolationLevel = null,
    read_only: ?bool = null,
    deferrable: ?bool = null,
};

pub const Transaction = union(enum) {
    begin: TransactionModes,
    commit: struct { chain: bool },
    rollback: struct { chain: bool },
    savepoint: []const u8,
    release: []const u8,
    rollback_to: []const u8,
    prepare: []const u8,
    commit_prepared: []const u8,
    rollback_prepared: []const u8,
};

pub const Set = struct {
    pos: u32,
    scope: enum { session, local } = .session,
    name: []const u8,
    /// Null for DEFAULT.
    values: ?[]const []const u8,
};

pub const Explain = struct {
    options: []const Option,
    statement: *const Statement,
};

pub const Copy = struct {
    source: union(enum) {
        table: struct { name: Name, columns: []const []const u8 },
        query: *const Statement,
    },
    from: bool,
    /// Null for STDIN and STDOUT.
    file: ?[]const u8,
    options: []const CopyOption,
    where: ?*const Expr = null,

    pub const CopyOption = struct { pos: u32, name: []const u8, value: ?[]const u8 = null, columns: []const []const u8 = &.{} };
};

pub const Vacuum = struct {
    analyze_only: bool,
    options: []const Option,
    tables: []const struct { name: Name, columns: []const []const u8 },
};

pub const LockTable = struct {
    tables: []const TableTarget,
    mode: []const u8,
    nowait: bool,
};

pub const Prepare = struct { name: []const u8, types: []const TypeName, statement: *const Statement, source: []const u8 };
pub const Execute = struct { name: []const u8, arguments: []const Expr };

pub const DeclareCursor = struct {
    name: []const u8,
    binary: bool = false,
    insensitive: bool = false,
    scroll: ?bool = null,
    with_hold: bool = false,
    query: *const Select,
};

pub const Fetch = struct {
    cursor: []const u8,
    move: bool,
    direction: union(enum) {
        /// Negative for BACKWARD.
        relative_count: i64,
        all_forward,
        all_backward,
        first,
        last,
        absolute: i64,
        relative: i64,
    },
};

pub const Statement = struct {
    pos: u32,
    end: u32,
    kind: Kind,

    pub const Kind = union(enum) {
        select: *const Select,
        insert: *const Insert,
        update: *const Update,
        delete: *const Delete,
        merge: *const Merge,
        create_table: *const CreateTable,
        create_table_as: *const CreateTableAs,
        create_index: *const CreateIndex,
        create_schema: *const CreateSchema,
        create_view: *const CreateView,
        create_sequence: *const CreateSequence,
        alter_sequence: struct { name: Name, if_exists: bool, options: []const SequenceOption },
        refresh_view: struct { name: Name, concurrently: bool, with_data: bool },
        drop: *const Drop,
        alter_table: *const AlterTable,
        truncate: *const Truncate,
        comment: struct { kind: ObjectKind, name: Name, text: ?[]const u8 },
        transaction: Transaction,
        set: Set,
        set_transaction: struct { session: bool, modes: TransactionModes },
        set_constraints: struct { names: []const Name, deferred: bool },
        show: []const u8,
        reset: []const u8,
        explain: Explain,
        copy: *const Copy,
        vacuum: *const Vacuum,
        lock: LockTable,
        checkpoint,
        discard: enum { all, plans, sequences, temp },
        prepare: Prepare,
        execute: Execute,
        /// Null for ALL.
        deallocate: ?[]const u8,
        declare_cursor: *const DeclareCursor,
        fetch: Fetch,
        /// Null for ALL.
        close_cursor: ?[]const u8,
    };
};

/// Whether two trees are the same but for positions and derived fields.
pub fn eql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.fields) |field| {
                const is_derived = comptime std.mem.eql(u8, field.name, "pos") or std.mem.eql(u8, field.name, "end") and field.type == u32 or
                    std.mem.eql(u8, field.name, "height") or std.mem.eql(u8, field.name, "source") and field.type == []const u8;
                if (!is_derived and !eql(@field(a, field.name), @field(b, field.name))) return false;
            }
            return true;
        },
        .@"union" => |info| {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            inline for (info.fields) |field| {
                if (a == @field(info.tag_type.?, field.name)) return eql(@field(a, field.name), @field(b, field.name));
            }
            unreachable;
        },
        .optional => return if (a) |x| (if (b) |y| eql(x, y) else false) else b == null,
        .pointer => |info| switch (info.size) {
            .one => return eql(a.*, b.*),
            .slice => {
                if (info.child == u8) return std.mem.eql(u8, a, b);
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (!eql(x, y)) return false;
                return true;
            },
            else => comptime unreachable,
        },
        .void => return true,
        else => return a == b,
    }
}

/// The greatest height of an expression, query, or join below `value`.
pub fn heightBelow(value: anytype) u16 {
    const T = @TypeOf(value);
    if (T == Expr or T == Select or T == Join) return value.height;
    var height: u16 = 0;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.fields) |field| {
            height = @max(height, heightBelow(@field(value, field.name)));
        },
        .@"union" => switch (value) {
            inline else => |payload| height = heightBelow(payload),
        },
        .optional => if (value) |v| return heightBelow(v),
        .pointer => |info| switch (info.size) {
            .one => return heightBelow(value.*),
            .slice => if (info.child != u8) {
                for (value) |item| height = @max(height, heightBelow(item));
            },
            else => comptime unreachable,
        },
        else => {},
    }
    return height;
}
