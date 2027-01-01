//! Tests of the whole grammar.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const deparser = @import("deparser.zig");
const parser = @import("parser.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const SqlState = @import("diag.zig").SqlState;
const testing = std.testing;

const Fixture = struct {
    diag: Diagnostics,
    arena: std.heap.ArenaAllocator,

    fn init() Fixture {
        return .{ .diag = .init(testing.allocator), .arena = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.diag.deinit();
        f.arena.deinit();
    }

    fn parse(f: *Fixture, source: []const u8) ![]const ast.Statement {
        return parser.parse(&f.diag, f.arena.allocator(), source) catch |err| {
            const report = f.diag.report.?;
            std.debug.print("{s}\n  {s} at {?d}\n", .{ source, report.message, report.position });
            return err;
        };
    }

    fn expr(f: *Fixture, source: []const u8) !ast.Expr {
        return parser.parseExpression(&f.diag, f.arena.allocator(), source) catch |err| {
            const report = f.diag.report.?;
            std.debug.print("{s}\n  {s} at {?d}\n", .{ source, report.message, report.position });
            return err;
        };
    }
};

fn expectSame(a: []const u8, b: []const u8) !void {
    var f: Fixture = .init();
    defer f.deinit();
    if (!ast.eql(try f.expr(a), try f.expr(b))) {
        std.debug.print("these differ:\n  {s}\n  {s}\n", .{ a, b });
        return error.TestUnexpectedResult;
    }
}

fn expectDifferent(a: []const u8, b: []const u8) !void {
    var f: Fixture = .init();
    defer f.deinit();
    if (ast.eql(try f.expr(a), try f.expr(b))) {
        std.debug.print("these are the same:\n  {s}\n  {s}\n", .{ a, b });
        return error.TestUnexpectedResult;
    }
}

fn expectFailure(source: []const u8, state: SqlState, position: ?u32, message: ?[]const u8) !void {
    var f: Fixture = .init();
    defer f.deinit();
    if (parser.parse(&f.diag, f.arena.allocator(), source)) |_| {
        std.debug.print("no error: {s}\n", .{source});
        return error.TestUnexpectedResult;
    } else |_| {}
    const report = f.diag.report.?;
    errdefer std.debug.print("{s}\n  {s} at {?d}\n", .{ source, report.message, report.position });
    try testing.expectEqual(state, report.state);
    if (position) |p| try testing.expectEqual(p, report.position.?);
    if (message) |m| try testing.expectEqualStrings(m, report.message);
}

test "operators bind as in PostgreSQL" {
    const pairs = [_][2][]const u8{
        .{ "1 + 2 * 3", "1 + (2 * 3)" },
        .{ "1 - 2 - 3", "(1 - 2) - 3" },
        .{ "2 ^ 3 ^ 4", "(2 ^ 3) ^ 4" },
        .{ "-2 ^ 2", "(-2) ^ 2" },
        .{ "- a.b * c", "(- a.b) * c" },
        .{ "-a::int", "-(a::int)" },
        .{ "a || b + c", "a || (b + c)" },
        .{ "a || b || c", "(a || b) || c" },
        .{ "a -> 'x' = b", "(a -> 'x') = b" },
        .{ "a = b and c < d or e", "((a = b) and (c < d)) or e" },
        .{ "not a = b", "not (a = b)" },
        .{ "not a and b", "(not a) and b" },
        .{ "a and b and c", "a and b and c" },
        .{ "a = b is null", "(a = b) is null" },
        .{ "a + 1 is not null", "(a + 1) is not null" },
        .{ "a between 1 and 2 and b", "(a between 1 and 2) and b" },
        .{ "a between 1 + 1 and 2 * 2", "a between (1 + 1) and (2 * 2)" },
        .{ "a not between 1 and 2 or b", "(a not between 1 and 2) or b" },
        .{ "a like b || c", "a like (b || c)" },
        .{ "a not like b and c", "(a not like b) and c" },
        .{ "a in (1, 2) = b", "(a in (1, 2)) = b" },
        .{ "a is distinct from b + 1", "a is distinct from (b + 1)" },
        .{ "a collate \"C\" || b", "(a collate \"C\") || b" },
        .{ "a at time zone 'x' + b", "(a at time zone 'x') + b" },
        .{ "a isnull", "a is null" },
        .{ "a notnull", "a is not null" },
        .{ "a != b", "a <> b" },
        .{ "a operator(pg_catalog.+) b * c", "a operator(pg_catalog.+) (b * c)" },
        .{ "a::int[]", "cast(a as int[])" },
        .{ "int '4'", "'4'::int" },
        .{ "a.b[1].c", "((a.b)[1]).c" },
        .{ "@ a + b", "@ (a + b)" },
    };
    for (pairs) |pair| try expectSame(pair[0], pair[1]);

    try expectDifferent("(1 + 2) * 3", "1 + 2 * 3");
    try expectDifferent("a is null", "a is not null");
    try expectDifferent("a", "b");
    try expectDifferent("a - (b - c)", "a - b - c");
}

test "functions with their own grammar" {
    const pairs = [_][2][]const u8{
        .{ "extract(year from d)", "pg_catalog.extract('year', d)" },
        .{ "position('a' in b)", "pg_catalog.position(b, 'a')" },
        .{ "substring(a from 2 for 3)", "pg_catalog.substring(a, 2, 3)" },
        .{ "substring(a for 3)", "pg_catalog.substring(a, 1, 3)" },
        .{ "substring(a, 2)", "pg_catalog.substring(a, 2)" },
        .{ "overlay(a placing b from 2 for 3)", "pg_catalog.overlay(a, b, 2, 3)" },
        .{ "trim(a)", "pg_catalog.btrim(a)" },
        .{ "trim(leading 'x' from a)", "pg_catalog.ltrim(a, 'x')" },
        .{ "trim(trailing from a)", "pg_catalog.rtrim(a)" },
        .{ "a at time zone 'UTC'", "pg_catalog.timezone('UTC', a)" },
    };
    for (pairs) |pair| try expectSame(pair[0], pair[1]);
}

const accepted = [_][]const u8{
    // Queries
    "select",
    "select 1",
    "select *, t.*, a as b, c d, 1 \"x\" from t",
    "select 'a'\n 'b'",
    "select 'it''s', E'a\\n', $$x$$, B'01', X'ff', 1.5, .5, 1e10, $1",
    "select distinct a from t",
    "select distinct on (a, b) a from t",
    "select all a from only t",
    "select a from s.t as x (p, q) where a > 1 group by a having count(*) > 1 order by a desc nulls last, b using < limit 5 offset 2",
    "select a from t fetch first 3 rows only",
    "select a from t order by a offset 1 row fetch next row with ties",
    "select a from t limit all",
    "select a into temp x from t",
    "select 1 union select 2 union all select 3 intersect select 4 except select 5 order by 1",
    "(select 1) union (select 2 order by 1 limit 1)",
    "((select 1))",
    "select ((select 1) union select 2)",
    "select ((select 1) + 2)",
    "select (((select 1)))",
    "values (1, 2), (3, default)",
    "table t",
    "select * from a, b join c on a.x = c.x left join d using (x, y) as j natural full join e cross join f",
    "select * from (a join b on true) join c on true",
    "select * from ((a join b on true))",
    "select * from a join b join c on true on false",
    "select * from (select 1) as q (x), lateral (select 2) r",
    "select * from (select 1)",
    "select * from (values (1), (2)) v",
    "select * from ((select 1) union select 2) q",
    "select * from generate_series(1, 3) with ordinality as g (v, n)",
    "select * from f() as (a int, b text), g(1) as t (a int)",
    "select * from rows from (f(1), g(2)) with ordinality",
    "select * from t tablesample bernoulli (10) repeatable (1)",
    "select * from t for update of t nowait for share skip locked",
    "select * from t for no key update for key share",
    "with a as (select 1), b (x) as materialized (select 2) select * from a, b",
    "with recursive t (n) as (values (1) union all select n + 1 from t where n < 5) select * from t",
    "with recursive t (n) as (select 1) search depth first by n set o cycle n set c to true default false using p select * from t",
    "with x as (insert into t values (1) returning *) select * from x",
    "with x as (select 1) insert into t select * from x",
    "with x as (select 1) update t set a = 1",
    "with x as (select 1) delete from t",
    "select a from t group by rollup (a, b), cube (a, (b, c)), grouping sets ((a), (), rollup (b)), ()",
    "select a from t group by distinct a, b",
    "select grouping(a, b) from t group by a, b",
    // Expressions
    "select case when a then 1 else 2 end, case a when 1 then 2 end",
    "select coalesce(a, b), nullif(a, b), greatest(1, 2), least(1, 2)",
    "select a in (1), a not in (select 1), a = any (array[1]), a <> all (select 1), a like any (array['x'])",
    "select exists (select 1), not exists (select 1), array(select 1), array[1, 2], array[[1], [2]], array[]::int[]",
    "select row(1, 2), row(), (1, 2), (1, 2) = (3, 4), (a, b) in (select 1, 2), (1, 2) is not null",
    "select a[1], a[1:2], a[:2], a[1:], a[:], (f(x)).y, (f(x)).*, (a).b.c, $1[1], $1.f",
    "select a is true, a is not false, a is unknown, a is not distinct from b",
    "select a like 'x' escape '!', a not ilike 'y', a similar to 'z', a ~ 'b', a !~* 'c'",
    "select count(*), count(distinct a), sum(a order by b) filter (where c), f(variadic a), f(a => 1, b := 2), f()",
    "select rank() over (partition by a order by b), sum(a) over w, sum(a) over (w rows between 1 preceding and current row exclude ties) from t window w as (partition by c)",
    "select sum(a) over (range unbounded preceding), sum(a) over (groups between unbounded preceding and unbounded following)",
    "select percentile_cont(0.5) within group (order by a) from t",
    "select current_date, current_timestamp(3), localtime, current_user, session_user, user, current_schema, current_catalog",
    "select interval '1 day', interval '1' year, interval(3) '1 s', timestamp with time zone 'now', date '2020-01-01', time(3) '10:00', double precision '1', numeric(10, 2) '1'",
    "select a::varchar(10), a::character varying, a::double precision, a::timestamp(3) without time zone, a::bit varying(3), a::s.t[], a::int array, a::interval day to second(3), a::float(10)",
    "select extract(epoch from now()), normalize(a, nfc), collation for (a), a is null and b is not null",
    "select \"select\", \"A b\".\"c\"",
    "select a.b.c.d, value, name, type, year, zone from t",
    "select 1 + -1, - - 1, +1, 2*-3, a@>b, a <-> b, @-5",
    // DML
    "insert into t values (1, 'a'), (2, default)",
    "insert into s.t as x (a, b.c, d[1]) select 1, 2, 3",
    "insert into t default values returning a, b as c",
    "insert into t (a) overriding system value values (1)",
    "insert into t (select 1)",
    "insert into t (a) (select 1)",
    "insert into t values (1) on conflict do nothing",
    "insert into t values (1) on conflict (a, lower(b)) where a > 1 do update set a = excluded.a, (b, c) = (1, 2) where t.a < 3 returning *",
    "insert into t values (1) on conflict on constraint c do update set a = default",
    "update t set a = 1",
    "update only s.t as x set a = a + 1, b[1] = 2, (c, d) = (select 1, 2), (e) = row (3) from u, v where x.a = u.a returning *",
    "update t * set a = 1 where current of c",
    "delete from t",
    "delete from t as x using u where x.a = u.a returning x.*",
    "merge into t using s on t.a = s.a when matched and s.b then update set a = 1 when matched then delete when not matched then insert (a) values (1) when not matched by source then do nothing",
    // DDL
    "create table t ()",
    "create table if not exists s.t (a int, b text not null default 'x', c numeric(10, 2) check (c > 0), d int primary key, e int unique, f int references u (x) on delete cascade on update set null deferrable initially deferred)",
    "create table t (a int, constraint pk primary key (a), unique nulls not distinct (a) include (b), check (a > 1) no inherit, foreign key (a, b) references u match full on delete set null (a), exclude using gist (a with =) where (a > 1))",
    "create table t (a int generated always as identity (start 5 increment by 2), b int generated by default as identity, c int generated always as (a * 2) stored)",
    "create table t (a int default 1 + 2 not null, b text collate \"C\", c int null)",
    "create temp table t (a int) on commit drop",
    "create unlogged table t (like u including all excluding indexes) with (fillfactor = 70, autovacuum_enabled)",
    "create table t (a int) inherits (p, q)",
    "create table t (a int) partition by range (a, (b + 1), lower(c) text_ops)",
    "create table t partition of p for values from (1, minvalue) to (2, maxvalue)",
    "create table t partition of p for values in (1, 'a', null)",
    "create table t partition of p for values with (modulus 4, remainder 1)",
    "create table t partition of p default partition by hash (a)",
    "create table t as select 1",
    "create table t (a, b) as values (1, 2) with no data",
    "create materialized view v as select 1 with data",
    "refresh materialized view concurrently v with no data",
    "create index on t (a)",
    "create unique index concurrently if not exists i on only s.t using btree (a desc nulls last, lower(b) collate \"C\" text_ops, (a + b)) include (c) nulls not distinct with (fillfactor = 80) where a > 1",
    "create schema s",
    "create schema if not exists s authorization u",
    "create schema authorization current_user create table t (a int) create view v as select 1",
    "create view v as select 1",
    "create or replace temp view v (a, b) with (security_barrier = true) as select 1, 2 with local check option",
    "create recursive view v (n) as select 1",
    "create sequence s",
    "create temp sequence if not exists s as bigint increment by -1 minvalue 1 no maxvalue start with 5 cache 10 no cycle owned by t.a",
    "alter sequence if exists s restart with 5 owned by none",
    "drop table a, s.b cascade",
    "drop table if exists a restrict",
    "drop index concurrently i",
    "drop schema if exists s cascade",
    "drop view v",
    "drop materialized view v",
    "drop sequence s",
    "truncate t",
    "truncate table a, b restart identity cascade",
    "truncate only a, only (s.b), c *",
    "lock table only a, b in share mode",
    "comment on table t is 'x'",
    "comment on column t.a is null",
    "alter table t add a int not null",
    "alter table if exists only s.t add column if not exists a int, drop column b cascade, drop column if exists c, alter a set default 1, alter column a drop default, alter a set not null, alter a drop not null",
    "alter table t alter a type text collate \"C\" using a::text, alter a set data type int",
    "alter table t alter a add generated always as identity, alter a drop identity if exists, alter a drop expression, alter a set statistics 100, alter a set storage plain",
    "alter table t add constraint c check (a > 1) not valid, validate constraint c, drop constraint if exists d",
    "alter table t add primary key (a), add constraint x unique using index i",
    "alter table t rename a to b",
    "alter table t rename column a to b",
    "alter table t rename constraint a to b",
    "alter table t rename to u",
    "alter table t set schema s",
    "alter table t owner to u",
    "alter table t set (fillfactor = 70), reset (fillfactor), set logged, set unlogged",
    "alter table t enable trigger all, disable trigger x, enable row level security, no force row level security",
    "alter table t replica identity full, inherit p, no inherit q",
    "alter table t attach partition p for values from (1) to (2)",
    "alter table t detach partition p concurrently",
    "alter index i rename to j",
    "alter view v rename to w",
    // Utility
    "begin",
    "begin transaction isolation level serializable, read only, deferrable",
    "start transaction read write",
    "commit",
    "end work",
    "commit and chain",
    "rollback and no chain",
    "abort",
    "savepoint a",
    "release savepoint a",
    "release a",
    "rollback to savepoint a",
    "rollback transaction to a",
    "prepare transaction 'x'",
    "commit prepared 'x'",
    "rollback prepared 'x'",
    "set a = 1",
    "set local a.b to 'x', y",
    "set session a = default",
    "set search_path = a, \"B\"",
    "set time zone 'UTC'",
    "set time zone local",
    "set names 'utf8'",
    "set a = -1.5",
    "set a = on",
    "set transaction isolation level read committed",
    "set session characteristics as transaction read only",
    "set constraints all deferred",
    "set constraints a, s.b immediate",
    "show a",
    "show all",
    "show a.b",
    "show time zone",
    "show transaction isolation level",
    "reset a",
    "reset all",
    "explain select 1",
    "explain analyze verbose select 1",
    "explain (analyze, buffers off, format json) update t set a = 1",
    "copy t from stdin",
    "copy t (a, b) to stdout with (format csv, header, delimiter ',', force_quote (a), null '')",
    "copy (select 1) to '/tmp/x' csv header",
    "copy t from '/tmp/x' with (format binary) where a > 1",
    "vacuum",
    "vacuum full t",
    "vacuum (analyze, verbose) t (a, b), u",
    "analyze t",
    "lock table t in access exclusive mode nowait",
    "lock t",
    "checkpoint",
    "discard all",
    "prepare p (int, text) as select $1, $2",
    "prepare p as insert into t values ($1)",
    "execute p (1, 'a')",
    "execute p",
    "deallocate p",
    "deallocate prepare all",
    "declare c cursor for select 1",
    "declare c binary insensitive no scroll cursor with hold for select 1",
    "fetch c",
    "fetch next from c",
    "fetch 5 in c",
    "fetch -5 from c",
    "fetch all c",
    "fetch backward 3 from c",
    "fetch backward all from c",
    "fetch absolute -1 from c",
    "move forward 2 from c",
    "close c",
    "close all",
};

test "statements are accepted" {
    var failures: usize = 0;
    for (accepted) |source| {
        var f: Fixture = .init();
        defer f.deinit();
        const statements = f.parse(source) catch {
            failures += 1;
            continue;
        };
        try testing.expectEqual(1, statements.len);
        try testing.expectEqual(0, statements[0].pos);
        try testing.expectEqual(source.len, statements[0].end);
        try testing.expect(ast.eql(statements[0], (try f.parse(source))[0]));
    }
    try testing.expectEqual(0, failures);
}

/// Writes the tree as SQL and parses that. True if the trees are the same.
fn survivesDeparsing(diag: *Diagnostics, arena: Allocator, s: ast.Statement) !bool {
    var text: std.Io.Writer.Allocating = .init(arena);
    try deparser.statement(&text.writer, s.kind);
    const again = parser.parse(diag, arena, text.written()) catch {
        // Parentheses can make text more complex than the limit.
        if (diag.report.?.state == .statement_too_complex) return true;
        std.debug.print("does not parse: {s}\n  {s} at {?d}\n", .{ text.written(), diag.report.?.message, diag.report.?.position });
        return false;
    };
    if (again.len == 1 and ast.eql(s, again[0])) return true;
    std.debug.print("another tree: {s}\n", .{text.written()});
    return false;
}

test "deparsed statements parse to the same tree" {
    const more = [_][]const u8{
        "select (ROW(1)), $1[1].a, ((a)).b, (a.b)[1:2].c, (select 1)[1], a[b::int:c], - (- 1), (-1)::int, (-1.5) ^ 2",
        "select a::pg_catalog.bpchar, a::bpchar(3), a::pg_catalog.float4(3), a::interval(3), setof.x, a.b%type from setof",
        "select \"rollup\"(a), \"SELECT\".\"a\"\"b\", 'it''s \\ x' from t group by \"rollup\"(a), row(a, b), (a, b), ((row(a))), rollup ((row()), (a, b), row(c, d))",
        "select sum(a) over (\"rows\" order by b), sum(a) over \"rows\", sum(a) over (rows (unbounded) preceding) from t",
        "select * from (a join b on true) as j (x) join (c cross join d) using (x), lateral rows from (current_date, f(1)) as (x int collate \"C\")",
        "insert into t with a as (select 1) select * from a",
        "((select 1) union (select 2 limit 1) union all values (3)) limit 5",
        "select 1 where a = any ((select 1) union select 2) or b = all ((a))",
    };
    var failures: usize = 0;
    for (accepted ++ more) |source| {
        var f: Fixture = .init();
        defer f.deinit();
        const s = (f.parse(source) catch {
            failures += 1;
            continue;
        })[0];
        if (deparser.isSupported(s.kind) and !try survivesDeparsing(&f.diag, f.arena.allocator(), s)) failures += 1;
    }
    try testing.expectEqual(0, failures);
}

test "deparsed text" {
    const cases = [_][2][]const u8{
        .{ "a+1*2", "a + (1 * 2)" },
        .{ "cast(a as int[])", "a::integer[]" },
        .{ "a::varchar(3)::timestamp(2) with time zone", "(a::character varying(3))::timestamp(2) with time zone" },
        .{ "not a and b is not null", "(NOT a) AND (b IS NOT NULL)" },
        .{ "count ( * )", "count(*)" },
        .{ "x in (1,2) ", "x IN (1, 2)" },
    };
    for (cases) |case| {
        var f: Fixture = .init();
        defer f.deinit();
        var text: std.Io.Writer.Allocating = .init(f.arena.allocator());
        try deparser.expression(&text.writer, try f.expr(case[0]));
        try testing.expectEqualStrings(case[1], text.written());
    }
}

test "several statements" {
    var f: Fixture = .init();
    defer f.deinit();
    const source = ";; select 1 ; -- x\n begin;commit ;";
    const statements = try f.parse(source);
    try testing.expectEqual(3, statements.len);
    try testing.expectEqualStrings("select 1", source[statements[0].pos..statements[0].end]);
    try testing.expectEqualStrings("commit", source[statements[2].pos..statements[2].end]);
    try testing.expectEqual(0, (try f.parse(" /* nothing */ ")).len);
}

test "tree of a query" {
    var f: Fixture = .init();
    defer f.deinit();
    const s = (try f.parse("select a, 1 as b from s.t x where a = 2 limit 3"))[0].kind.select;
    const core = s.body.select;
    try testing.expectEqual(2, core.targets.len);
    try testing.expectEqualStrings("a", core.targets[0].expr.node.column.last());
    try testing.expectEqualStrings("b", core.targets[1].alias.?);
    try testing.expectEqualStrings("s", core.from[0].table.name.parts[0]);
    try testing.expectEqualStrings("x", core.from[0].table.alias.?.name);
    const where = core.where.?;
    try testing.expectEqual(36, where.pos);
    try testing.expectEqualStrings("=", where.node.binary.operator.name);
    try testing.expectEqualStrings("3", s.limit.?.node.integer);
}

test "set operations bind as in PostgreSQL" {
    var f: Fixture = .init();
    defer f.deinit();
    const s = (try f.parse("select 1 union select 2 intersect select 3 except select 4"))[0].kind.select;
    const except = s.body.set_operation;
    try testing.expectEqual(.except, except.kind);
    const both = except.left.body.set_operation;
    try testing.expectEqual(.@"union", both.kind);
    try testing.expectEqual(.intersect, both.right.body.set_operation.kind);
}

test "error positions" {
    try expectFailure("selec 1", .syntax_error, 1, "syntax error at or near \"selec\"");
    try expectFailure("select 1 from", .syntax_error, 14, "syntax error at end of input");
    try expectFailure("select 1 +", .syntax_error, 11, "syntax error at end of input");
    try expectFailure("select a from t where", .syntax_error, 22, "syntax error at end of input");
    try expectFailure("select 'é' from where", .syntax_error, 17, "syntax error at or near \"where\"");
    try expectFailure("select (1", .syntax_error, 10, "syntax error at end of input");
    try expectFailure("select 1 < 2 < 3", .syntax_error, 14, "syntax error at or near \"<\"");
    try expectFailure("select 1; 2", .syntax_error, 11, "syntax error at or near \"2\"");
    try expectFailure("create table t (a int,)", .syntax_error, 23, "syntax error at or near \")\"");
    try expectFailure("insert into t", .syntax_error, 14, "syntax error at end of input");
    try expectFailure("select $0", .undefined_parameter, 8, "there is no parameter $0");
    try expectFailure("select a from t select", .syntax_error, 17, null);
    try expectFailure("update t set", .syntax_error, 13, null);
    try expectFailure("drop table", .syntax_error, 11, null);
    try expectFailure("select 'a' 'b'", .syntax_error, 12, null);
}

test "grammar that is not supported says so" {
    for ([_][]const u8{
        "listen x",
        "grant select on t to u",
        "call f()",
        "do 'x'",
        "create function f() returns int as 'x' language sql",
        "create trigger x before insert on t execute function f()",
        "create extension x",
        "create role x",
        "create database x",
    }) |source| try expectFailure(source, .feature_not_supported, null, null);
}

fn repeated(arena: Allocator, before: []const u8, middle: []const u8, after: []const u8, n: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "select ");
    for (0..n) |_| try text.appendSlice(arena, before);
    try text.appendSlice(arena, middle);
    for (0..n) |_| try text.appendSlice(arena, after);
    return text.items;
}

test "deep nesting is refused, not a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const shapes = [_][3][]const u8{
        .{ "(", "1", ")" },
        .{ "- ", "a", "" },
        .{ "not ", "a", "" },
        .{ "", "1", " + 1" },
        .{ "", "a", "[1]" },
        .{ "", "a", "::int" },
        .{ "(select ", "1", ")" },
        .{ "f(", "1", ")" },
        .{ "array[", "1", "]" },
        .{ "case when ", "a", " then 1 end" },
        .{ "", "1", " union select 1" },
        .{ "", "1 from a", " join a on true" },
        .{ "1 from (select ", "1", ")" },
        .{ "1 from (", "a", ")" },
        .{ "a and (b or ", "1", ")" },
        .{ "a = ", "1", "" },
        .{ "1 group by grouping sets (", "a", ")" },
        .{ "a between ", "1", " and 1" },
    };
    for (shapes) |shape| {
        const source = try repeated(arena.allocator(), shape[0], shape[1], shape[2], 20_000);
        var f: Fixture = .init();
        defer f.deinit();
        if (parser.parse(&f.diag, f.arena.allocator(), source)) |_| {
            std.debug.print("accepted: {s}\n", .{source[0..60]});
            return error.TestUnexpectedResult;
        } else |_| {}
    }

    // Long but flat text is fine.
    for ([_][2][]const u8{ .{ "1", ", 1" }, .{ "a", " and a" }, .{ "a in (1", ", 1" } }) |shape| {
        var source = try repeated(arena.allocator(), "", shape[0], shape[1], 20_000);
        if (std.mem.endsWith(u8, shape[0], "(1")) source = try std.mem.concat(arena.allocator(), u8, &.{ source, ")" });
        var f: Fixture = .init();
        defer f.deinit();
        _ = try f.parse(source);
    }
}

test "random input does not crash" {
    var prng: std.Random.DefaultPrng = .init(20);
    const random = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    var pieces: std.ArrayList([]const u8) = .empty;
    defer pieces.deinit(testing.allocator);
    for (accepted) |source| {
        var words = std.mem.tokenizeAny(u8, source, " ");
        while (words.next()) |word| try pieces.append(testing.allocator, word);
    }
    for ([_][]const u8{ "(", ")", "[", "]", ",", ".", ";", ":", "::", "*", "=", "'", "\"", "$1", "1" }) |mark| {
        for (0..20) |_| try pieces.append(testing.allocator, mark);
    }

    for (0..30_000) |_| {
        _ = arena.reset(.retain_capacity);
        var text: std.ArrayList(u8) = .empty;
        // A valid statement with some words replaced, dropped, or added gets deeper than pure noise.
        var words = std.mem.tokenizeScalar(u8, accepted[random.uintLessThan(usize, accepted.len)], ' ');
        while (words.next()) |word| {
            const choice = random.uintLessThan(u8, 20);
            if (choice != 0) try text.appendSlice(arena.allocator(), word);
            try text.append(arena.allocator(), ' ');
            if (choice < 3) {
                try text.appendSlice(arena.allocator(), pieces.items[random.uintLessThan(usize, pieces.items.len)]);
                try text.append(arena.allocator(), ' ');
            }
        }
        errdefer std.debug.print("{s}\n", .{text.items});
        if (parser.parse(&diag, arena.allocator(), text.items)) |statements| {
            for (statements) |s| {
                try testing.expect(s.pos <= s.end and s.end <= text.items.len);
                if (deparser.isSupported(s.kind)) try testing.expect(try survivesDeparsing(&diag, arena.allocator(), s));
            }
        } else |_| {
            const position = diag.report.?.position orelse continue;
            try testing.expect(position >= 1 and position <= text.items.len + 1);
        }
    }
}

test "running out of memory is an ordinary error" {
    for ([_][]const u8{ accepted[8], accepted[31], "create table t (a int primary key, b text default 'x')" }) |source| {
        var i: usize = 0;
        while (true) : (i += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
            var arena: std.heap.ArenaAllocator = .init(failing.allocator());
            defer arena.deinit();
            var diag: Diagnostics = .init(testing.allocator);
            defer diag.deinit();
            if (parser.parse(&diag, arena.allocator(), source)) |_| break else |_| {
                try testing.expectEqual(SqlState.out_of_memory, diag.report.?.state);
            }
        }
    }
}
