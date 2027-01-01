#!/bin/sh
# Writes src/builtins.zig from the catalogs of a PostgreSQL 17 server, so that object identifiers
# and resolution rules are the same. Usage: tools/generate_builtins.sh [psql options]
set -eu
cd "$(dirname "$0")/.."
psql="${PSQL:-psql} -X -At -v ON_ERROR_STOP=1"

{
cat <<'ZIG'
//! Built-in types, functions, operators and casts, with the object identifiers that PostgreSQL 17
//! gives them. Made by tools/generate_builtins.sh; do not edit. Not everything listed here works.

pub const Type = struct {
    oid: u32,
    name: []const u8,
    len: i16,
    by_value: bool,
    kind: u8,
    category: u8,
    is_preferred: bool,
    subscript: u32,
    element: u32,
    array: u32,
    input: u32,
    output: u32,
    receive: u32,
    send: u32,
    modifier_input: u32,
    modifier_output: u32,
    alignment: u8,
    storage: u8,
    collation: u32,
};

pub const Function = struct {
    oid: u32,
    name: []const u8,
    /// Name of the implementation, which overloads and aliases may share.
    source: []const u8,
    arguments: []const u32,
    result: u32,
    kind: enum { function, aggregate, window },
    is_strict: bool,
    returns_set: bool,
    /// The last argument takes any number of values.
    is_variadic: bool,
    volatility: enum { immutable, stable, @"volatile" },
    /// How many of the last arguments can be left out.
    default_count: u8,
};

pub const Operator = struct {
    oid: u32,
    name: []const u8,
    /// 0 for prefix operators.
    left: u32,
    right: u32,
    result: u32,
    function: u32,
    commutator: u32,
    negator: u32,
    can_hash: bool,
    can_merge: bool,
};

pub const Cast = struct {
    source: u32,
    target: u32,
    /// 0 if there is none.
    function: u32,
    context: enum { explicit, assignment, implicit },
    method: enum { function, binary, text },
};

ZIG
$psql "$@" <<'SQL'
create temp view t as select * from pg_type where typnamespace = 'pg_catalog'::regnamespace and (
  (typtype in ('b', 'p') and typname in ('bool','bytea','char','name','int8','int2','int2vector','int4',
  'regproc','text','oid','tid','xid','cid','oidvector','json','pg_node_tree','float4','float8','unknown','varchar','bpchar',
  'date','time','timestamp','timestamptz','interval','timetz','bit','varbit','numeric','uuid','jsonb','aclitem','regclass',
  'regtype','regnamespace','regrole','regprocedure','regoper','regoperator','refcursor','xid8','money','inet','cidr',
  'record','void','any','anyelement','anyarray','anynonarray','anyenum','anyrange','anymultirange','anycompatiblerange','anycompatiblemultirange','anycompatible','anycompatiblearray',
  'anycompatiblenonarray','cstring','trigger'))
  or typelem in (select oid from pg_type where typnamespace = 'pg_catalog'::regnamespace and typtype in ('b', 'p') and typname in
  ('bool','bytea','char','name','int8','int2','int2vector','int4','regproc','text','oid','tid','xid','cid','oidvector','json',
  'float4','float8','varchar','bpchar','date','time','timestamp','timestamptz','interval','timetz','bit','varbit','numeric',
  'uuid','jsonb','aclitem','regclass','regtype','regnamespace','regrole','regprocedure','regoper','regoperator','refcursor',
  'xid8','money','inet','cidr','record','cstring')) and typcategory in ('A', 'P'));
create temp view f as select * from pg_proc p where pronamespace = 'pg_catalog'::regnamespace and prokind <> 'p' and (
  ((prorettype in (select oid from t) and not exists (select from unnest(proargtypes) a where a not in (select oid from t))
  and prorettype <> 'cstring'::regtype and not 'cstring'::regtype = any (proargtypes)))
  or oid in (select unnest(array[typinput, typoutput, typreceive, typsend, typmodin, typmodout]) from t));
\echo 'pub const types = [_]Type{'
select format('    .{ .oid = %s, .name = "%s", .len = %s, .by_value = %s, .kind = ''%s'', .category = ''%s'', .is_preferred = %s, .subscript = %s, .element = %s, .array = %s, .input = %s, .output = %s, .receive = %s, .send = %s, .modifier_input = %s, .modifier_output = %s, .alignment = ''%s'', .storage = ''%s'', .collation = %s },',
  oid, typname, typlen, typbyval::text, typtype, typcategory, typispreferred::text, typsubscript::oid, typelem, typarray, typinput::oid, typoutput::oid,
  typreceive::oid, typsend::oid, typmodin::oid, typmodout::oid, typalign, typstorage, typcollation) from t order by oid;
\echo '};\n\n/// In the order of `oid`.\npub const functions = [_]Function{'
select format('    .{ .oid = %s, .name = "%s", .source = "%s", .arguments = &.{%s}, .result = %s, .kind = .%s, .is_strict = %s, .returns_set = %s, .is_variadic = %s, .volatility = .%s, .default_count = %s },',
  oid, proname, case when prolang = 12 and prosrc <> 'aggregate_dummy' then prosrc else proname end,
  case when pronargs > 1 then ' ' || array_to_string(proargtypes::oid[], ', ') || ' ' else array_to_string(proargtypes::oid[], '') end, prorettype,
  case prokind when 'f' then 'function' when 'a' then 'aggregate' else 'window' end, proisstrict::text, proretset::text, (provariadic <> 0)::text,
  case provolatile when 'i' then 'immutable' when 's' then 'stable' else '@"volatile"' end, pronargdefaults) from f order by oid;
\echo '};\n\n/// Places in `functions`, in the order of `name`.\npub const functions_by_name = [_]u16{'
select '    ' || string_agg(i || ',', ' ' order by n) from (select i, n, (n - 1) / 16 as line from
  (select i, row_number() over (order by proname collate "C", i) as n from (select proname, row_number() over (order by oid) - 1 as i from f))) group by line order by line;
\echo '};\n\n/// In the order of `name`.\npub const operators = [_]Operator{'
select format('    .{ .oid = %s, .name = "%s", .left = %s, .right = %s, .result = %s, .function = %s, .commutator = %s, .negator = %s, .can_hash = %s, .can_merge = %s },',
  oid, oprname, oprleft, oprright, oprresult, oprcode::oid, oprcom, oprnegate, oprcanhash::text, oprcanmerge::text) from pg_operator
  where (oprleft = 0 or oprleft in (select oid from t)) and oprright in (select oid from t) and oprresult in (select oid from t) and oprcode in (select oid from f) order by oprname collate "C", oid;
\echo '};\n\npub const casts = [_]Cast{'
select format('    .{ .source = %s, .target = %s, .function = %s, .context = .%s, .method = .%s },', castsource, casttarget, castfunc,
  case castcontext when 'e' then 'explicit' when 'a' then 'assignment' else 'implicit' end, case castmethod when 'f' then 'function' when 'b' then 'binary' else 'text' end)
  from pg_cast where castsource in (select oid from t) and casttarget in (select oid from t) and (castfunc = 0 or castfunc in (select oid from f)) order by castsource, casttarget;
\echo '};'
SQL
} | grep -v '^CREATE VIEW$' > src/builtins.zig
zig fmt src/builtins.zig
