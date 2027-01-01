#!/bin/sh
# Writes src/testdata/*.txt: which operators, functions and casts PostgreSQL 17 picks for
# combinations of argument types. Usage: tools/generate_resolution_matrix.sh [psql options]
set -eu
cd "$(dirname "$0")/.."
psql="${PSQL:-psql} -X -At -q -v ON_ERROR_STOP=1"

types="'bool','int2','int4','int8','float4','float8','numeric','oid','text','varchar','bpchar','name','char','bytea','date','time','timestamp','timestamptz','interval','json','jsonb','uuid','regclass','_int4','_text','unknown'"

setup="
set client_min_messages = error;
-- What the parser makes of an expression: the identifier that it chose, or the error.
create function pg_temp.chosen(expression text, field text) returns text language plpgsql as \$\$
declare result text;
begin
  execute 'create temp view chosen as select ' || expression || ' as x';
  select substring(ev_action from ':' || field || ' ([0-9]+)') into result from pg_rewrite where ev_class = 'pg_temp.chosen'::regclass;
  if field = 'cast' then
    select case when ev_action ~ ':expr \{FUNCEXPR' then substring(ev_action from ':funcid ([0-9]+)') when ev_action ~ ':expr \{COERCEVIAIO' then 't'
      when ev_action ~ ':expr \{RELABELTYPE' then 'b' when ev_action ~ ':expr \{ARRAYCOERCE' then 'a' else 'c' end into result
      from pg_rewrite where ev_class = 'pg_temp.chosen'::regclass;
  end if;
  if field = 'vartype' then select atttypid::text into result from pg_attribute where attrelid = 'pg_temp.chosen'::regclass and attnum = 1; end if;
  drop view chosen;
  return coalesce(result, '-');
exception when others then return sqlstate;
end \$\$;
create function pg_temp.value(t text) returns text language sql as \$\$ select case when t = 'unknown' then 'null' else format('null::pg_catalog.%I', t) end \$\$;
create temp table types as select t, n from unnest(array[$types]) with ordinality as u (t, n);
"

# One line for an operator and its left type: the choices for all right types.
$psql "$@" -c "$setup" -c "
select o || ' ' || l.t || ' ' || string_agg(pg_temp.chosen(format('%s operator(pg_catalog.%s) %s', pg_temp.value(l.t), o, pg_temp.value(r.t)), 'opno'), ' ' order by r.n)
from unnest(array['+','-','*','/','%','^','=','<','||','~~','->','&','@>']) with ordinality as ops (o, k), types l, types r group by k, o, l.n, l.t order by k, l.n
" > src/testdata/binary_operators.txt
$psql "$@" -c "$setup" -c "
select o || ' ' || string_agg(pg_temp.chosen(format('operator(pg_catalog.%s) %s', o, pg_temp.value(r.t)), 'opno'), ' ' order by r.n)
from unnest(array['-','+','~','@','|/']) with ordinality as ops (o, k), types r group by k, o order by k
" > src/testdata/prefix_operators.txt
$psql "$@" -c "$setup" -c "
select f || ' ' || string_agg(pg_temp.chosen(format('%s(%s)', f, pg_temp.value(r.t)), case when a then 'aggfnoid' else 'funcid' end), ' ' order by r.n)
from unnest(array['abs','length','upper','round','ceil','sqrt','md5','to_json','array_ndims','date_trunc','pg_typeof','sum','avg','max','count','array_agg','bool_and','nothing'], array[false,false,false,false,false,false,false,false,false,false,false,true,true,true,true,true,true,false]) with ordinality as fs (f, a, k), types r group by k, f order by k
" > src/testdata/functions.txt
$psql "$@" -c "$setup" -c "
select f || ' ' || l.t || ' ' || string_agg(pg_temp.chosen(format('%s(%s, %s)', f, pg_temp.value(l.t), pg_temp.value(r.t)), 'funcid'), ' ' order by r.n)
from unnest(array['round','substr','power','mod','date_trunc','array_append','concat','left','date_part','array_position']) with ordinality as fs (f, k), types l, types r group by k, f, l.n, l.t order by k, l.n
" > src/testdata/functions2.txt
# Casts: a function, b if the value stays, t through text, a for each element, c for a constant.
$psql "$@" -c "$setup" -c "
select l.t || ' ' || string_agg(pg_temp.chosen(format('%s::pg_catalog.%I', pg_temp.value(l.t), r.t), 'cast'), ' ' order by r.n)
from types l, types r where r.t <> 'unknown' group by l.n, l.t order by l.n
" > src/testdata/casts.txt
$psql "$@" -c "$setup" -c "
select l.t || ' ' || string_agg(pg_temp.chosen(format('coalesce(%s, %s)', pg_temp.value(l.t), pg_temp.value(r.t)), 'vartype'), ' ' order by r.n)
from types l, types r group by l.n, l.t order by l.n
" > src/testdata/common_types.txt
