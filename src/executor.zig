//! Runs plans. Each part of a plan gives its rows one at a time when the part above asks for them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Accumulator = @import("aggregates.zig").Accumulator;
const bound = @import("bound.zig");
const Plan = bound.Plan;
const catalog = @import("catalog.zig");
const Evaluator = @import("eval.zig").Evaluator;
const conflicts = @import("row_conflicts.zig");
const heap = @import("heap.zig");
const max_item_len = @import("page.zig").max_item_len;
const rows = @import("rows.zig");
const SqlError = @import("diag.zig").Error;
const storageOf = @import("binder.zig").storageOf;
const tuple = @import("tuple.zig");
const TupleId = tuple.TupleId;
const value = @import("value.zig");
const Value = value.Value;

/// The only row that a scan gives, in place of those of the snapshot.
pub const Replacement = struct { table: u32, id: TupleId, bytes: []const u8 };

/// A running plan. Must not move after `init`.
pub const Executor = struct {
    rt: *value.Runtime,
    /// Holds the nodes and what they collect.
    arena: ArenaAllocator,
    root: *Node,
    /// To look again at rows that have changed meanwhile.
    replacements: []const Replacement = &.{},
    steps: u32 = 0,

    /// `plan` and `rt` outlive the executor. `gpa` is where the memory limit of a query applies.
    pub fn init(x: *Executor, gpa: Allocator, rt: *value.Runtime, plan: *const Plan) SqlError!void {
        x.* = .{ .rt = rt, .arena = .init(gpa), .root = undefined };
        errdefer x.arena.deinit();
        x.root = x.node(plan) catch return rt.diag.outOfMemory();
    }

    pub fn deinit(x: *Executor) void {
        x.root.deinit();
        x.arena.deinit();
        x.* = undefined;
    }

    /// The row is valid until the next call.
    pub fn next(x: *Executor) SqlError!?[]const Value {
        return x.root.next();
    }

    fn node(x: *Executor, plan: *const Plan) Allocator.Error!*Node {
        const arena = x.arena.allocator();
        const n = try arena.create(Node);
        n.* = .{
            .x = x,
            .plan = plan,
            .row_arena = .init(x.arena.child_allocator),
            .inputs = .{ null, null },
            .row = undefined,
            .state = .start,
        };
        switch (plan.node) {
            .values, .scan => {},
            .join => |join| n.inputs = .{ try x.node(join.left), try x.node(join.right) },
            inline else => |of| n.inputs[0] = try x.node(of.input),
        }
        n.row = switch (plan.node) {
            .values, .scan, .join, .project, .aggregate => try arena.alloc(Value, plan.width),
            .filter, .distinct, .sort, .limit, .lock => &.{},
        };
        return n;
    }

    /// Called at every step of what may take long.
    fn step(x: *Executor) SqlError!void {
        x.steps +%= 1;
        if (x.steps % 256 == 0) try x.rt.interrupt.check(x.rt.diag);
    }
};

const Node = struct {
    x: *Executor,
    plan: *const Plan,
    /// For values of the current row. Uses the allocator behind `Executor.arena`, which would not
    /// take memory back.
    row_arena: ArenaAllocator,
    inputs: [2]?*Node,
    /// The current row, if the node makes its own.
    row: []Value,
    state: State,

    const State = union(enum) {
        /// Nothing was asked for yet.
        start,
        values: usize,
        scan: *Scan,
        join: struct { right: []const []const Value, next: usize },
        groups: struct { all: []const *Group, next: usize },
        distinct: rows.Set,
        sorted: struct { all: []const []const Value, next: usize },
        limit: ?u64,
        end,
    };

    const Scan = struct {
        rows: union(enum) {
            stored: heap.Scan,
            /// Null once it was given.
            replaced: ?heap.Scan.Row,
        },
        attributes: []const tuple.Attribute,
        storages: []const value.Storage,
    };

    const Group = struct { keys: []const Value, accumulators: []Accumulator };

    fn deinit(n: *Node) void {
        for (n.inputs) |input| if (input) |i| i.deinit();
        n.row_arena.deinit();
    }

    /// The row is valid until the next call.
    fn next(n: *Node) SqlError!?[]const Value {
        const outer = n.x.rt.arena;
        n.x.rt.arena = n.row_arena.allocator();
        defer n.x.rt.arena = outer;
        n.startRow();
        return switch (n.plan.node) {
            .values => |lists| n.nextValues(lists),
            .scan => |scan| n.nextScanned(scan),
            .join => |join| n.nextJoined(join.condition),
            .filter => |filter| n.nextFiltered(filter.condition),
            .project => |project| n.nextProjected(project.exprs),
            .aggregate => |*group_by| n.nextGroup(group_by),
            .distinct => |distinct| n.nextDistinct(distinct.types),
            .sort => |sort| n.nextSorted(sort.keys),
            .limit => |limit| n.nextLimited(limit.limit, limit.offset),
            .lock => |locking| n.nextLocked(locking.input, locking.tables),
        };
    }

    /// Frees the values of the previous row.
    fn startRow(n: *Node) void {
        _ = n.row_arena.reset(.{ .retain_with_limit = 64 * 1024 });
    }

    fn compute(n: *Node, exprs: []const bound.Expr, input: []const Value) SqlError![]const Value {
        var evaluator: Evaluator = .{ .rt = n.x.rt, .row = input };
        for (exprs, n.row) |*expr, *result| result.* = try evaluator.eval(expr);
        return n.row;
    }

    fn holds(n: *Node, condition: *const bound.Expr, input: []const Value) SqlError!bool {
        var evaluator: Evaluator = .{ .rt = n.x.rt, .row = input };
        return evaluator.holds(condition);
    }

    fn nextValues(n: *Node, lists: []const []const bound.Expr) SqlError!?[]const Value {
        if (n.state == .start) n.state = .{ .values = 0 };
        const index = n.state.values;
        if (index == lists.len) return null;
        n.state.values += 1;
        try n.x.step();
        return try n.compute(lists[index], &.{});
    }

    fn nextScanned(n: *Node, plan: Plan.Scan) SqlError!?[]const Value {
        const diag = n.x.rt.diag;
        if (n.state == .start) n.state = .{ .scan = try n.startScan(plan) };
        const s = n.state.scan;
        try n.x.step();
        const item = switch (s.rows) {
            .stored => |*stored| (stored.next() catch |err| return catalog.storageFailure(diag, err)) orelse return null,
            .replaced => |*replaced| item: {
                defer replaced.* = null;
                break :item replaced.* orelse return null;
            },
        };
        var reader = tuple.Reader.init(item.bytes) catch |err| return catalog.storageFailure(diag, err);
        for (s.attributes, s.storages, n.row[0..s.storages.len]) |attribute, storage, *result| {
            result.* = storage.decode(reader.next(attribute) catch |err| return catalog.storageFailure(diag, err));
        }
        if (plan.has_id) n.row[s.storages.len] = .{ .int = item.id.toInt() };
        return n.row;
    }

    fn startScan(n: *Node, plan: Plan.Scan) SqlError!*Scan {
        const diag = n.x.rt.diag;
        const arena = n.x.arena.allocator();
        const s = arena.create(Scan) catch return diag.outOfMemory();
        const layout = Layout.of(arena, n.x.rt.catalog, plan.relation) catch return diag.outOfMemory();
        s.* = .{
            .rows = for (n.x.replacements) |r| {
                if (r.table == plan.table and plan.has_id) break .{ .replaced = .{ .id = r.id, .bytes = r.bytes } };
            } else .{ .stored = plan.relation.heap.scan(&n.x.rt.catalog.tx.snapshot) catch |err|
                return catalog.storageFailure(diag, err) },
            .attributes = layout.attributes,
            .storages = layout.storages,
        };
        return s;
    }

    /// Every row of the left side is compared with all rows of the right side, which are kept in
    /// memory.
    fn nextJoined(n: *Node, condition: ?*const bound.Expr) SqlError!?[]const Value {
        const left = n.inputs[0].?;
        const left_width = left.plan.width;
        if (n.state == .start) {
            const right = try n.collect(n.inputs[1].?);
            n.state = .{ .join = .{ .right = right, .next = right.len } };
        }
        if (n.state == .end) return null;
        const s = &n.state.join;
        if (s.right.len == 0) return null;
        while (true) {
            if (s.next == s.right.len) {
                const row = try left.next() orelse {
                    n.state = .end;
                    return null;
                };
                @memcpy(n.row[0..left_width], row);
                s.next = 0;
            }
            @memcpy(n.row[left_width..], s.right[s.next]);
            s.next += 1;
            try n.x.step();
            n.startRow();
            if (condition == null or try n.holds(condition.?, n.row)) return n.row;
        }
    }

    fn nextFiltered(n: *Node, condition: *const bound.Expr) SqlError!?[]const Value {
        while (try n.inputs[0].?.next()) |row| {
            n.startRow();
            if (try n.holds(condition, row)) return row;
        }
        return null;
    }

    fn nextProjected(n: *Node, exprs: []const bound.Expr) SqlError!?[]const Value {
        const row = try n.inputs[0].?.next() orelse return null;
        return try n.compute(exprs, row);
    }

    fn nextGroup(n: *Node, group_by: *const bound.GroupBy) SqlError!?[]const Value {
        if (n.state == .start) n.state = .{ .groups = .{ .all = try n.group(group_by), .next = 0 } };
        const s = &n.state.groups;
        if (s.next == s.all.len) return null;
        const current = s.all[s.next];
        s.next += 1;
        const key_count = group_by.keys.len;
        @memcpy(n.row[0..key_count], current.keys);
        for (group_by.aggregates, current.accumulators, n.row[key_count..]) |*aggregate, *accumulator, *result| {
            result.* = try accumulator.result(n.x.rt, aggregate.kind);
        }
        return n.row;
    }

    /// The groups in the order of their first rows.
    fn group(n: *Node, group_by: *const bound.GroupBy) SqlError![]const *Group {
        const rt = n.x.rt;
        const arena = n.x.arena.allocator();
        var all: std.ArrayList(*Group) = .empty;
        var by_keys: rows.Map(*Group) = .{ .types = group_by.key_types };
        if (group_by.is_single) all.append(arena, try n.newGroup(group_by, &.{})) catch return rt.diag.outOfMemory();
        const keys = n.row[0..group_by.keys.len];
        while (try n.inputs[0].?.next()) |row| {
            n.startRow();
            var evaluator: Evaluator = .{ .rt = rt, .row = row };
            const current = if (group_by.is_single) all.items[0] else of_keys: {
                for (group_by.keys, keys) |*key, *result| result.* = try evaluator.eval(key);
                const entry, const is_known = by_keys.getOrPut(arena, keys) catch return rt.diag.outOfMemory();
                if (!is_known) {
                    entry.* = try n.newGroup(group_by, keys);
                    all.append(arena, entry.*) catch return rt.diag.outOfMemory();
                }
                break :of_keys entry.*;
            };
            for (group_by.aggregates, current.accumulators) |*aggregate, *accumulator| {
                if (aggregate.filter) |*filter| if (!try evaluator.holds(filter)) continue;
                const argument = if (aggregate.argument) |*argument| try evaluator.eval(argument) else .null;
                try accumulator.add(rt, arena, aggregate, argument);
            }
        }
        return all.items;
    }

    fn newGroup(n: *Node, group_by: *const bound.GroupBy, keys: []const Value) SqlError!*Group {
        const diag = n.x.rt.diag;
        const arena = n.x.arena.allocator();
        const new = arena.create(Group) catch return diag.outOfMemory();
        new.* = .{
            .keys = rows.copy(arena, keys) catch return diag.outOfMemory(),
            .accumulators = arena.alloc(Accumulator, group_by.aggregates.len) catch return diag.outOfMemory(),
        };
        for (group_by.aggregates, new.accumulators) |*aggregate, *accumulator| accumulator.* = .init(aggregate);
        return new;
    }

    fn nextDistinct(n: *Node, types: []const *const value.Type) SqlError!?[]const Value {
        if (n.state == .start) n.state = .{ .distinct = .init(types) };
        while (try n.inputs[0].?.next()) |row| {
            const is_new = n.state.distinct.add(n.x.arena.allocator(), row[0..types.len]) catch return n.x.rt.diag.outOfMemory();
            if (is_new) return row;
        }
        return null;
    }

    fn nextSorted(n: *Node, keys: []const bound.SortKey) SqlError!?[]const Value {
        if (n.state == .start) {
            const all = try n.collect(n.inputs[0].?);
            std.mem.sort([]const Value, all, keys, isBefore);
            n.state = .{ .sorted = .{ .all = all, .next = 0 } };
        }
        const s = &n.state.sorted;
        if (s.next == s.all.len) return null;
        s.next += 1;
        return s.all[s.next - 1];
    }

    fn isBefore(keys: []const bound.SortKey, a: []const Value, b: []const Value) bool {
        for (keys) |key| {
            const x = a[key.index];
            const y = b[key.index];
            if (x == .null or y == .null) {
                if (x == .null and y == .null) continue;
                return (x == .null) == key.nulls_first;
            }
            const order = key.compare(x, y);
            if (order != .eq) return (order == .lt) != key.is_descending;
        }
        return false;
    }

    fn nextLimited(n: *Node, limit: ?*const bound.Expr, offset: ?*const bound.Expr) SqlError!?[]const Value {
        const input = n.inputs[0].?;
        if (n.state == .start) {
            var skipped = try n.rowCount(offset, .invalid_row_count_in_result_offset_clause, "OFFSET") orelse 0;
            const count = try n.rowCount(limit, .invalid_row_count_in_limit_clause, "LIMIT");
            n.state = .{ .limit = count };
            if (count != 0) while (skipped > 0) : (skipped -= 1) {
                if (try input.next() == null) {
                    n.state = .end;
                    break;
                }
            };
        }
        if (n.state == .end) return null;
        if (n.state.limit) |*left| {
            if (left.* == 0) return null;
            left.* -= 1;
        }
        return input.next();
    }

    /// A row that another transaction changed is computed again from its newest version, and is
    /// left out if it does not fit any more.
    fn nextLocked(n: *Node, input: *const Plan, tables: []const bound.LockedTable) SqlError!?[]const Value {
        const rt = n.x.rt;
        next: while (try n.inputs[0].?.next()) |row| {
            n.startRow();
            const replacements = try rt.alloc(Replacement, tables.len);
            var has_changed = false;
            for (tables, replacements) |table, *replacement| {
                const id: TupleId = .fromInt(row[table.index].int);
                const locked = try conflicts.lock(rt, table.relation, id, table.mode, table.wait) orelse continue :next;
                replacement.* = .{ .table = table.table, .id = locked, .bytes = &.{} };
                if (!std.meta.eql(id, locked)) has_changed = true;
            }
            if (!has_changed) return row;

            for (tables, replacements) |table, *replacement| {
                const copy = rt.arena.create([max_item_len]u8) catch return rt.diag.outOfMemory();
                replacement.bytes = try conflicts.fetch(rt, table.relation, replacement.id, copy);
            }
            var again: Executor = undefined;
            try again.init(n.x.arena.child_allocator, rt, input);
            defer again.deinit();
            again.replacements = replacements;
            const new = try again.next() orelse continue;
            return rows.copy(rt.arena, new) catch rt.diag.outOfMemory();
        }
        return null;
    }

    fn rowCount(n: *Node, expr: ?*const bound.Expr, comptime state: @import("diag.zig").SqlState, comptime name: []const u8) SqlError!?u64 {
        var evaluator: Evaluator = .{ .rt = n.x.rt };
        const count = try evaluator.eval(expr orelse return null);
        if (count == .null) return null;
        if (count.int < 0) return n.x.rt.diag.fail(state, name ++ " must not be negative", .{});
        return @intCast(count.int);
    }

    /// All rows of an input, in memory.
    fn collect(n: *Node, input: *Node) SqlError![][]const Value {
        const arena = n.x.arena.allocator();
        var all: std.ArrayList([]const Value) = .empty;
        while (try input.next()) |row| {
            const kept = rows.copy(arena, row) catch return n.x.rt.diag.outOfMemory();
            all.append(arena, kept) catch return n.x.rt.diag.outOfMemory();
        }
        return all.items;
    }
};

/// How the columns of a table are stored.
pub const Layout = struct {
    attributes: []const tuple.Attribute,
    storages: []const value.Storage,

    pub fn of(arena: Allocator, c: *const catalog.Catalog, relation: *const catalog.Relation) Allocator.Error!Layout {
        const attributes = try arena.alloc(tuple.Attribute, relation.columns.len);
        const storages = try arena.alloc(value.Storage, relation.columns.len);
        for (relation.columns, attributes, storages) |column, *attribute, *storage| {
            storage.* = storageOf(c, column.atttypid);
            attribute.* = .{ .len = storage.len() };
        }
        return .{ .attributes = attributes, .storages = storages };
    }
};
