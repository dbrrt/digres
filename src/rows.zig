//! Rows of values in memory: copies and sets of them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const value = @import("value.zig");
const Value = value.Value;

/// A copy that depends on nothing else.
pub fn copy(arena: Allocator, row: []const Value) Allocator.Error![]const Value {
    const result = try arena.dupe(Value, row);
    for (result) |*v| if (v.* == .bytes) {
        v.* = .{ .bytes = try arena.dupe(u8, v.bytes) };
    };
    return result;
}

/// A map from rows. Two nulls are the same here, as they are for GROUP BY and DISTINCT.
pub fn Map(comptime V: type) type {
    return struct {
        const Self = @This();

        types: []const *const value.Type,
        entries: std.HashMapUnmanaged([]const Value, V, Context, 80) = .empty,

        /// What belongs to this row, and whether it was there. Otherwise a copy of the row is
        /// added, and the caller sets the result.
        pub fn getOrPut(map: *Self, arena: Allocator, row: []const Value) Allocator.Error!struct { *V, bool } {
            std.debug.assert(row.len == map.types.len);
            const entry = try map.entries.getOrPutContext(arena, row, .{ .types = map.types });
            if (!entry.found_existing) {
                errdefer map.entries.removeByPtr(entry.key_ptr);
                entry.key_ptr.* = try copy(arena, row);
            }
            return .{ entry.value_ptr, entry.found_existing };
        }
    };
}

/// A set of rows.
pub const Set = struct {
    map: Map(void),

    pub fn init(types: []const *const value.Type) Set {
        return .{ .map = .{ .types = types } };
    }

    /// Whether the row is new.
    pub fn add(set: *Set, arena: Allocator, row: []const Value) Allocator.Error!bool {
        const result = try set.map.getOrPut(arena, row);
        return !result[1];
    }
};

const Context = struct {
    types: []const *const value.Type,

    pub fn hash(c: Context, row: []const Value) u64 {
        var result: u64 = 0;
        for (c.types, row) |t, v| {
            const own = if (v == .null) 0x9e37_79b9_7f4a_7c15 else t.hash.?(v);
            result = std.hash.int(result *% 31 +% own);
        }
        return result;
    }

    pub fn eql(c: Context, a: []const Value, b: []const Value) bool {
        for (c.types, a, b) |t, x, y| {
            if (x == .null or y == .null) {
                if (x != .null or y != .null) return false;
            } else if (t.compare.?(x, y) != .eq) return false;
        }
        return true;
    }
};
