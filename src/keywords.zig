//! SQL keywords, in the four classes PostgreSQL gives them.

const std = @import("std");

pub const Class = enum {
    /// May name anything.
    unreserved,
    /// May name anything but a function or type.
    column_name,
    /// May name only a function or type.
    type_function_name,
    /// Must be quoted to be a name.
    reserved,
};

const unreserved =
    \\abort absent absolute access action add admin after aggregate also alter always asensitive
    \\assertion assignment at atomic attach attribute backward before begin breadth by cache call
    \\called cascade cascaded catalog chain characteristics checkpoint class close cluster columns
    \\comment comments commit committed compression conditional configuration conflict connection
    \\constraints content continue conversion copy cost csv cube current cursor cycle data database
    \\day deallocate declare defaults deferred definer delete delimiter delimiters depends depth
    \\detach dictionary disable discard document domain double drop each empty enable encoding
    \\encrypted enum error escape event exclude excluding exclusive execute explain expression
    \\extension external family filter finalize first following force format forward function
    \\functions generated global granted groups handler header hold hour identity if immediate
    \\immutable implicit import include including increment indent index indexes inherit inherits
    \\inline input insensitive insert instead invoker isolation keep key keys label language large
    \\last leakproof level listen load local location lock locked logged mapping match matched
    \\materialized maxvalue merge method minute minvalue mode month move name names nested new next
    \\nfc nfd nfkc nfkd no normalized nothing notify nowait nulls object of off oids old omit
    \\operator option options ordinality others over overriding owned owner parallel parameter
    \\parser partial partition passing password path plan plans policy preceding prepare prepared
    \\preserve prior privileges procedural procedure procedures program publication quote quotes
    \\range read reassign recursive ref referencing refresh reindex relative release rename
    \\repeatable replace replica reset restart restrict return returns revoke role rollback rollup
    \\routine routines rows rule savepoint scalar schema schemas scroll search second security
    \\sequence sequences serializable server session set sets share show simple skip snapshot source
    \\sql stable standalone start statement statistics stdin stdout storage stored strict string strip
    \\subscription support sysid system tables tablespace target temp template temporary text ties
    \\transaction transform trigger truncate trusted type types uescape unbounded uncommitted
    \\unconditional unencrypted unknown unlisten unlogged until update vacuum valid validate
    \\validator value varying version view views volatile whitespace within without work wrapper
    \\write xml year yes zone
;

const column_name =
    \\between bigint bit boolean char character coalesce dec decimal exists extract float greatest
    \\grouping inout int integer interval json json_array json_arrayagg json_exists json_object
    \\json_objectagg json_query json_scalar json_serialize json_table json_value least merge_action
    \\national nchar none normalize nullif numeric out overlay position precision real row setof
    \\smallint substring time timestamp treat trim values varchar xmlattributes xmlconcat xmlelement
    \\xmlexists xmlforest xmlnamespaces xmlparse xmlpi xmlroot xmlserialize xmltable
;

const type_function_name =
    \\authorization binary collation concurrently cross current_schema freeze full ilike inner is
    \\isnull join left like natural notnull outer overlaps right similar tablesample verbose
;

const reserved =
    \\all analyse analyze and any array as asc asymmetric both case cast check collate column
    \\constraint create current_catalog current_date current_role current_time current_timestamp
    \\current_user default deferrable desc distinct do else end except false fetch for foreign from
    \\grant group having in initially intersect into lateral leading limit localtime localtimestamp
    \\not null offset on only or order placing primary references returning select session_user some
    \\symmetric system_user table then to trailing true union unique user using variadic when where
    \\window with
;

const Entry = struct { []const u8, Class };

const map: std.StaticStringMap(Class) = .initComptime(entries: {
    @setEvalBranchQuota(200_000);
    var entries: []const Entry = &.{};
    for (.{
        .{ unreserved, Class.unreserved },
        .{ column_name, Class.column_name },
        .{ type_function_name, Class.type_function_name },
        .{ reserved, Class.reserved },
    }) |group| {
        var words = std.mem.tokenizeAny(u8, group[0], " \n");
        while (words.next()) |word| entries = entries ++ &[_]Entry{.{ word, group[1] }};
    }
    break :entries entries;
});

/// The class of a word in lower case, or null if it is no keyword.
pub fn classOf(word: []const u8) ?Class {
    return map.get(word);
}

/// Writes a name so that SQL reads it back the same, with quotes only when it needs them.
pub fn writeName(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    const is_plain = name.len > 0 and !std.ascii.isDigit(name[0]) and name[0] != '$' and for (name) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '$') break false;
    } else true;
    if (is_plain and (classOf(name) orelse .unreserved) == .unreserved) return w.writeAll(name);
    try w.writeByte('"');
    for (name) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

test "classes" {
    try std.testing.expectEqual(Class.reserved, classOf("select"));
    try std.testing.expectEqual(Class.unreserved, classOf("zone"));
    try std.testing.expectEqual(Class.column_name, classOf("between"));
    try std.testing.expectEqual(Class.type_function_name, classOf("left"));
    try std.testing.expectEqual(null, classOf("customer"));
}

test "names are quoted when they need it" {
    const cases = [_][2][]const u8{
        .{ "a_1", "a_1" }, .{ "B c", "\"B c\"" }, .{ "select", "\"select\"" }, .{ "a\"b", "\"a\"\"b\"" }, .{ "1a", "\"1a\"" }, .{ "", "\"\"" },
    };
    for (cases) |case| {
        var buffer: [32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try writeName(&w, case[0]);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}
