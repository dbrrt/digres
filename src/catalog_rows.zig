//! Rows of the system catalogs. The fields are the columns of PostgreSQL 17, in the same order;
//! their types decide the types of the columns.

const std = @import("std");
const encoding = @import("encoding.zig");
const tuple = @import("tuple.zig");

pub const Oid = u32;

/// A value of a type that the catalogs store but do not look into.
pub fn Raw(comptime type_oid: Oid) type {
    return struct {
        bytes: []const u8,

        const type_id = type_oid;
    };
}

pub const Text = Raw(25);
const NodeTree = Raw(194);
const AclItems = Raw(1034);
const Texts = Raw(1009);
const AnyArray = Raw(2277);
pub const Regproc = enum(u32) { none = 0, _ };
pub const Xid = enum(u32) { none = 0, _ };

pub const catalog_namespace: Oid = 11;
pub const toast_namespace: Oid = 99;
pub const public_namespace: Oid = 2200;
/// Objects of users start here.
pub const first_user_oid: Oid = 16384;
pub const superuser: Oid = 10;
const name_collation: Oid = 950;
const heap_method: Oid = 2;

pub const Namespace = struct {
    oid: Oid,
    nspname: []const u8,
    nspowner: Oid = superuser,
    nspacl: ?AclItems = null,

    pub const table: Table = .{ .oid = 2615, .name = "pg_namespace", .row_type = 12000, .row_array_type = 12001 };
};

pub const Type = struct {
    oid: Oid,
    typname: []const u8,
    typnamespace: Oid,
    typowner: Oid = superuser,
    typlen: i16,
    typbyval: bool,
    typtype: u8,
    typcategory: u8,
    typispreferred: bool = false,
    typisdefined: bool = true,
    typdelim: u8 = ',',
    typrelid: Oid = 0,
    typsubscript: Regproc = .none,
    typelem: Oid = 0,
    typarray: Oid = 0,
    typinput: Regproc,
    typoutput: Regproc,
    typreceive: Regproc,
    typsend: Regproc,
    typmodin: Regproc = .none,
    typmodout: Regproc = .none,
    typanalyze: Regproc = .none,
    typalign: u8,
    typstorage: u8,
    typnotnull: bool = false,
    typbasetype: Oid = 0,
    typtypmod: i32 = -1,
    typndims: i32 = 0,
    typcollation: Oid = 0,
    typdefaultbin: ?NodeTree = null,
    typdefault: ?Text = null,
    typacl: ?AclItems = null,

    pub const table: Table = .{ .oid = 1247, .name = "pg_type", .row_type = 71, .row_array_type = 210 };

    /// The type of the rows of a relation.
    pub fn composite(oid: Oid, array: Oid, name: []const u8, namespace: Oid, relation: Oid) Type {
        return .{
            .oid = oid,
            .typname = name,
            .typnamespace = namespace,
            .typlen = -1,
            .typbyval = false,
            .typtype = 'c',
            .typcategory = 'C',
            .typrelid = relation,
            .typarray = array,
            .typinput = @enumFromInt(2290),
            .typoutput = @enumFromInt(2291),
            .typreceive = @enumFromInt(2402),
            .typsend = @enumFromInt(2403),
            .typalign = 'd',
            .typstorage = 'x',
        };
    }

    pub fn arrayOf(element: Type, oid: Oid, name: []const u8) Type {
        return .{
            .oid = oid,
            .typname = name,
            .typnamespace = element.typnamespace,
            .typlen = -1,
            .typbyval = false,
            .typtype = 'b',
            .typcategory = 'A',
            .typsubscript = @enumFromInt(6179),
            .typelem = element.oid,
            .typinput = @enumFromInt(750),
            .typoutput = @enumFromInt(751),
            .typreceive = @enumFromInt(2400),
            .typsend = @enumFromInt(2401),
            .typanalyze = @enumFromInt(3816),
            .typalign = if (element.typalign == 'd') 'd' else 'i',
            .typstorage = 'x',
            .typcollation = element.typcollation,
        };
    }
};

pub const Class = struct {
    oid: Oid,
    relname: []const u8,
    relnamespace: Oid,
    reltype: Oid = 0,
    reloftype: Oid = 0,
    relowner: Oid = superuser,
    relam: Oid = heap_method,
    relfilenode: Oid,
    reltablespace: Oid = 0,
    relpages: i32 = 0,
    /// -1 as long as nobody counted.
    reltuples: f32 = -1,
    relallvisible: i32 = 0,
    reltoastrelid: Oid = 0,
    relhasindex: bool = false,
    relisshared: bool = false,
    relpersistence: u8 = 'p',
    relkind: u8 = 'r',
    relnatts: i16,
    relchecks: i16 = 0,
    relhasrules: bool = false,
    relhastriggers: bool = false,
    relhassubclass: bool = false,
    relrowsecurity: bool = false,
    relforcerowsecurity: bool = false,
    relispopulated: bool = true,
    relreplident: u8 = 'd',
    relispartition: bool = false,
    relrewrite: Oid = 0,
    relfrozenxid: Xid = .none,
    relminmxid: Xid = .none,
    relacl: ?AclItems = null,
    reloptions: ?Texts = null,
    relpartbound: ?NodeTree = null,

    pub const table: Table = .{ .oid = 1259, .name = "pg_class", .row_type = 83, .row_array_type = 273 };
};

pub const Attribute = struct {
    attrelid: Oid,
    attname: []const u8,
    atttypid: Oid,
    attlen: i16,
    attnum: i16,
    attcacheoff: i32 = -1,
    atttypmod: i32 = -1,
    attndims: i16 = 0,
    attbyval: bool,
    attalign: u8,
    attstorage: u8,
    attcompression: u8 = 0,
    attnotnull: bool = false,
    atthasdef: bool = false,
    atthasmissing: bool = false,
    attidentity: u8 = 0,
    attgenerated: u8 = 0,
    attisdropped: bool = false,
    attislocal: bool = true,
    attinhcount: i16 = 0,
    attcollation: Oid = 0,
    attstattarget: ?i16 = null,
    attacl: ?AclItems = null,
    attoptions: ?Texts = null,
    attfdwoptions: ?Texts = null,
    attmissingval: ?AnyArray = null,

    pub const table: Table = .{ .oid = 1249, .name = "pg_attribute", .row_type = 75, .row_array_type = 270 };

    /// A column with what its type decides.
    pub fn ofType(relation: Oid, number: i16, name: []const u8, t: *const Type) Attribute {
        return .{
            .attrelid = relation,
            .attname = name,
            .atttypid = t.oid,
            .attlen = t.typlen,
            .attnum = number,
            .attbyval = t.typbyval,
            .attalign = t.typalign,
            .attstorage = t.typstorage,
            .attcollation = t.typcollation,
        };
    }
};

/// Default values of columns.
pub const AttributeDefault = struct {
    oid: Oid,
    adrelid: Oid,
    adnum: i16,
    /// The expression as SQL.
    adbin: NodeTree,

    pub const table: Table = .{ .oid = 2604, .name = "pg_attrdef", .row_type = 12002, .row_array_type = 12003 };
};

/// The catalogs, as the types of their rows. A new database starts with these tables.
pub const all = [_]type{ Type, Attribute, Class, Namespace, AttributeDefault };

pub const Table = struct {
    oid: Oid,
    name: []const u8,
    row_type: Oid,
    row_array_type: Oid,
};

pub const Column = struct { name: []const u8, type_id: Oid, is_nullable: bool, collation: Oid };

/// The columns of a catalog.
pub fn columns(comptime Row: type) [std.meta.fields(Row).len]Column {
    var result: [std.meta.fields(Row).len]Column = undefined;
    for (&result, std.meta.fields(Row)) |*column, field| {
        const Value = NotNull(field.type);
        column.* = .{
            .name = field.name,
            .type_id = typeId(Value),
            .is_nullable = Value != field.type,
            .collation = switch (typeId(Value)) {
                // Texts in catalogs do not depend on the locale.
                19, 25, 194, 1009 => name_collation,
                else => 0,
            },
        };
    }
    return result;
}

fn NotNull(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}

fn typeId(comptime T: type) Oid {
    return switch (T) {
        bool => 16,
        u8 => 18,
        []const u8 => 19,
        i16 => 21,
        i32 => 23,
        Regproc => 24,
        Oid => 26,
        Xid => 28,
        f32 => 700,
        else => T.type_id,
    };
}

fn storage(comptime Row: type) [std.meta.fields(Row).len]tuple.Attribute {
    var result: [std.meta.fields(Row).len]tuple.Attribute = undefined;
    for (&result, std.meta.fields(Row)) |*attribute, field| {
        const T = NotNull(field.type);
        attribute.len = if (@typeInfo(T) == .pointer or @typeInfo(T) == .@"struct") null else @sizeOf(T);
    }
    return result;
}

/// The stored form of a row. `buffer` holds the row, if it fits.
pub fn encode(comptime Row: type, row: Row, xmin: u64, buffer: []u8) error{TupleTooLong}![]u8 {
    const fields = std.meta.fields(Row);
    const attributes = comptime storage(Row);
    var scalars: [fields.len][8]u8 = undefined;
    var values: [fields.len]?[]const u8 = undefined;
    inline for (fields, &values, &scalars) |field, *value, *scalar| {
        value.* = encodeValue(@field(row, field.name), scalar);
    }
    if (tuple.encodedLen(&attributes, &values) > buffer.len) return error.TupleTooLong;
    return tuple.encode(buffer, .{ .xmin = xmin, .attribute_count = 0 }, &attributes, &values);
}

fn encodeValue(value: anytype, buffer: *[8]u8) ?[]const u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| encodeValue(v, buffer) else null,
        .pointer => return value,
        .@"struct" => return value.bytes,
        else => {},
    }
    const Bits = std.meta.Int(.unsigned, 8 * @sizeOf(T));
    const bits: Bits = switch (@typeInfo(T)) {
        .bool => @intFromBool(value),
        .@"enum" => @intFromEnum(value),
        else => @bitCast(value),
    };
    std.mem.writeInt(Bits, buffer[0..@sizeOf(T)], bits, .little);
    return buffer[0..@sizeOf(T)];
}

/// Strings point into `bytes`.
pub fn decode(comptime Row: type, bytes: []const u8) error{Corrupt}!Row {
    const attributes = comptime storage(Row);
    var reader: tuple.Reader = try .init(bytes);
    var row: Row = undefined;
    inline for (std.meta.fields(Row), attributes) |field, attribute| {
        const T = NotNull(field.type);
        const value = try reader.next(attribute);
        if (value) |v| {
            @field(row, field.name) = try decodeValue(T, v);
        } else if (T != field.type) {
            @field(row, field.name) = null;
        } else return error.Corrupt;
    }
    return row;
}

fn decodeValue(comptime T: type, bytes: []const u8) error{Corrupt}!T {
    switch (@typeInfo(T)) {
        .pointer => return bytes,
        .@"struct" => return .{ .bytes = bytes },
        else => {},
    }
    const Bits = std.meta.Int(.unsigned, 8 * @sizeOf(T));
    const bits = std.mem.readInt(Bits, bytes[0..@sizeOf(T)], .little);
    return switch (@typeInfo(T)) {
        .bool => if (bits > 1) error.Corrupt else bits == 1,
        .@"enum" => @enumFromInt(bits),
        else => @bitCast(bits),
    };
}

const testing = std.testing;

test "rows round trip" {
    var buffer: [500]u8 = undefined;
    const row: Class = .{ .oid = 5, .relname = "orders", .relnamespace = 2200, .relfilenode = 7, .relnatts = -3, .relacl = .{ .bytes = "x" } };
    const bytes = try encode(Class, row, 1, &buffer);
    try testing.expectEqualDeep(row, try decode(Class, bytes));
    try testing.expectError(error.Corrupt, decode(Class, bytes[0 .. bytes.len - 1]));
    try testing.expectError(error.TupleTooLong, encode(Class, row, 1, buffer[0 .. bytes.len - 1]));

    // A null where none may be.
    const attribute: AttributeDefault = .{ .oid = 1, .adrelid = 2, .adnum = 3, .adbin = .{ .bytes = "1 + 1" } };
    try testing.expectEqualDeep(attribute, try decode(AttributeDefault, try encode(AttributeDefault, attribute, 1, &buffer)));
}
