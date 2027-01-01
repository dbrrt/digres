//! What the database knows about itself: schemas, types and tables. The truth is in ordinary
//! tables (see `catalog_rows.zig`); there is a copy in memory that is made at startup and that
//! all sessions share. It has what was committed. Each transaction has its own changes on top,
//! and adds them to the copy when it commits.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const bootstrap_xid = @import("transactions.zig").bootstrap_xid;
const builtins = @import("builtins.zig");
const rows = @import("catalog_rows.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlError = @import("diag.zig").Error;
const Header = @import("tuple.zig").Header;
const Heap = @import("heap.zig").Heap;
const HeapError = @import("heap.zig").Error;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const max_item_len = @import("page.zig").max_item_len;
const Transaction = @import("transaction.zig").Transaction;
const Transactions = @import("transactions.zig").Transactions;
const Xid = @import("transactions.zig").Xid;

pub const Oid = rows.Oid;

/// A table by its schema and name.
pub const TableName = struct { namespace: Oid, name: []const u8 };

pub const Relation = struct {
    /// Owns everything here.
    arena: std.heap.ArenaAllocator,
    class: rows.Class,
    /// In the order of `attnum`, which starts at 1. Dropped columns stay.
    columns: []rows.Attribute,
    /// The default value of each column as SQL.
    defaults: []?[]const u8,
    heap: Heap,
    /// After a drop: when that was, the types that went along, and the next such relation.
    dropped_at: Xid = 0,
    dropped_types: [2]*rows.Type = undefined,
    next_dropped: ?*Relation = null,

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

/// The catalog as a transaction has it. What it returns is valid until the statement ends.
pub const Catalog = struct {
    shared: *Shared,
    tx: *Transaction,
    changes: std.ArrayList(Change) = .empty,

    /// A table with its types that the transaction created, or dropped, or both.
    const Change = struct {
        relation: *Relation,
        types: [2]*rows.Type,
        /// How many savepoints there were.
        created: ?u32,
        dropped: ?u32,
    };

    pub fn deinit(c: *Catalog) void {
        std.debug.assert(c.changes.items.len == 0);
        c.changes.deinit(c.shared.gpa);
    }

    // Lookup

    pub fn findNamespace(c: *const Catalog, name: []const u8) ?Oid {
        for (c.shared.namespaces.items) |namespace| if (std.mem.eql(u8, namespace.nspname, name)) return namespace.oid;
        return null;
    }

    pub fn namespaceName(c: *const Catalog, oid: Oid) ?[]const u8 {
        for (c.shared.namespaces.items) |namespace| if (namespace.oid == oid) return namespace.nspname;
        return null;
    }

    pub fn findRelation(c: *const Catalog, namespace: Oid, name: []const u8) ?*Relation {
        for (c.changes.items) |change| {
            const class = &change.relation.class;
            if (change.created == null or change.dropped != null) continue;
            if (class.relnamespace == namespace and std.mem.eql(u8, class.relname, name)) return change.relation;
        }
        c.lockShared();
        defer c.unlockShared();
        const relation = c.shared.relations_by_name.get(.{ .namespace = namespace, .name = name }) orelse return null;
        for (c.changes.items) |change| if (change.relation == relation) return null;
        return relation;
    }

    /// All tables, also those of others that can't be seen here.
    pub fn allTables(c: *const Catalog, arena: Allocator) Allocator.Error![]const TableName {
        c.lockShared();
        defer c.unlockShared();
        const names = try arena.alloc(TableName, c.shared.relations.count());
        var relations = c.shared.relations.valueIterator();
        for (names) |*name| {
            const class = relations.next().?.*.class;
            name.* = .{ .namespace = class.relnamespace, .name = try arena.dupe(u8, class.relname) };
        }
        return names;
    }

    pub fn findType(c: *const Catalog, namespace: Oid, name: []const u8) ?*const rows.Type {
        for (c.changes.items) |change| {
            if (change.created == null or change.dropped != null) continue;
            for (change.types) |t| if (t.typnamespace == namespace and std.mem.eql(u8, t.typname, name)) return t;
        }
        c.lockShared();
        defer c.unlockShared();
        return c.unlessDropped(c.shared.types_by_name.get(.{ .namespace = namespace, .name = name }));
    }

    pub fn typeOf(c: *const Catalog, oid: Oid) ?*const rows.Type {
        for (c.changes.items) |change| {
            if (change.created == null or change.dropped != null) continue;
            for (change.types) |t| if (t.oid == oid) return t;
        }
        c.lockShared();
        defer c.unlockShared();
        return c.unlessDropped(c.shared.types.get(oid));
    }

    fn unlessDropped(c: *const Catalog, found: ?*rows.Type) ?*const rows.Type {
        for (c.changes.items) |change| for (change.types) |t| if (t == found) return null;
        return found;
    }

    fn lockShared(c: *const Catalog) void {
        c.shared.lock.lockSharedUncancelable(c.shared.pool.io);
    }

    fn unlockShared(c: *const Catalog) void {
        c.shared.lock.unlockShared(c.shared.pool.io);
    }

    // Changes

    /// The transaction has locked the name, and it is free. After an error, the transaction must be
    /// rolled back.
    pub fn createTable(c: *Catalog, diag: *Diagnostics, new: NewTable) SqlError!*Relation {
        const shared = c.shared;
        const xid = try c.tx.xid(diag);
        const oid = shared.newOid();
        const row_type = shared.newOid();
        const array_type = shared.newOid();

        var arena: std.heap.ArenaAllocator = .init(shared.gpa);
        defer arena.deinit();
        const array_name = try c.arrayTypeName(arena.allocator(), diag, new.namespace, new.name);
        const composite: rows.Type = .composite(row_type, array_type, new.name, new.namespace, oid);
        const change = c.addChange(.{
            .oid = oid,
            .relname = new.name,
            .relnamespace = new.namespace,
            .reltype = row_type,
            .relfilenode = oid,
            .relnatts = @intCast(new.columns.len),
        }, .{ composite, .arrayOf(composite, array_type, array_name) }) catch return diag.outOfMemory();
        const relation = change.relation;

        // This is first: after a crash, `removeLeftovers` finds the files with it.
        try shared.insertRow(diag, rows.Class, relation.class, xid);
        relation.heap.create() catch |err| return storageFailure(diag, err);
        for (change.types) |t| try shared.insertRow(diag, rows.Type, t.*, xid);
        for (new.columns, 1..) |column, number| {
            var attribute: rows.Attribute = .ofType(oid, @intCast(number), column.name, c.typeOf(column.type_id).?);
            attribute.atttypmod = column.type_modifier;
            attribute.attndims = column.dimensions;
            attribute.attnotnull = column.is_not_null;
            attribute.atthasdef = column.default != null;
            try shared.insertRow(diag, rows.Attribute, attribute, xid);
            try Shared.addColumn(diag, relation, attribute);
            if (column.default) |text| {
                const default: rows.AttributeDefault = .{
                    .oid = shared.newOid(),
                    .adrelid = oid,
                    .adnum = @intCast(number),
                    .adbin = .{ .bytes = text },
                };
                try shared.insertRow(diag, rows.AttributeDefault, default, xid);
                try Shared.addDefault(diag, relation, default);
            }
        }
        return relation;
    }

    fn addChange(c: *Catalog, class: rows.Class, types: [2]rows.Type) Allocator.Error!Change {
        const shared = c.shared;
        try c.changes.ensureUnusedCapacity(shared.gpa, 1);
        const relation = try shared.newRelation(class);
        errdefer shared.freeRelation(relation);
        const composite = try shared.newType(types[0]);
        errdefer shared.freeType(composite);
        const array = try shared.newType(types[1]);
        errdefer shared.freeType(array);

        shared.lock.lockUncancelable(shared.pool.io);
        defer shared.lock.unlock(shared.pool.io);
        try shared.reserve(shared.reserved_count + 1);
        shared.reserved_count += 1;
        const change: Change = .{ .relation = relation, .types = .{ composite, array }, .created = c.tx.level(), .dropped = null };
        c.changes.appendAssumeCapacity(change);
        return change;
    }

    /// The transaction has locked the table against everybody. After an error, the transaction must
    /// be rolled back.
    pub fn dropTable(c: *Catalog, diag: *Diagnostics, relation: *Relation) SqlError!void {
        const oid = relation.class.oid;
        const row_type = c.typeOf(relation.class.reltype).?;
        const array_type = c.typeOf(row_type.typarray).?;
        try c.deleteRows(diag, rows.Class, "oid", oid);
        try c.deleteRows(diag, rows.AttributeDefault, "adrelid", oid);
        try c.deleteRows(diag, rows.Attribute, "attrelid", oid);
        try c.deleteRows(diag, rows.Type, "oid", row_type.oid);
        try c.deleteRows(diag, rows.Type, "oid", array_type.oid);
        for (c.changes.items) |*change| if (change.relation == relation) {
            change.dropped = c.tx.level();
            return;
        };
        c.changes.append(c.shared.gpa, .{
            .relation = relation,
            .types = .{ @constCast(row_type), @constCast(array_type) },
            .created = null,
            .dropped = c.tx.level(),
        }) catch return diag.outOfMemory();
    }

    /// Deletes all rows with this value.
    fn deleteRows(c: *Catalog, diag: *Diagnostics, comptime Row: type, comptime field: []const u8, value: Oid) SqlError!void {
        const xid = try c.tx.xid(diag);
        const heap = c.shared.catalogHeap(Row);
        var scan = heap.scan(null) catch |err| return storageFailure(diag, err);
        while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
            const row = rows.decode(Row, item.bytes) catch return corrupt(diag, Row);
            if (@field(row, field) != value) continue;
            // Nobody else changes these, so only what was deleted before can be in the way.
            _ = heap.mark(c.tx, xid, item.id, null, .for_update) catch |err| return storageFailure(diag, err);
        }
    }

    /// Underscores are added until the name is free. It is locked.
    fn arrayTypeName(c: *Catalog, arena: Allocator, diag: *Diagnostics, namespace: Oid, name: []const u8) SqlError![]const u8 {
        var underscores: usize = 1;
        while (true) : (underscores += 1) {
            const full = arena.alloc(u8, underscores + name.len) catch return diag.outOfMemory();
            @memset(full[0..underscores], '_');
            @memcpy(full[underscores..], name);
            const cut = full[0..@min(full.len, 63)];
            try c.tx.lockName(diag, namespace, cut);
            if (c.findType(namespace, cut) == null) return cut;
        }
    }

    // Called by the transaction

    /// Shows the changes to everybody. They are durable already, so nothing can fail here.
    pub fn commit(c: *Catalog) void {
        if (c.changes.items.len == 0) return;
        const shared = c.shared;
        const now = c.tx.transactions.nextXid();
        {
            shared.lock.lockUncancelable(shared.pool.io);
            defer shared.lock.unlock(shared.pool.io);
            // Names that were dropped may be in use again.
            for (c.changes.items) |change| if (change.created == null) {
                const class = &change.relation.class;
                _ = shared.relations.remove(class.oid);
                _ = shared.relations_by_name.remove(.{ .namespace = class.relnamespace, .name = class.relname });
                for (change.types) |t| {
                    _ = shared.types.remove(t.oid);
                    _ = shared.types_by_name.remove(.{ .namespace = t.typnamespace, .name = t.typname });
                }
            };
            for (c.changes.items) |change| if (change.created != null) {
                shared.reserved_count -= 1;
                if (change.dropped != null) continue;
                shared.putRelation(change.relation);
                for (change.types) |t| shared.putType(t);
            };
        }
        // If this fails, the files stay until the next start after a crash.
        for (c.changes.items) |change| if (change.dropped != null) change.relation.heap.drop() catch {};

        shared.lock.lockUncancelable(shared.pool.io);
        defer shared.lock.unlock(shared.pool.io);
        for (c.changes.items) |change| if (change.dropped != null) {
            const relation = change.relation;
            relation.dropped_at = now;
            relation.dropped_types = change.types;
            relation.next_dropped = shared.dropped;
            shared.dropped = relation;
        };
        shared.freeDropped(c.tx.transactions.horizon());
        c.changes.clearRetainingCapacity();
    }

    /// Takes back what was done with this many savepoints or more.
    pub fn rollback(c: *Catalog, level: u32) void {
        const shared = c.shared;
        var kept: usize = 0;
        for (c.changes.items) |found| {
            var change = found;
            if (change.dropped) |at| if (at >= level) {
                change.dropped = null;
            };
            if (change.created) |at| if (at >= level) {
                change.relation.heap.drop() catch {};
                for (change.types) |t| shared.freeType(t);
                shared.freeRelation(change.relation);
                shared.lock.lockUncancelable(shared.pool.io);
                defer shared.lock.unlock(shared.pool.io);
                shared.reserved_count -= 1;
                continue;
            };
            if (change.created == null and change.dropped == null) continue;
            c.changes.items[kept] = change;
            kept += 1;
        }
        c.changes.shrinkRetainingCapacity(kept);
    }

    /// Changes with more savepoints now count as made with this many.
    pub fn lowerLevel(c: *Catalog, level: u32) void {
        for (c.changes.items) |*change| {
            if (change.created) |*at| at.* = @min(at.*, level);
            if (change.dropped) |*at| at.* = @min(at.*, level);
        }
    }
};

/// The copy in memory.
pub const Shared = struct {
    gpa: Allocator,
    pool: *BufferPool,
    /// Owns the schemas.
    arena: std.heap.ArenaAllocator,
    namespaces: std.ArrayList(rows.Namespace) = .empty,
    types: std.AutoHashMapUnmanaged(Oid, *rows.Type) = .empty,
    types_by_name: NameMap(*rows.Type) = .empty,
    relations: std.AutoHashMapUnmanaged(Oid, *Relation) = .empty,
    relations_by_name: NameMap(*Relation) = .empty,
    /// For the maps.
    lock: Io.RwLock = .init,
    /// How many relations transactions have created but not committed. There is room for them.
    reserved_count: u32 = 0,
    /// Relations that were dropped, but that statements may still be looking at.
    dropped: ?*Relation = null,
    next_oid: std.atomic.Value(Oid) = .init(rows.first_user_oid),

    /// Empty until `load`.
    pub fn init(gpa: Allocator, pool: *BufferPool) Shared {
        return .{ .gpa = gpa, .pool = pool, .arena = .init(gpa) };
    }

    pub fn deinit(c: *Shared) void {
        var types = c.types.valueIterator();
        while (types.next()) |t| c.freeType(t.*);
        var relations = c.relations.valueIterator();
        while (relations.next()) |r| c.freeRelation(r.*);
        c.freeDropped(std.math.maxInt(Xid));
        c.types.deinit(c.gpa);
        c.types_by_name.deinit(c.gpa);
        c.relations.deinit(c.gpa);
        c.relations_by_name.deinit(c.gpa);
        c.arena.deinit();
        c.* = undefined;
    }

    fn newOid(c: *Shared) Oid {
        return c.next_oid.fetchAdd(1, .monotonic);
    }

    fn catalogHeap(c: *Shared, comptime Row: type) Heap {
        return .init(c.pool, Row.table.oid);
    }

    fn insertRow(c: *Shared, diag: *Diagnostics, comptime Row: type, row: Row, xid: Xid) SqlError!void {
        var buffer: [max_item_len]u8 = undefined;
        const bytes = rows.encode(Row, row, xid, &buffer) catch |err| return storageFailure(diag, err);
        _ = c.catalogHeap(Row).insert(bytes) catch |err| return storageFailure(diag, err);
    }

    /// Frees what was dropped before `horizon`.
    fn freeDropped(c: *Shared, horizon: Xid) void {
        var link = &c.dropped;
        while (link.*) |relation| {
            if (relation.dropped_at >= horizon) {
                link = &relation.next_dropped;
                continue;
            }
            link.* = relation.next_dropped;
            for (relation.dropped_types) |t| c.freeType(t);
            c.freeRelation(relation);
        }
    }

    /// Makes room for more entries.
    fn reserve(c: *Shared, relation_count: u32) Allocator.Error!void {
        try c.relations.ensureUnusedCapacity(c.gpa, relation_count);
        try c.relations_by_name.ensureUnusedCapacity(c.gpa, relation_count);
        try c.types.ensureUnusedCapacity(c.gpa, 2 * relation_count);
        try c.types_by_name.ensureUnusedCapacity(c.gpa, 2 * relation_count);
    }

    fn putType(c: *Shared, t: *rows.Type) void {
        c.types.putAssumeCapacityNoClobber(t.oid, t);
        c.types_by_name.putAssumeCapacityNoClobber(.{ .namespace = t.typnamespace, .name = t.typname }, t);
    }

    fn putRelation(c: *Shared, relation: *Relation) void {
        const class = &relation.class;
        c.relations.putAssumeCapacityNoClobber(class.oid, relation);
        c.relations_by_name.putAssumeCapacityNoClobber(.{ .namespace = class.relnamespace, .name = class.relname }, relation);
    }

    fn newType(c: *Shared, row: rows.Type) Allocator.Error!*rows.Type {
        const t = try c.gpa.create(rows.Type);
        errdefer c.gpa.destroy(t);
        t.* = row;
        t.typname = try c.gpa.dupe(u8, row.typname);
        // Nothing creates types with these yet.
        t.typdefault = null;
        t.typdefaultbin = null;
        t.typacl = null;
        return t;
    }

    fn freeType(c: *Shared, t: *rows.Type) void {
        c.gpa.free(t.typname);
        c.gpa.destroy(t);
    }

    fn freeRelation(c: *Shared, relation: *Relation) void {
        relation.arena.deinit();
        c.gpa.destroy(relation);
    }

    /// The columns are still missing.
    fn newRelation(c: *Shared, class: rows.Class) Allocator.Error!*Relation {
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

    fn sawOid(c: *Shared, oid: Oid) void {
        _ = c.next_oid.fetchMax(oid + 1, .monotonic);
    }

    // Startup

    /// Creates the catalogs in an empty store. They are not loaded.
    pub fn bootstrap(c: *Shared, diag: *Diagnostics) SqlError!void {
        inline for (rows.all) |Row| c.catalogHeap(Row).create() catch |err| return storageFailure(diag, err);

        for ([_]struct { Oid, []const u8 }{
            .{ rows.catalog_namespace, "pg_catalog" },
            .{ rows.toast_namespace, "pg_toast" },
            .{ rows.public_namespace, "public" },
        }) |namespace| try c.insertRow(diag, rows.Namespace, .{ .oid = namespace[0], .nspname = namespace[1] }, bootstrap_xid);

        for (&builtins.types) |*t| try c.insertRow(diag, rows.Type, builtinType(t), bootstrap_xid);
        inline for (rows.all) |Row| {
            const table = Row.table;
            const composite: rows.Type = .composite(table.row_type, table.row_array_type, table.name, rows.catalog_namespace, table.oid);
            try c.insertRow(diag, rows.Type, composite, bootstrap_xid);
            try c.insertRow(diag, rows.Type, .arrayOf(composite, table.row_array_type, "_" ++ table.name), bootstrap_xid);

            const columns = comptime rows.columns(Row);
            try c.insertRow(diag, rows.Class, .{
                .oid = table.oid,
                .relname = table.name,
                .relnamespace = rows.catalog_namespace,
                .reltype = table.row_type,
                .relfilenode = table.oid,
                .relnatts = columns.len,
                .relreplident = 'n',
            }, bootstrap_xid);
            for (columns, 1..) |column, number| {
                const t = for (&builtins.types) |*t| {
                    if (t.oid == column.type_id) break builtinType(t);
                } else unreachable;
                var attribute: rows.Attribute = .ofType(table.oid, @intCast(number), column.name, &t);
                attribute.attnotnull = !column.is_nullable;
                attribute.attcollation = column.collation;
                try c.insertRow(diag, rows.Attribute, attribute, bootstrap_xid);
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
    pub fn load(c: *Shared, diag: *Diagnostics, transactions: *Transactions) SqlError!void {
        // Tables come before their columns, and those before the default values.
        inline for (.{ rows.Namespace, rows.Type, rows.Class, rows.Attribute, rows.AttributeDefault }) |Row| {
            var scan = c.catalogHeap(Row).scan(null) catch |err| return storageFailure(diag, err);
            while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
                const row = rows.decode(Row, item.bytes) catch return corrupt(diag, Row);
                const header = Header.decode(item.bytes) catch return corrupt(diag, Row);
                // Old numbers are not used again, as long as something has them.
                if (@hasField(Row, "oid")) c.sawOid(row.oid);
                if (transactions.isLive(header)) try c.loadRow(diag, Row, row);
            }
        }
        var relations = c.relations.valueIterator();
        while (relations.next()) |relation| for (relation.*.columns) |column| {
            if (column.attnum == 0) return corrupt(diag, rows.Attribute);
        };
    }

    /// Removes what transactions left that a crash interrupted, or that it kept from removing the
    /// files of their tables. Called before `load`.
    pub fn removeLeftovers(c: *Shared, diag: *Diagnostics, transactions: *Transactions) SqlError!void {
        var scan = c.catalogHeap(rows.Class).scan(null) catch |err| return storageFailure(diag, err);
        while (scan.next() catch |err| return storageFailure(diag, err)) |item| {
            const class = rows.decode(rows.Class, item.bytes) catch return corrupt(diag, rows.Class);
            const header = Header.decode(item.bytes) catch return corrupt(diag, rows.Class);
            if (transactions.isLive(header)) continue;
            const heap: Heap = .init(c.pool, class.relfilenode);
            const has_file = c.pool.store.exists(heap.relation) catch |err| return storageFailure(diag, err);
            if (has_file) heap.drop() catch |err| return storageFailure(diag, err);
        }
        // Until the files are gone, these rows are all that is known of them.
        inline for (rows.all) |Row| _ = c.catalogHeap(Row).vacuum(transactions) catch |err| return storageFailure(diag, err);
    }

    fn loadRow(c: *Shared, diag: *Diagnostics, comptime Row: type, row: Row) SqlError!void {
        switch (Row) {
            rows.Namespace => {
                var copy = row;
                copy.nspname = c.arena.allocator().dupe(u8, row.nspname) catch return diag.outOfMemory();
                copy.nspacl = null;
                c.namespaces.append(c.arena.allocator(), copy) catch return diag.outOfMemory();
            },
            rows.Type => {
                c.reserve(1) catch return diag.outOfMemory();
                const name: QualifiedName = .{ .namespace = row.typnamespace, .name = row.typname };
                if (c.types.contains(row.oid) or c.types_by_name.contains(name)) return corrupt(diag, Row);
                c.putType(c.newType(row) catch return diag.outOfMemory());
            },
            rows.Class => {
                c.reserve(1) catch return diag.outOfMemory();
                const name: QualifiedName = .{ .namespace = row.relnamespace, .name = row.relname };
                if (c.relations.contains(row.oid) or c.relations_by_name.contains(name)) return corrupt(diag, Row);
                c.putRelation(c.newRelation(row) catch return diag.outOfMemory());
            },
            rows.Attribute => try addColumn(diag, c.relations.get(row.attrelid) orelse return corrupt(diag, Row), row),
            rows.AttributeDefault => {
                try addDefault(diag, c.relations.get(row.adrelid) orelse return corrupt(diag, Row), row);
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
const Interrupt = @import("interrupt.zig").Interrupt;
const Locks = @import("locks.zig").Locks;
const MemoryPageStore = @import("page_store.zig").MemoryPageStore;

/// A new database in memory with a session in a transaction, for tests.
pub const Fixture = struct {
    memory: MemoryPageStore,
    pool: BufferPool,
    diag: Diagnostics,
    transactions: Transactions,
    locks: Locks,
    shared: Shared,
    interrupt: Interrupt,
    tx: Transaction,

    pub fn init(f: *Fixture) !void {
        f.memory = .init(testing.allocator, testing.io);
        f.pool = try .init(testing.allocator, testing.io, f.memory.store(), 16);
        f.diag = .init(testing.allocator);
        f.transactions = .init(testing.io, testing.allocator, null);
        f.locks = .init(testing.io, testing.allocator);
        f.interrupt = .{ .io = testing.io };
        f.shared = .init(testing.allocator, &f.pool);
        try f.shared.bootstrap(&f.diag);
        try f.shared.load(&f.diag, &f.transactions);
        f.tx.init(testing.allocator, &f.shared, &f.transactions, &f.locks, &f.interrupt, 1);
        try f.tx.startStatement(&f.diag);
    }

    /// Goes on with the next statement.
    pub fn next(f: *Fixture) !void {
        f.tx.endStatement();
        try f.tx.startStatement(&f.diag);
    }

    fn reload(f: *Fixture) !void {
        f.shared.deinit();
        f.shared = .init(testing.allocator, &f.pool);
        try f.shared.load(&f.diag, &f.transactions);
    }

    pub fn deinit(f: *Fixture) void {
        f.tx.deinit();
        f.shared.deinit();
        f.locks.deinit();
        f.transactions.deinit();
        f.diag.deinit();
        f.pool.deinit();
        f.memory.deinit();
    }

    fn rowCount(f: *Fixture, relation: *const Relation) !usize {
        var scan = try relation.heap.scan(&f.tx.snapshot);
        var count: usize = 0;
        while (try scan.next()) |_| count += 1;
        return count;
    }
};

test "a new database describes its own catalogs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.tx.catalog;
    const shared = &f.shared;
    try testing.expectEqual(rows.all.len, shared.relations.count());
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
    try testing.expectEqual(column_count, f.rowCount(shared.relations.get(rows.Attribute.table.oid).?));
    try testing.expectEqual(shared.types.count(), f.rowCount(shared.relations.get(rows.Type.table.oid).?));
    try testing.expectEqual(23, c.findType(rows.catalog_namespace, "int4").?.oid);
    var types = shared.types.valueIterator();
    while (types.next()) |t| {
        if (t.*.typarray != 0) try testing.expectEqual(t.*.oid, c.typeOf(t.*.typarray).?.typelem);
    }
}

test "tables come and go" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.tx.catalog;
    const type_count = f.shared.types.count();
    const columns = [_]NewColumn{
        .{ .name = "id", .type_id = 23, .is_not_null = true },
        .{ .name = "name", .type_id = 1043, .type_modifier = 14, .default = "'x'" },
    };
    for ([_][]const u8{ "_a", "a", "b" }) |name| {
        _ = try c.createTable(&f.diag, .{ .namespace = rows.public_namespace, .name = name, .columns = &columns });
    }
    // Nobody else sees them before the end.
    try testing.expectEqual(type_count, f.shared.types.count());
    try testing.expect(c.findRelation(rows.public_namespace, "a") != null);
    try f.tx.commit(&f.diag);
    const before = f.shared.next_oid.raw;
    try f.reload();
    try testing.expectEqual(before, f.shared.next_oid.raw);
    try f.tx.startStatement(&f.diag);

    const a = c.findRelation(rows.public_namespace, "a").?;
    try testing.expectEqual(2, a.columns.len);
    try testing.expect(a.columns[0].attnotnull);
    try testing.expectEqualStrings("name", a.columns[1].attname);
    try testing.expectEqual(14, a.columns[1].atttypmod);
    try testing.expectEqualStrings("'x'", a.defaults[1].?);
    try testing.expectEqual(null, a.defaults[0]);
    // `_a` was taken.
    try testing.expectEqualStrings("___a", c.typeOf(c.typeOf(a.class.reltype).?.typarray).?.typname);

    for ([_][]const u8{ "a", "_a", "b" }) |name| {
        try c.dropTable(&f.diag, c.findRelation(rows.public_namespace, name).?);
    }
    try testing.expectEqual(null, c.findRelation(rows.public_namespace, "a"));
    try testing.expectEqual(null, c.findType(rows.public_namespace, "a"));
    try testing.expect(f.shared.relations_by_name.contains(.{ .namespace = rows.public_namespace, .name = "a" }));
    try f.tx.commit(&f.diag);
    try testing.expectEqual(type_count, f.shared.types.count());
    try f.reload();
    try testing.expectEqual(type_count, f.shared.types.count());
    try testing.expectEqual(rows.all.len, f.shared.relations.count());
}

test "tables follow savepoints" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const c = &f.tx.catalog;
    const columns = [_]NewColumn{.{ .name = "id", .type_id = 23 }};
    const create = struct {
        fn create(fixture: *Fixture, name: []const u8) !*Relation {
            return fixture.tx.catalog.createTable(&fixture.diag, .{ .namespace = rows.public_namespace, .name = name, .columns = &columns });
        }
    }.create;
    const first = try create(&f, "a");
    try f.next();
    try f.tx.savepoint(&f.diag);
    try c.dropTable(&f.diag, first);
    try f.next();
    const second = try create(&f, "a");
    try testing.expectEqual(second, c.findRelation(rows.public_namespace, "a"));
    try f.next();
    f.tx.rollbackLevel(1);
    try testing.expectEqual(first, c.findRelation(rows.public_namespace, "a"));

    // A savepoint that was released goes with the one around it.
    try f.tx.savepoint(&f.diag);
    _ = try create(&f, "b");
    f.tx.releaseTo(1);
    try testing.expect(c.findRelation(rows.public_namespace, "b") != null);
    f.tx.rollbackLevel(1);
    try testing.expectEqual(null, c.findRelation(rows.public_namespace, "b"));
    try f.tx.commit(&f.diag);

    try f.reload();
    try testing.expectEqual(rows.all.len + 1, f.shared.relations.count());
    try testing.expectEqual(0, f.shared.reserved_count);
    try f.tx.startStatement(&f.diag);
    try testing.expectEqual(1, c.findRelation(rows.public_namespace, "a").?.columns.len);
}
