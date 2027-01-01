//! What the database knows about itself: schemas, types and tables. The truth is in ordinary
//! tables (see `catalog_rows.zig`); this is a copy in memory that is made at startup and
//! changed along with them.
//!
//! The caller keeps readers and writers apart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtins = @import("builtins.zig");
const rows = @import("catalog_rows.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;
const Heap = @import("heap.zig").Heap;
const HeapError = @import("heap.zig").Error;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const max_item_len = @import("page.zig").max_item_len;

pub const Oid = rows.Oid;

/// Marks rows that were there before any transaction.
pub const bootstrap_xid = 1;

pub const Relation = struct {
    /// Owns everything here.
    arena: std.heap.ArenaAllocator,
    class: rows.Class,
    /// In the order of `attnum`, which starts at 1. Dropped columns stay.
    columns: []rows.Attribute,
    /// The default value of each column as SQL.
    defaults: []?[]const u8,
    heap: Heap,

    pub fn isCatalog(relation: *const Relation) bool {
        return relation.class.oid < rows.first_user_oid;
    }
};

const QualifiedName = struct {
    namespace: Oid,
    name: []const u8,

    const Context = struct {
        pub fn hash(_: Context, key: QualifiedName) u64 {
            return std.hash.Wyhash.hash(key.namespace, key.name);
        }
        pub fn eql(_: Context, a: QualifiedName, b: QualifiedName) bool {
            return a.namespace == b.namespace and std.mem.eql(u8, a.name, b.name);
        }
    };
};

fn NameMap(comptime V: type) type {
    return std.HashMapUnmanaged(QualifiedName, V, QualifiedName.Context, 80);
}

/// A table to be created.
pub const NewTable = struct {
    namespace: Oid,
    name: []const u8,
    columns: []const NewColumn,
};

pub const NewColumn = struct {
    name: []const u8,
    type_id: Oid,
    type_modifier: i32 = -1,
    dimensions: i16 = 0,
    is_not_null: bool = false,
    default: ?[]const u8 = null,
};

pub const Catalog = struct {
    gpa: Allocator,
    pool: *BufferPool,
    /// Owns the schemas.
    arena: std.heap.ArenaAllocator,
    namespaces: std.ArrayList(rows.Namespace) = .empty,
    types: std.AutoHashMapUnmanaged(Oid, *rows.Type) = .empty,
    types_by_name: NameMap(*rows.Type) = .empty,
    relations: std.AutoHashMapUnmanaged(Oid, *Relation) = .empty,
    relations_by_name: NameMap(*Relation) = .empty,
    next_oid: Oid = rows.first_user_oid,

    /// Empty until `load`.
    pub fn init(gpa: Allocator, pool: *BufferPool) Catalog {
        return .{ .gpa = gpa, .pool = pool, .arena = .init(gpa) };
    }

    pub fn deinit(c: *Catalog) void {
        var types = c.types.valueIterator();
        while (types.next()) |t| c.freeType(t.*);
        var relations = c.relations.valueIterator();
        while (relations.next()) |r| c.freeRelation(r.*);
        c.types.deinit(c.gpa);
        c.types_by_name.deinit(c.gpa);
        c.relations.deinit(c.gpa);
        c.relations_by_name.deinit(c.gpa);
        c.arena.deinit();
        c.* = undefined;
    }

    // Lookup

    pub fn findNamespace(c: *const Catalog, name: []const u8) ?Oid {
        for (c.namespaces.items) |namespace| if (std.mem.eql(u8, namespace.nspname, name)) return namespace.oid;
        return null;
    }

    pub fn namespaceName(c: *const Catalog, oid: Oid) ?[]const u8 {
        for (c.namespaces.items) |namespace| if (namespace.oid == oid) return namespace.nspname;
        return null;
    }

    pub fn findRelation(c: *const Catalog, namespace: Oid, name: []const u8) ?*Relation {
        return c.relations_by_name.get(.{ .namespace = namespace, .name = name });
    }

    pub fn findType(c: *const Catalog, namespace: Oid, name: []const u8) ?*const rows.Type {
        return c.types_by_name.get(.{ .namespace = namespace, .name = name });
    }

    pub fn typeOf(c: *const Catalog, oid: Oid) ?*const rows.Type {
        return c.types.get(oid);
    }

    // Changes

    /// The name must be free. After an error, pointers to relations and types are invalid.
    pub fn createTable(c: *Catalog, diag: *Diagnostics, new: NewTable) SqlError!*Relation {
        errdefer c.reload();
        return c.tryCreateTable(diag, new);
    }

    /// The relation is gone afterwards. After an error, it may be gone or not, and pointers to
    /// relations and types are invalid.
    pub fn dropTable(c: *Catalog, diag: *Diagnostics, relation: *Relation) SqlError!void {
        errdefer c.reload();
        return c.tryDropTable(diag, relation);
    }

    /// Finishes or takes back a change that failed on the way.
    fn reload(c: *Catalog) void {
        const gpa = c.gpa;
        const pool = c.pool;
        c.deinit();
        c.* = .init(gpa, pool);
        // The client hears of the first error.
        var diag: Diagnostics = .init(gpa);
        defer diag.deinit();
        if (c.removeLeftovers(&diag)) |_| {
            if (c.load(&diag)) |_| return else |_| {}
        } else |_| {}
        // The next start has to do it.
        if (pool.wal) |wal| wal.fail();
    }

    fn tryCreateTable(c: *Catalog, diag: *Diagnostics, new: NewTable) SqlError!*Relation {
        const oid = c.newOid();
        const row_type = c.newOid();
        const array_type = c.newOid();

        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const array_name = c.arrayTypeName(arena.allocator(), new.namespace, new.name) catch return diag.outOfMemory();

        const columns = arena.allocator().alloc(rows.Attribute, new.columns.len) catch return diag.outOfMemory();
        for (new.columns, columns, 1..) |column, *attribute, number| {
            attribute.* = .ofType(oid, @intCast(number), column.name, c.types.get(column.type_id).?);
            attribute.atttypmod = column.type_modifier;
            attribute.attndims = column.dimensions;
            attribute.attnotnull = column.is_not_null;
            attribute.atthasdef = column.default != null;
        }

        const heap: Heap = .init(c.pool, oid);
        heap.create() catch |err| return storageFailure(diag, err);
        const composite: rows.Type = .composite(row_type, array_type, new.name, new.namespace, oid);
        for ([_]rows.Type{ composite, .arrayOf(composite, array_type, array_name) }) |t| {
            try c.insertRow(diag, rows.Type, t);
            try c.addType(diag, t);
        }
        const class: rows.Class = .{
            .oid = oid,
            .relname = new.name,
            .relnamespace = new.namespace,
            .reltype = row_type,
            .relfilenode = oid,
            .relnatts = @intCast(columns.len),
        };
        const relation = try c.addRelation(diag, class);
        for (columns) |attribute| {
            try c.insertRow(diag, rows.Attribute, attribute);
            try addColumn(diag, relation, attribute);
        }
        for (new.columns, 1..) |column, number| if (column.default) |text| {
            const default: rows.AttributeDefault = .{
                .oid = c.newOid(),
                .adrelid = oid,
                .adnum = @intCast(number),
                .adbin = .{ .bytes = text },
            };
            try c.insertRow(diag, rows.AttributeDefault, default);
            try addDefault(diag, relation, default);
        };
        // This is last: a crash before it leaves rows that `removeLeftovers` finds.
        try c.insertRow(diag, rows.Class, class);
        return relation;
    }

    fn tryDropTable(c: *Catalog, diag: *Diagnostics, relation: *Relation) SqlError!void {
        const oid = relation.class.oid;
        // This is first: after a crash, `removeLeftovers` does the rest.
        try c.deleteRows(diag, rows.Class, "oid", oid);
        try c.deleteRows(diag, rows.AttributeDefault, "adrelid", oid);
        try c.deleteRows(diag, rows.Attribute, "attrelid", oid);
        const row_type = c.types.get(relation.class.reltype).?;
        for ([_]Oid{ row_type.typarray, row_type.oid }) |type_oid| {
            try c.deleteRows(diag, rows.Type, "oid", type_oid);
            const t = c.types.get(type_oid).?;
            _ = c.types.remove(type_oid);
            _ = c.types_by_name.remove(.{ .namespace = t.typnamespace, .name = t.typname });
            c.freeType(t);
        }
        const heap = relation.heap;
        _ = c.relations.remove(oid);
        _ = c.relations_by_name.remove(.{ .namespace = relation.class.relnamespace, .name = relation.class.relname });
        c.freeRelation(relation);
        heap.drop() catch |err| return storageFailure(diag, err);
    }

    fn newOid(c: *Catalog) Oid {
        defer c.next_oid += 1;
        return c.next_oid;
    }

    /// Underscores are added until the name is free.
    fn arrayTypeName(c: *Catalog, arena: Allocator, namespace: Oid, name: []const u8) Allocator.Error![]const u8 {
        var underscores: usize = 1;
        while (true) : (underscores += 1) {
            const full = try arena.alloc(u8, underscores + name.len);
            @memset(full[0..underscores], '_');
            @memcpy(full[underscores..], name);
            const cut = full[0..@min(full.len, 63)];
            if (c.findType(namespace, cut) == null) return cut;
        }
    }

    fn catalogHeap(c: *Catalog, comptime Row: type) Heap {
        return .init(c.pool, Row.table.oid);
    }

    fn insertRow(c: *Catalog, diag: *Diagnostics, comptime Row: type, row: Row) SqlError!void {
        var buffer: [max_item_len]u8 = undefined;
        const bytes = rows.encode(Row, row, bootstrap_xid, &buffer) catch |err| return storageFailure(diag, err);
        _ = c.catalogHeap(Row).insert(bytes) catch |err| return storageFailure(diag, err);
    }

    /// Deletes all rows with this value.
    fn deleteRows(c: *Catalog, diag: *Diagnostics, comptime Row: type, comptime field: []const u8, value: Oid) SqlError!void {
        const heap = c.catalogHeap(Row);
        var scan = heap.scan() catch |err| return storageFailure(diag, err);
        while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
            const row = rows.decode(Row, item.bytes) catch return corrupt(diag, Row);
            if (@field(row, field) == value) _ = heap.delete(item.id) catch |err| return storageFailure(diag, err);
        }
    }

    // The copy in memory

    fn addType(c: *Catalog, diag: *Diagnostics, row: rows.Type) SqlError!void {
        c.tryAddType(row) catch |err| switch (err) {
            error.OutOfMemory => return diag.outOfMemory(),
            error.Duplicate => return corrupt(diag, rows.Type),
        };
        c.sawOid(row.oid);
    }

    fn tryAddType(c: *Catalog, row: rows.Type) error{ OutOfMemory, Duplicate }!void {
        try c.types.ensureUnusedCapacity(c.gpa, 1);
        try c.types_by_name.ensureUnusedCapacity(c.gpa, 1);
        if (c.types.contains(row.oid) or c.findType(row.typnamespace, row.typname) != null) return error.Duplicate;
        const t = try c.gpa.create(rows.Type);
        errdefer c.gpa.destroy(t);
        t.* = row;
        t.typname = try c.gpa.dupe(u8, row.typname);
        // Nothing creates types with these yet.
        t.typdefault = null;
        t.typdefaultbin = null;
        t.typacl = null;
        c.types.putAssumeCapacity(t.oid, t);
        c.types_by_name.putAssumeCapacity(.{ .namespace = t.typnamespace, .name = t.typname }, t);
    }

    fn freeType(c: *Catalog, t: *rows.Type) void {
        c.gpa.free(t.typname);
        c.gpa.destroy(t);
    }

    fn freeRelation(c: *Catalog, relation: *Relation) void {
        relation.arena.deinit();
        c.gpa.destroy(relation);
    }

    /// The columns are still missing.
    fn addRelation(c: *Catalog, diag: *Diagnostics, class: rows.Class) SqlError!*Relation {
        const relation = c.tryAddRelation(class) catch |err| switch (err) {
            error.OutOfMemory => return diag.outOfMemory(),
            error.Duplicate => return corrupt(diag, rows.Class),
        };
        c.sawOid(class.oid);
        return relation;
    }

    fn tryAddRelation(c: *Catalog, class: rows.Class) error{ OutOfMemory, Duplicate }!*Relation {
        if (c.relations.contains(class.oid) or c.findRelation(class.relnamespace, class.relname) != null) return error.Duplicate;
        try c.relations.ensureUnusedCapacity(c.gpa, 1);
        try c.relations_by_name.ensureUnusedCapacity(c.gpa, 1);
        const relation = try c.gpa.create(Relation);
        errdefer c.gpa.destroy(relation);
        relation.* = .{
            .arena = .init(c.gpa),
            .class = class,
            .columns = undefined,
            .defaults = undefined,
            .heap = .init(c.pool, class.relfilenode),
        };
        errdefer relation.arena.deinit();
        const arena = relation.arena.allocator();
        relation.class.relname = try arena.dupe(u8, class.relname);
        relation.class.relacl = null;
        relation.class.reloptions = null;
        relation.class.relpartbound = null;
        const count: usize = @intCast(@max(0, class.relnatts));
        relation.columns = try arena.alloc(rows.Attribute, count);
        // Marks columns whose row was not seen yet.
        for (relation.columns) |*column| column.attnum = 0;
        relation.defaults = try arena.alloc(?[]const u8, count);
        @memset(relation.defaults, null);
        c.relations.putAssumeCapacity(class.oid, relation);
        c.relations_by_name.putAssumeCapacity(.{ .namespace = class.relnamespace, .name = relation.class.relname }, relation);
        return relation;
    }

    fn addColumn(diag: *Diagnostics, relation: *Relation, row: rows.Attribute) SqlError!void {
        if (row.attnum < 1 or row.attnum > relation.columns.len) return corrupt(diag, rows.Attribute);
        const column = &relation.columns[@intCast(row.attnum - 1)];
        if (column.attnum != 0) return corrupt(diag, rows.Attribute);
        column.* = row;
        column.attname = relation.arena.allocator().dupe(u8, row.attname) catch return diag.outOfMemory();
        column.attacl = null;
        column.attoptions = null;
        column.attfdwoptions = null;
        column.attmissingval = null;
    }

    fn addDefault(diag: *Diagnostics, relation: *Relation, row: rows.AttributeDefault) SqlError!void {
        if (row.adnum < 1 or row.adnum > relation.columns.len) return corrupt(diag, rows.AttributeDefault);
        relation.defaults[@intCast(row.adnum - 1)] = relation.arena.allocator().dupe(u8, row.adbin.bytes) catch
            return diag.outOfMemory();
    }

    fn sawOid(c: *Catalog, oid: Oid) void {
        c.next_oid = @max(c.next_oid, oid + 1);
    }

    // Startup

    /// Creates the catalogs in an empty store. They are not loaded.
    pub fn bootstrap(c: *Catalog, diag: *Diagnostics) SqlError!void {
        inline for (rows.all) |Row| c.catalogHeap(Row).create() catch |err| return storageFailure(diag, err);

        for ([_]struct { Oid, []const u8 }{
            .{ rows.catalog_namespace, "pg_catalog" },
            .{ rows.toast_namespace, "pg_toast" },
            .{ rows.public_namespace, "public" },
        }) |namespace| try c.insertRow(diag, rows.Namespace, .{ .oid = namespace[0], .nspname = namespace[1] });

        for (&builtins.types) |*t| try c.insertRow(diag, rows.Type, builtinType(t));
        inline for (rows.all) |Row| {
            const table = Row.table;
            const composite: rows.Type = .composite(table.row_type, table.row_array_type, table.name, rows.catalog_namespace, table.oid);
            try c.insertRow(diag, rows.Type, composite);
            try c.insertRow(diag, rows.Type, .arrayOf(composite, table.row_array_type, "_" ++ table.name));

            const columns = comptime rows.columns(Row);
            try c.insertRow(diag, rows.Class, .{
                .oid = table.oid,
                .relname = table.name,
                .relnamespace = rows.catalog_namespace,
                .reltype = table.row_type,
                .relfilenode = table.oid,
                .relnatts = columns.len,
                .relreplident = 'n',
            });
            for (columns, 1..) |column, number| {
                const t = for (&builtins.types) |*t| {
                    if (t.oid == column.type_id) break builtinType(t);
                } else unreachable;
                var attribute: rows.Attribute = .ofType(table.oid, @intCast(number), column.name, &t);
                attribute.attnotnull = !column.is_nullable;
                attribute.attcollation = column.collation;
                try c.insertRow(diag, rows.Attribute, attribute);
            }
        }
    }

    fn builtinType(t: *const builtins.Type) rows.Type {
        return .{
            .oid = t.oid,
            .typname = t.name,
            .typnamespace = rows.catalog_namespace,
            .typlen = t.len,
            .typbyval = t.by_value,
            .typtype = t.kind,
            .typcategory = t.category,
            .typispreferred = t.is_preferred,
            .typsubscript = @enumFromInt(t.subscript),
            .typelem = t.element,
            .typarray = t.array,
            .typinput = @enumFromInt(t.input),
            .typoutput = @enumFromInt(t.output),
            .typreceive = @enumFromInt(t.receive),
            .typsend = @enumFromInt(t.send),
            .typmodin = @enumFromInt(t.modifier_input),
            .typmodout = @enumFromInt(t.modifier_output),
            .typalign = t.alignment,
            .typstorage = t.storage,
            .typcollation = t.collation,
        };
    }

    /// Reads the catalogs into memory. Called once, before anything else.
    pub fn load(c: *Catalog, diag: *Diagnostics) SqlError!void {
        // Tables come before their columns, and those before the default values.
        inline for (.{ rows.Namespace, rows.Type, rows.Class, rows.Attribute, rows.AttributeDefault }) |Row| {
            var scan = c.catalogHeap(Row).scan() catch |err| return storageFailure(diag, err);
            while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
                const row = rows.decode(Row, item.bytes) catch return corrupt(diag, Row);
                try c.loadRow(diag, Row, row);
            }
        }
        var relations = c.relations.valueIterator();
        while (relations.next()) |relation| for (relation.*.columns) |column| {
            if (column.attnum == 0) return corrupt(diag, rows.Attribute);
        };
    }

    /// Removes rows that belong to no table, because a crash interrupted `createTable` or
    /// `dropTable`. Called before `load`. Files may stay until their number is used again.
    pub fn removeLeftovers(c: *Catalog, diag: *Diagnostics) SqlError!void {
        var tables: std.AutoHashMapUnmanaged(Oid, void) = .empty;
        defer tables.deinit(c.gpa);
        try c.collect(diag, rows.Class, "oid", &tables);
        try c.keepRows(diag, rows.AttributeDefault, "adrelid", &tables);
        try c.keepRows(diag, rows.Attribute, "attrelid", &tables);
        // Row types belong to a table, and arrays to their element type.
        tables.put(c.gpa, 0, {}) catch return diag.outOfMemory();
        try c.keepRows(diag, rows.Type, "typrelid", &tables);
        var types: std.AutoHashMapUnmanaged(Oid, void) = .empty;
        defer types.deinit(c.gpa);
        types.put(c.gpa, 0, {}) catch return diag.outOfMemory();
        try c.collect(diag, rows.Type, "oid", &types);
        try c.keepRows(diag, rows.Type, "typelem", &types);
    }

    fn collect(c: *Catalog, diag: *Diagnostics, comptime Row: type, comptime field: []const u8, set: *std.AutoHashMapUnmanaged(Oid, void)) SqlError!void {
        var scan = c.catalogHeap(Row).scan() catch |err| return storageFailure(diag, err);
        while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
            const row = rows.decode(Row, item.bytes) catch return corrupt(diag, Row);
            set.put(c.gpa, @field(row, field), {}) catch return diag.outOfMemory();
        }
    }

    /// Deletes all rows whose value is not in the set.
    fn keepRows(c: *Catalog, diag: *Diagnostics, comptime Row: type, comptime field: []const u8, set: *const std.AutoHashMapUnmanaged(Oid, void)) SqlError!void {
        const heap = c.catalogHeap(Row);
        var scan = heap.scan() catch |err| return storageFailure(diag, err);
        while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
            const row = rows.decode(Row, item.bytes) catch return corrupt(diag, Row);
            if (!set.contains(@field(row, field))) _ = heap.delete(item.id) catch |err| return storageFailure(diag, err);
        }
    }

    fn loadRow(c: *Catalog, diag: *Diagnostics, comptime Row: type, row: Row) SqlError!void {
        switch (Row) {
            rows.Namespace => {
                var copy = row;
                copy.nspname = c.arena.allocator().dupe(u8, row.nspname) catch return diag.outOfMemory();
                copy.nspacl = null;
                c.namespaces.append(c.arena.allocator(), copy) catch return diag.outOfMemory();
                c.sawOid(row.oid);
            },
            rows.Type => try c.addType(diag, row),
            rows.Class => _ = try c.addRelation(diag, row),
            rows.Attribute => try addColumn(diag, c.relations.get(row.attrelid) orelse return corrupt(diag, Row), row),
            rows.AttributeDefault => {
                try addDefault(diag, c.relations.get(row.adrelid) orelse return corrupt(diag, Row), row);
                c.sawOid(row.oid);
            },
            else => comptime unreachable,
        }
    }
};

fn corrupt(diag: *Diagnostics, comptime Row: type) SqlError {
    return diag.fail(.data_corrupted, "system catalog \"{s}\" is damaged", .{Row.table.name});
}

/// Reports an error of the storage to the client.
pub fn storageFailure(diag: *Diagnostics, err: HeapError) SqlError {
    return switch (err) {
        error.OutOfMemory => diag.outOfMemory(),
        error.Corrupt => diag.fail(.data_corrupted, "a page or row in storage is damaged", .{}),
        error.TupleTooLong => diag.fail(.program_limit_exceeded, "row is too big: maximum size {d}", .{max_item_len}),
        error.NoFreeBuffers => diag.fail(.out_of_memory, "no unpinned buffers available", .{}),
        error.NotFound, error.AlreadyExists, error.NoSpaceLeft, error.InputOutput => diag.fail(.io_error, "could not access storage: {t}", .{err}),
    };
}

const testing = std.testing;
const MemoryPageStore = @import("page_store.zig").MemoryPageStore;

/// A new database in memory, for tests.
pub const Fixture = struct {
    memory: MemoryPageStore,
    pool: BufferPool,
    diag: Diagnostics,
    catalog: Catalog,

    pub fn init(f: *Fixture) !void {
        f.memory = .init(testing.allocator, testing.io);
        f.pool = try .init(testing.allocator, testing.io, f.memory.store(), 16);
        f.diag = .init(testing.allocator);
        f.catalog = .init(testing.allocator, &f.pool);
        try f.catalog.bootstrap(&f.diag);
        try f.catalog.load(&f.diag);
    }

    fn reload(f: *Fixture) !void {
        f.catalog.deinit();
        f.catalog = .init(testing.allocator, &f.pool);
        try f.catalog.load(&f.diag);
    }

    pub fn deinit(f: *Fixture) void {
        f.catalog.deinit();
        f.diag.deinit();
        f.pool.deinit();
        f.memory.deinit();
    }

    fn rowCount(f: *Fixture, relation: *const Relation) !usize {
        _ = f;
        var scan = try relation.heap.scan();
        var count: usize = 0;
        while (try scan.next()) |_| count += 1;
        return count;
    }
};

test "a new database describes its own catalogs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.catalog;
    try testing.expectEqual(rows.all.len, c.relations.count());
    var column_count: usize = 0;
    inline for (rows.all) |Row| {
        const relation = c.findRelation(c.findNamespace("pg_catalog").?, Row.table.name).?;
        try testing.expectEqual(Row.table.oid, relation.class.oid);
        try testing.expectEqualStrings(Row.table.name, c.typeOf(relation.class.reltype).?.typname);
        const expected = comptime rows.columns(Row);
        try testing.expectEqual(expected.len, relation.columns.len);
        for (expected, relation.columns) |e, column| {
            try testing.expectEqualStrings(e.name, column.attname);
            try testing.expectEqual(e.type_id, column.atttypid);
            try testing.expectEqual(!e.is_nullable, column.attnotnull);
        }
        column_count += expected.len;
    }
    try testing.expectEqual(column_count, f.rowCount(c.relations.get(rows.Attribute.table.oid).?));
    try testing.expectEqual(c.types.count(), f.rowCount(c.relations.get(rows.Type.table.oid).?));
    try testing.expectEqual(23, c.findType(rows.catalog_namespace, "int4").?.oid);
    var types = c.types.valueIterator();
    while (types.next()) |t| {
        if (t.*.typarray != 0) try testing.expectEqual(t.*.oid, c.typeOf(t.*.typarray).?.typelem);
    }
}

test "tables come and go" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const type_count = f.catalog.types.count();
    const columns = [_]NewColumn{
        .{ .name = "id", .type_id = 23, .is_not_null = true },
        .{ .name = "name", .type_id = 1043, .type_modifier = 14, .default = "'x'" },
    };
    for ([_][]const u8{ "_a", "a", "b" }) |name| {
        _ = try f.catalog.createTable(&f.diag, .{ .namespace = rows.public_namespace, .name = name, .columns = &columns });
    }
    const before = f.catalog.next_oid;
    try f.reload();
    try testing.expectEqual(before, f.catalog.next_oid);

    const a = f.catalog.findRelation(rows.public_namespace, "a").?;
    try testing.expectEqual(2, a.columns.len);
    try testing.expect(a.columns[0].attnotnull);
    try testing.expectEqualStrings("name", a.columns[1].attname);
    try testing.expectEqual(14, a.columns[1].atttypmod);
    try testing.expectEqualStrings("'x'", a.defaults[1].?);
    try testing.expectEqual(null, a.defaults[0]);
    // `_a` was taken.
    try testing.expectEqualStrings("___a", f.catalog.typeOf(f.catalog.typeOf(a.class.reltype).?.typarray).?.typname);

    for ([_][]const u8{ "a", "_a", "b" }) |name| {
        try f.catalog.dropTable(&f.diag, f.catalog.findRelation(rows.public_namespace, name).?);
    }
    try testing.expectEqual(null, f.catalog.findRelation(rows.public_namespace, "a"));
    try testing.expectEqual(type_count, f.catalog.types.count());
    try f.reload();
    try testing.expectEqual(type_count, f.catalog.types.count());
    try testing.expectEqual(rows.all.len, f.catalog.relations.count());
}
