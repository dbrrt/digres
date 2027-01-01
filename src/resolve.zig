//! Which operator, function or cast an expression means, by PostgreSQL's rules. Works with types
//! only; `unknown` is the type of string constants and NULL before their type is decided.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtins = @import("builtins.zig");
const Catalog = @import("catalog.zig").Catalog;
const Oid = @import("catalog.zig").Oid;

pub const max_arguments = 100;

/// Type identifiers that the code refers to.
pub const types = struct {
    pub const boolean: Oid = 16;
    pub const bytea: Oid = 17;
    pub const char: Oid = 18;
    pub const name: Oid = 19;
    pub const int8: Oid = 20;
    pub const int2: Oid = 21;
    pub const int4: Oid = 23;
    pub const text: Oid = 25;
    pub const oid: Oid = 26;
    pub const xid: Oid = 28;
    pub const json: Oid = 114;
    pub const float4: Oid = 700;
    pub const float8: Oid = 701;
    pub const unknown: Oid = 705;
    pub const bpchar: Oid = 1042;
    pub const varchar: Oid = 1043;
    pub const date: Oid = 1082;
    pub const time: Oid = 1083;
    pub const timestamp: Oid = 1114;
    pub const timestamptz: Oid = 1184;
    pub const interval: Oid = 1186;
    pub const timetz: Oid = 1266;
    pub const bit: Oid = 1560;
    pub const numeric: Oid = 1700;
    pub const record: Oid = 2249;
    pub const any: Oid = 2276;
    pub const any_array: Oid = 2277;
    pub const void_type: Oid = 2278;
    pub const any_element: Oid = 2283;
    pub const record_array: Oid = 2287;
    pub const any_non_array: Oid = 2776;
    pub const any_enum: Oid = 3500;
    pub const any_range: Oid = 3831;
    pub const any_multirange: Oid = 4537;
    pub const any_compatible: Oid = 5077;
    pub const any_compatible_array: Oid = 5078;
    pub const any_compatible_non_array: Oid = 5079;
    pub const any_compatible_range: Oid = 5080;
    pub const any_compatible_multirange: Oid = 4538;
    pub const int2vector: Oid = 22;
    pub const oidvector: Oid = 30;
};

/// Who asks for a conversion. Each includes what the ones before it allow.
pub const Context = enum { implicit, assignment, explicit };

pub const Conversion = union(enum) {
    none,
    /// The same bytes mean the same value in both types.
    relabel,
    function: *const builtins.Function,
    /// The value is written as text, which is read as the other type.
    text,
    /// Each element of the array is converted.
    array,
};

pub const Failure = error{ NotFound, Ambiguous };

pub fn isPolymorphic(oid: Oid) bool {
    return switch (oid) {
        types.any_element, types.any_array, types.any_non_array, types.any_enum, types.any_range, types.any_multirange => true,
        else => isCompatible(oid),
    };
}

/// The polymorphic types that take arguments of different types if they have a common one.
fn isCompatible(oid: Oid) bool {
    return switch (oid) {
        types.any_compatible, types.any_compatible_array, types.any_compatible_non_array => true,
        types.any_compatible_range, types.any_compatible_multirange => true,
        else => false,
    };
}

pub fn functionByOid(oid: Oid) ?*const builtins.Function {
    const index = std.sort.binarySearch(builtins.Function, &builtins.functions, oid, struct {
        fn order(wanted: Oid, f: builtins.Function) std.math.Order {
            return std.math.order(wanted, f.oid);
        }
    }.order) orelse return null;
    return &builtins.functions[index];
}

/// Places in `functions` of all functions with a name.
pub fn functionsNamed(name: []const u8) []const u16 {
    const range = std.sort.equalRange(u16, &builtins.functions_by_name, name, struct {
        fn order(wanted: []const u8, index: u16) std.math.Order {
            return std.mem.order(u8, wanted, builtins.functions[index].name);
        }
    }.order);
    return builtins.functions_by_name[range[0]..range[1]];
}

pub fn functionExists(name: []const u8) bool {
    return functionsNamed(name).len > 0;
}

pub const Resolver = struct {
    catalog: *const Catalog,
    arena: Allocator,

    const Category = struct { code: u8, is_preferred: bool };

    fn category(r: Resolver, oid: Oid) Category {
        const t = r.catalog.typeOf(oid) orelse return .{ .code = 'X', .is_preferred = false };
        return .{ .code = t.typcategory, .is_preferred = t.typispreferred };
    }

    /// The element type of a real array, or 0.
    pub fn elementType(r: Resolver, oid: Oid) Oid {
        const t = r.catalog.typeOf(oid) orelse return 0;
        return if (t.typcategory == 'A' and t.typlen == -1) t.typelem else 0;
    }

    pub fn arrayType(r: Resolver, oid: Oid) Oid {
        return (r.catalog.typeOf(oid) orelse return 0).typarray;
    }

    fn isComposite(r: Resolver, oid: Oid) bool {
        return (r.catalog.typeOf(oid) orelse return false).typtype == 'c';
    }

    // Conversions

    pub fn conversion(r: Resolver, source: Oid, target: Oid, context: Context) Conversion {
        if (source == target) return .relabel;
        for (&builtins.casts) |cast| if (cast.source == source and cast.target == target) {
            const needed: Context = switch (cast.context) {
                .implicit => .implicit,
                .assignment => .assignment,
                .explicit => .explicit,
            };
            if (@intFromEnum(context) < @intFromEnum(needed)) return .none;
            return switch (cast.method) {
                .function => .{ .function = functionByOid(cast.function).? },
                .binary => .relabel,
                .text => .text,
            };
        };
        const source_element = r.elementType(source);
        // These would attract what should become a real array.
        const is_vector = target == types.int2vector or target == types.oidvector;
        const target_element = r.elementType(target);
        if (source_element != 0 and target_element != 0 and !is_vector) {
            return switch (r.conversion(source_element, target_element, context)) {
                .none => .none,
                .relabel => .relabel,
                else => .array,
            };
        }
        if (source == types.record and r.isComposite(target) or r.isComposite(source) and target == types.record) return .relabel;
        // Any type can become text, and text any type.
        if (context != .implicit and r.category(target).code == 'S') return .text;
        if (context == .explicit and r.category(source).code == 'S') return .text;
        return .none;
    }

    pub fn canConvert(r: Resolver, source: Oid, target: Oid, context: Context) bool {
        if (source == target or target == types.any or isPolymorphic(target) or source == types.unknown) return true;
        return r.conversion(source, target, context) != .none;
    }

    fn canConvertAll(r: Resolver, sources: []const Oid, targets: []const Oid) bool {
        for (sources, targets) |source, target| if (!r.canConvert(source, target, .implicit)) return false;
        return r.matchesPolymorphic(sources, targets);
    }

    /// The type that all these can become, or null if they are of different categories. Conversion
    /// to it may still be impossible.
    pub fn commonType(r: Resolver, oids: []const Oid) ?Oid {
        var best = oids[0];
        for (oids[1..]) |next| {
            if (next == types.unknown or next == best) continue;
            if (best == types.unknown) {
                best = next;
                continue;
            }
            const best_category = r.category(best);
            if (best_category.code != r.category(next).code) return null;
            if (!best_category.is_preferred and r.canConvert(best, next, .implicit) and !r.canConvert(next, best, .implicit)) best = next;
        }
        return if (best == types.unknown) types.text else best;
    }

    // Polymorphic functions

    /// Whether the arguments for polymorphic parameters agree with each other.
    fn matchesPolymorphic(r: Resolver, actual: []const Oid, declared: []const Oid) bool {
        var element: Oid = 0;
        var array: Oid = 0;
        var is_non_array = false;
        var is_enum = false;
        for (actual, declared) |a, d| {
            if (a == types.unknown) continue;
            switch (d) {
                types.any_element, types.any_non_array, types.any_enum => {
                    if (element != 0 and element != a) return false;
                    element = a;
                    is_non_array = is_non_array or d == types.any_non_array;
                    is_enum = is_enum or d == types.any_enum;
                },
                types.any_array => {
                    if (array != 0 and array != a) return false;
                    array = a;
                },
                // There are no ranges yet.
                types.any_range, types.any_multirange, types.any_compatible_range, types.any_compatible_multirange => return false,
                types.any_compatible_array => if (r.elementType(a) == 0) return false,
                types.any_compatible_non_array => if (r.elementType(a) != 0) return false,
                else => {},
            }
        }
        if (array != 0 and array != types.any_array) {
            const of_array = r.elementType(array);
            if (of_array == 0 or element != 0 and element != of_array) return false;
            element = of_array;
        }
        if (is_non_array and r.elementType(element) != 0) return false;
        if (is_enum and (r.catalog.typeOf(element) orelse return true).typtype != 'e') return false;
        for (declared) |d| if (isCompatible(d)) return r.commonCompatible(actual, declared) != null;
        return true;
    }

    /// The type that `anycompatible` stands for: 0 if only unknown values were given.
    fn commonCompatible(r: Resolver, actual: []const Oid, declared: []const Oid) ?Oid {
        var oids: [max_arguments]Oid = undefined;
        var count: usize = 0;
        for (actual, declared) |a, d| {
            if (!isCompatible(d) or a == types.unknown) continue;
            oids[count] = if (d == types.any_compatible_array) r.elementType(a) else a;
            count += 1;
        }
        if (count == 0) return 0;
        const common = r.commonType(oids[0..count]) orelse return null;
        for (oids[0..count]) |oid| if (!r.canConvert(oid, common, .implicit)) return null;
        return common;
    }

    pub const InstantiateError = error{
        /// All arguments are unknown, so there is nothing to go by.
        Undetermined,
        NoArrayType,
    };

    /// Replaces polymorphic types in `declared` by real ones, and returns the real result type.
    pub fn instantiate(r: Resolver, actual: []const Oid, declared: []Oid, result: Oid) InstantiateError!Oid {
        var element: Oid = 0;
        var has_polymorphic = false;
        var has_compatible = false;
        for (actual, declared) |a, d| {
            if (!isPolymorphic(d)) continue;
            if (isCompatible(d)) {
                has_compatible = true;
                continue;
            }
            has_polymorphic = true;
            if (a != types.unknown) element = if (d == types.any_array) r.elementType(a) else a;
        }
        if (has_polymorphic and element == 0) return error.Undetermined;
        const compatible = if (has_compatible) r.commonCompatible(actual, declared) orelse return error.Undetermined else 0;
        // Without a better idea these become text.
        const common = if (compatible == 0) types.text else compatible;
        for (declared) |*d| d.* = try r.realType(d.*, element, common);
        return r.realType(result, element, common);
    }

    fn realType(r: Resolver, oid: Oid, element: Oid, common: Oid) InstantiateError!Oid {
        const real = switch (oid) {
            types.any_element, types.any_non_array, types.any_enum => element,
            types.any_array => r.arrayType(element),
            types.any_compatible, types.any_compatible_non_array => common,
            types.any_compatible_array => r.arrayType(common),
            else => oid,
        };
        return if (real == 0) error.NoArrayType else real;
    }

    // Overloads

    const Candidate = struct {
        /// The parameter for each argument.
        declared: []const Oid,
        item: union { operator: *const builtins.Operator, function: *const builtins.Function },
        /// Arguments from here on are collected in an array.
        variadic_from: ?usize = null,
    };

    /// Chooses among candidates that all accept the arguments.
    fn select(r: Resolver, arguments: []const Oid, all: []const Candidate) Allocator.Error!?Candidate {
        if (all.len == 1) return all[0];
        var candidates = try r.arena.dupe(Candidate, all);

        // Those with the most exact matches, then those with the most preferred types.
        for ([_]bool{ false, true }) |count_preferred| {
            var best: usize = 0;
            var kept: usize = 0;
            for (candidates) |candidate| {
                var matches: usize = 0;
                for (arguments, candidate.declared) |argument, declared| {
                    if (argument == types.unknown) continue;
                    if (argument == declared) {
                        matches += 1;
                    } else if (count_preferred) {
                        const c = r.category(declared);
                        if (c.is_preferred and c.code == r.category(argument).code) matches += 1;
                    }
                }
                if (matches > best or kept == 0) {
                    best = matches;
                    kept = 0;
                } else if (matches < best) continue;
                candidates[kept] = candidate;
                kept += 1;
            }
            candidates = candidates[0..kept];
            if (kept == 1) return candidates[0];
        }

        // Then the type category that all candidates want for the unknown arguments.
        const unknown_count = std.mem.count(Oid, arguments, &.{types.unknown});
        if (unknown_count == 0) return null;
        var wanted: [max_arguments]Category = undefined;
        const is_resolved = for (arguments, 0..) |argument, i| {
            if (argument != types.unknown) continue;
            var has_conflict = false;
            wanted[i] = r.category(candidates[0].declared[i]);
            for (candidates[1..]) |candidate| {
                const c = r.category(candidate.declared[i]);
                if (c.code == wanted[i].code) {
                    wanted[i].is_preferred = wanted[i].is_preferred or c.is_preferred;
                } else if (c.code == 'S') {
                    wanted[i] = c;
                } else has_conflict = true;
            }
            if (has_conflict and wanted[i].code != 'S') break false;
        } else true;
        if (is_resolved) {
            var fitting: std.ArrayList(Candidate) = .empty;
            for (candidates) |candidate| {
                const fits = for (arguments, candidate.declared, 0..) |argument, declared, i| {
                    if (argument != types.unknown) continue;
                    const c = r.category(declared);
                    if (c.code != wanted[i].code or wanted[i].is_preferred and !c.is_preferred) break false;
                } else true;
                if (fits) try fitting.append(r.arena, candidate);
            }
            if (fitting.items.len == 1) return fitting.items[0];
            if (fitting.items.len > 0) candidates = fitting.items;
        }

        // Last, the unknown arguments may be of the same type as the known ones.
        if (unknown_count == arguments.len) return null;
        var known: Oid = types.unknown;
        for (arguments) |argument| {
            if (argument == types.unknown) continue;
            if (known != types.unknown and known != argument) return null;
            known = argument;
        }
        const assumed = try r.arena.alloc(Oid, arguments.len);
        @memset(assumed, known);
        var only: ?Candidate = null;
        for (candidates) |candidate| {
            if (!r.canConvertAll(assumed, candidate.declared)) continue;
            if (only != null) return null;
            only = candidate;
        }
        return only;
    }

    /// `left` is 0 for a prefix operator.
    pub fn operator(r: Resolver, name: []const u8, left: Oid, right: Oid) (Allocator.Error || Failure)!*const builtins.Operator {
        const range = std.sort.equalRange(builtins.Operator, &builtins.operators, name, struct {
            fn order(wanted: []const u8, o: builtins.Operator) std.math.Order {
                return std.mem.order(u8, wanted, o.name);
            }
        }.order);
        const named = builtins.operators[range[0]..range[1]];

        // An unknown side is first taken for the type of the other.
        const exact_left = if (left == types.unknown) right else left;
        const exact_right = if (right == types.unknown and left != 0) left else right;
        for (named) |*o| if (o.left == exact_left and o.right == exact_right) return o;

        const arguments: []const Oid = if (left == 0) &.{right} else &.{ left, right };
        var candidates: std.ArrayList(Candidate) = .empty;
        for (named) |*o| {
            if ((o.left == 0) != (left == 0)) continue;
            const declared = try r.arena.dupe(Oid, if (left == 0) &.{o.right} else &.{ o.left, o.right });
            if (r.canConvertAll(arguments, declared)) try candidates.append(r.arena, .{ .declared = declared, .item = .{ .operator = o } });
        }
        if (candidates.items.len == 0) return error.NotFound;
        return (try r.select(arguments, candidates.items) orelse return error.Ambiguous).item.operator;
    }

    pub const Called = union(enum) {
        function: struct {
            function: *const builtins.Function,
            /// The parameter for each argument, still polymorphic.
            declared: []Oid,
            variadic_from: ?usize,
        },
        /// `float8(x)` is a cast.
        cast: Oid,
    };

    /// `is_array_variadic` if the last argument is an array of the variadic ones.
    pub fn function(r: Resolver, name: []const u8, arguments: []const Oid, is_array_variadic: bool) (Allocator.Error || Failure)!Called {
        var candidates: std.ArrayList(Candidate) = .empty;
        for (functionsNamed(name)) |index| {
            const f = &builtins.functions[index];
            const count = f.arguments.len;
            if (arguments.len == count) {
                // Comes below, if the arguments are also to be collected.
                if (!is_array_variadic or f.is_variadic) try candidates.append(r.arena, .{ .declared = f.arguments, .item = .{ .function = f } });
            } else if (arguments.len < count and arguments.len + f.default_count >= count and !is_array_variadic) {
                try candidates.append(r.arena, .{ .declared = f.arguments[0..arguments.len], .item = .{ .function = f } });
            }
            if (!f.is_variadic or is_array_variadic or arguments.len < count) continue;
            const last = f.arguments[count - 1];
            const element = switch (last) {
                types.any => types.any,
                types.any_array => types.any_element,
                types.any_compatible_array => types.any_compatible,
                else => r.elementType(last),
            };
            // `"any"` is not collected.
            if (last == types.any and arguments.len == count) continue;
            const declared = try r.arena.alloc(Oid, arguments.len);
            @memcpy(declared[0 .. count - 1], f.arguments[0 .. count - 1]);
            @memset(declared[count - 1 ..], element);
            try candidates.append(r.arena, .{
                .declared = declared,
                .item = .{ .function = f },
                .variadic_from = if (last == types.any) null else count - 1,
            });
        }
        for (candidates.items) |candidate| {
            if (std.mem.eql(Oid, candidate.declared, arguments)) return r.called(candidate);
        }

        if (arguments.len == 1 and !is_array_variadic) {
            if (r.catalog.findType(11, name)) |t| {
                const source = arguments[0];
                if (source == types.unknown) return .{ .cast = t.oid };
                switch (r.conversion(source, t.oid, .explicit)) {
                    .relabel => return .{ .cast = t.oid },
                    // Not for what has a function of that name, since that may do more.
                    .text => if (r.category(source).code != 'C' and source != types.record or r.category(t.oid).code != 'S') return .{ .cast = t.oid },
                    else => {},
                }
            }
        }

        var fitting: std.ArrayList(Candidate) = .empty;
        for (candidates.items) |candidate| {
            if (r.canConvertAll(arguments, candidate.declared)) try fitting.append(r.arena, candidate);
        }
        if (fitting.items.len == 0) return error.NotFound;
        return r.called(try r.select(arguments, fitting.items) orelse return error.Ambiguous);
    }

    fn called(r: Resolver, candidate: Candidate) Allocator.Error!Called {
        return .{ .function = .{
            .function = candidate.item.function,
            .declared = try r.arena.dupe(Oid, candidate.declared),
            .variadic_from = candidate.variadic_from,
        } };
    }
};

const testing = std.testing;
const CatalogFixture = @import("catalog.zig").Fixture;

/// The order of the types in the test data.
const matrix_types = [_]Oid{ 16, 21, 23, 20, 700, 701, 1700, 26, 25, 1043, 1042, 19, 18, 17, 1082, 1083, 1114, 1184, 1186, 114, 3802, 2950, 2205, 1007, 1009, 705 };

const Matrix = struct {
    f: CatalogFixture,
    arena: std.heap.ArenaAllocator,
    failures: usize = 0,

    fn init(m: *Matrix) !void {
        m.* = .{ .f = undefined, .arena = .init(testing.allocator) };
        try m.f.init();
    }

    fn deinit(m: *Matrix) void {
        m.f.deinit();
        m.arena.deinit();
    }

    fn resolver(m: *Matrix) Resolver {
        _ = m.arena.reset(.retain_capacity);
        return .{ .catalog = &m.f.tx.catalog, .arena = m.arena.allocator() };
    }

    fn check(m: *Matrix, line: []const u8, right: Oid, expected: []const u8, chosen: anyerror!Oid) !void {
        var buffer: [20]u8 = undefined;
        const text = if (chosen) |oid| try std.fmt.bufPrint(&buffer, "{d}", .{oid}) else |err| switch (err) {
            error.NotFound => "42883",
            error.Ambiguous => "42725",
            error.NoCommonType, error.Undetermined => "42804",
            error.NoArrayType => "42704",
            error.CannotConvert => "42846",
            else => return err,
        };
        if (std.mem.eql(u8, text, expected)) return;
        m.failures += 1;
        std.debug.print("{s} and {d}: expected {s}, found {s}\n", .{ line[0..@min(line.len, 20)], right, expected, text });
    }
};

/// Calls `f(m, line, first word, left type, right type, expected)` for each choice in a file.
fn forEachChoice(m: *Matrix, text: []const u8, has_name: bool, has_left: bool, f: fn (*Matrix, []const u8, []const u8, Oid, Oid, []const u8) anyerror!void) !void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |line| : (number += 1) {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const name = if (has_name) words.next().? else "";
        if (has_left) _ = words.next().?;
        var i: usize = 0;
        while (words.next()) |expected| : (i += 1) try f(m, line, name, matrix_types[number % matrix_types.len], matrix_types[i], expected);
    }
    try testing.expectEqual(0, m.failures);
}

test "operators are those of PostgreSQL" {
    var m: Matrix = undefined;
    try m.init();
    defer m.deinit();
    const check = struct {
        fn binary(x: *Matrix, line: []const u8, name: []const u8, left: Oid, right: Oid, expected: []const u8) !void {
            try x.check(line, right, expected, if (x.resolver().operator(name, left, right)) |o| o.oid else |err| err);
        }
        fn prefix(x: *Matrix, line: []const u8, name: []const u8, _: Oid, right: Oid, expected: []const u8) !void {
            try x.check(line, right, expected, if (x.resolver().operator(name, 0, right)) |o| o.oid else |err| err);
        }
    };
    try forEachChoice(&m, @embedFile("testdata/binary_operators.txt"), true, true, check.binary);
    try forEachChoice(&m, @embedFile("testdata/prefix_operators.txt"), true, false, check.prefix);
}

test "functions are those of PostgreSQL" {
    var m: Matrix = undefined;
    try m.init();
    defer m.deinit();
    const check = struct {
        fn call(x: *Matrix, line: []const u8, name: []const u8, arguments: []const Oid, expected: []const u8) !void {
            const r = x.resolver();
            const chosen: anyerror!Oid = if (r.function(name, arguments, false)) |called| switch (called) {
                // A call without a function in the view.
                .cast => 0,
                .function => |f| if (r.instantiate(arguments, f.declared, f.function.result)) |_| f.function.oid else |err| err,
            } else |err| err;
            try x.check(line, arguments[arguments.len - 1], expected, chosen);
        }
        fn one(x: *Matrix, line: []const u8, name: []const u8, _: Oid, right: Oid, expected: []const u8) !void {
            try call(x, line, name, &.{right}, expected);
        }
        fn two(x: *Matrix, line: []const u8, name: []const u8, left: Oid, right: Oid, expected: []const u8) !void {
            try call(x, line, name, &.{ left, right }, expected);
        }
    };
    try forEachChoice(&m, @embedFile("testdata/functions.txt"), true, false, check.one);
    try forEachChoice(&m, @embedFile("testdata/functions2.txt"), true, true, check.two);
}

test "casts and common types are those of PostgreSQL" {
    var m: Matrix = undefined;
    try m.init();
    defer m.deinit();
    const check = struct {
        fn cast(x: *Matrix, line: []const u8, _: []const u8, left: Oid, right: Oid, expected: []const u8) !void {
            const found = switch (x.resolver().conversion(left, right, .explicit)) {
                .none => "42846",
                .relabel => "b",
                .text => "t",
                .array => "a",
                .function => |f| return x.check(line, right, expected, f.oid),
            };
            // `c` is a constant, which needs no conversion.
            if (std.mem.eql(u8, expected, "c") or std.mem.eql(u8, expected, found)) return;
            x.failures += 1;
            std.debug.print("{d} to {d}: expected {s}, found {s}\n", .{ left, right, expected, found });
        }
        fn common(x: *Matrix, line: []const u8, _: []const u8, left: Oid, right: Oid, expected: []const u8) !void {
            const r = x.resolver();
            const chosen: anyerror!Oid = if (r.commonType(&.{ left, right })) |oid|
                if (r.canConvert(left, oid, .implicit) and r.canConvert(right, oid, .implicit)) oid else error.CannotConvert
            else
                error.NoCommonType;
            try x.check(line, right, expected, chosen);
        }
    };
    try forEachChoice(&m, @embedFile("testdata/casts.txt"), false, true, check.cast);
    try forEachChoice(&m, @embedFile("testdata/common_types.txt"), false, true, check.common);
}
