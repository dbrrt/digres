//! Finds the code for types and built-in functions. To add a type, write a file in `types/` and
//! list it here.

const std = @import("std");
const value = @import("value.zig");

const modules = .{
    @import("types/boolean.zig"),
    @import("types/integer.zig"),
    @import("types/float.zig"),
    @import("types/text.zig"),
    @import("types/numeric.zig"),
    @import("types/system.zig"),
};

const types = blk: {
    var all: []const value.Type = &.{};
    for (modules) |module| all = all ++ module.types;
    break :blk all;
};

pub const functions = blk: {
    var all: []const value.Implementation = &.{};
    for (modules) |module| all = all ++ module.functions;
    break :blk all;
};

/// Null if values of this type are not supported yet.
pub fn typeByOid(oid: u32) ?*const value.Type {
    for (types) |*t| if (t.oid == oid) return t;
    return null;
}

/// Null if the function with this `source` in `builtins` is not supported yet.
pub fn functionBySource(source: []const u8) ?value.Call {
    for (functions) |f| if (std.mem.eql(u8, f[0], source)) return f[1];
    return null;
}
