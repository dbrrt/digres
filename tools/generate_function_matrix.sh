#!/bin/sh
# Writes src/testdata/function_results.txt: what PostgreSQL 17 reads and writes for the core types
# and what their functions give. Usage: tools/generate_function_matrix.sh [psql options]
#
# `T oid` starts a type and `F oid` a function. The lines below are tab-separated arguments and the
# result, which starts with `=`, or is `null`, or `!SQLSTATE message`.
set -eu
cd "$(dirname "$0")/.."
psql="${PSQL:-psql} -X -At -q -v ON_ERROR_STOP=1"

comparison='(eq|ne|lt|le|gt|ge)'
sources="^(bool$comparison|bool_int4|int4_bool|booltext\
|int(2|4|8|24|42|28|82|48|84)(pl|mi|mul|div|$comparison)|int[248](um|up|abs|mod|not|and|or|xor|shl|shr|larger|smaller)|btint[248]+cmp\
|int28|int24|i2toi4|i4toi2|int48|int84|int82|i8tooid|oidtoi8|oid(larger|smaller|$comparison)|btoidcmp\
|float(4|8|48|84)(pl|mi|mul|div|$comparison)|float[48](um|up|abs|larger|smaller)|btfloat[48]+cmp\
|ftod|dtof|i[248]to[fd]|[fd]toi[248]|dround|dceil|dfloor|dtrunc|dsign|dsqrt|dexp|dlog1|dlog10|dpow|dpi\
|(text|bytea)cat|textlen|bpcharlen|(text|bpchar|bytea)octetlen|lower|upper|text_substr|text_substr_no_len|rtrim1\
|name_text|name_bpchar|text_name|bpchar_name|varchar|bpchar|char_text|char_bpchar|text_char|chartoi4|i4tochar\
|btcharcmp|bttextcmp|btnamecmp|btnametextcmp|bttextnamecmp|byteacmp|bpcharcmp|(text|bpchar)_(larger|smaller)\
|(bytea|name|bpchar|char)$comparison\
|numeric(_(add|sub|mul|div|mod|div_trunc|uminus|uplus|abs|sign|scale|round|trunc|ceil|floor|larger|smaller|cmp|$comparison|int[248]|float[48]))?|(int[248]|float[48])_numeric\
|text(eq|ne)|text_(lt|le|gt|ge)|name${comparison}text|text${comparison}name)\$"

$psql "$@" -c "
set client_min_messages = error;
create function pg_temp.result(expression text) returns text language plpgsql as \$\$
declare result text;
begin
  execute 'select ''='' || format(''%s'', x) from (select ' || expression || ') as s (x) where x is not null' into result;
  return coalesce(result, 'null');
exception when others then return '!' || sqlstate || ' ' || sqlerrm;
end \$\$;
-- The first list is only read and written. The second is also passed to functions.
create temp table samples (type text, texts text[], arguments text[]);
insert into samples values
('bool', '{t,F,tr,\" yes \",on,o,of,off,1,0,10,maybe,\"\",TRUE,nO}', '{t,f}'),
('int2', '{\" 12 \",+5,-32768,32768,0x7fff,0x8000,1_000,x,\"\",-0}', '{0,-1,7,-32768,32767}'),
('int4', '{\" 12 \",+5,-2147483648,2147483648,0xff,-0b11,0o17,1__0,1_,1.5,1e3,\"\",\"- 1\",99999999999999999999999}', '{0,-1,7,33,-2147483648,2147483647}'),
('int8', '{9223372036854775807,9223372036854775808,-9223372036854775808,-9223372036854775809,0x_f}', '{0,-1,7,3000000000,-9223372036854775808,9223372036854775807}'),
('oid', '{-1,4294967295,4294967296,-2147483648,-2147483649,x}', '{0,7,4294967295}'),
('float4', '{1e39,-1e39,1e-50,1e-45,0.1,100000,1000000,1e6,123456789,1e15,0.0001,0.00001,nan,-inf,infinity,+Infinity,1_0,x,\"\",\" 1.5 \",16777217,3.4028235e38,-0,.5,5.,0x10,1e}',
  '{0,-0.5,2.5,16777216,1e38,1e-40,NaN,-Infinity}'),
('float8', '{1e309,1e-400,4.9e-324,0.1,0.30000000000000004,100000,1e14,1e15,1e16,123456789012345678,0.0001,0.00001,NaN,inf,-Infinity,1e22,1e23,1.7976931348623157e308,-0,.5,x,0x1p3,1e-7}',
  '{0,-1.5,0.5,2,100,2147483647.5,9223372036854775807,1e308,1e-308,NaN,Infinity,-Infinity}'),
('numeric', '{\" 12 \",1.50,-0.00,.5,5.,.,\"\",1e-5,1.10e2,1e,1e5x,0x1F,0xffffffffffffffffffff,-0b101,0x,0x_1,1__0,1_0.5_5,1_.5,NaN,-NaN,inf,-Infinity,1e140000,1e-17000,0e99999999,1e99999999999,123456789012345678901234567890.123456789,0.00001234,10000,99999999}',
  '{0,0.00,-1.5,2.5,7e-5,3,12345678901234567890.123456789,-99999999.99995,9999999999999999,1e30,NaN,Infinity,-Infinity}'),
('text', '{\"\",\" a \",é}', '{\"\",abc,\"aBc \",\"éÉz\",b}'),
('varchar', '{\"\",\" a \"}', '{\"\",abcd,\"ab   \",\"éÉz\"}'),
('bpchar', '{\"\",\" a \"}', '{\"\",abcd,\"ab   \",ab,\"éÉz\"}'),
('name', '{\"\",abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghij,abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabé}', '{\"\",abc,\"ab \"}'),
('char', '{\"\",abc,é,\"\\\\\\\\101\",\"\\\\\\\\351\",\"\\\\\\\\9\"}', '{\"\",a,b,\"\\\\\\\\351\"}'),
('bytea', '{\"\",\"\\\\\\\\x\",\"\\\\\\\\x0aFF\",\"\\\\\\\\x0a ff\",\"\\\\\\\\x0\",\"\\\\\\\\xzz\",\"\\\\\\\\x0é\",\"a\\\\\\\\\\\\\\\\b\",\"a\\\\\\\\001\",\"a\\\\\\\\01\",\"\\\\\\\\400\",é}', '{\"\",\"\\\\\\\\x00ff\",ab}');

create temp table wanted as
  select p.oid, p.proname, pronargs as n, array(select typname from unnest(proargtypes::oid[]) with ordinality as u (o, k) join pg_type t on t.oid = o order by k) as types
  from pg_proc p where pronamespace = 11 and prokind = 'f' and prosrc ~ '$sources';
-- Calls whose arguments are not all combinations.
create temp table special (source text, arguments text[]);
insert into special select s, array[a, m::text, e::text] from unnest(array['varchar','bpchar']) s, unnest(array['','abcd','ab   ','éÉz']) a, unnest(array[-1,6,7]) m, unnest(array['t','f']) e;
insert into special select 'text_substr', array[a, b::text, c::text] from unnest(array['abc','éÉz']) a, unnest(array[-2147483648,-1,0,1,2,4,2147483647]) b, unnest(array[-1,0,1,3,2147483647]) c;

insert into special select 'numeric', array[a, m::text] from unnest(array['0','1.55','-1.55','999.95','12345','0.0012','NaN','Infinity']) a, unnest(array[-1,(3<<16)+1+4,(3<<16)+4,(3<<16)+2046+4,(2<<16)+4+4,(1000<<16)+10+4]) m;
insert into special select s, array[a, d::text] from unnest(array['numeric_round','numeric_trunc']) s, unnest(array['0','1.55','-1.55','999.95','12345','55555555.55555555','NaN','Infinity']) a, unnest(array[-2147483648,-9,-4,-1,0,1,2,5,2147483647]) d;
-- Long ones, for the corners of division.
insert into special select s, array[a::text, b::text] from unnest(array['numeric_div','numeric_mod','numeric_mul','numeric_div_trunc']) s,
  unnest(array[99990000::numeric,100000000,9999999999999999,10000000000000000,499999999999999999999,123456789123456789123456789]) a,
  unnest(array[9999::numeric,10000,10001,99999999,5000000000000001,99990000.0001,0.00009999,123456789123456789]) b;

create temp table calls as
  select w.oid, w.proname, w.types, c.arguments from wanted w, lateral (
    select '{}'::text[] as arguments where n = 0
    union all select array[a] from samples s, unnest(s.arguments) a where n = 1 and s.type = types[1]
    union all select array[a, b] from samples s, unnest(s.arguments) a, samples r, unnest(r.arguments) b where n = 2 and s.type = types[1] and r.type = types[2] and not (types = '{numeric,int4}')
    union all select s.arguments from special s where n = array_length(s.arguments, 1) and s.source = (select prosrc from pg_proc p where p.oid = w.oid)) c;

select line from (
  select 1 as part, t.oid::int8 as id, 0 as n, 'T ' || t.oid as line from samples s join pg_type t on t.typname = s.type and t.typnamespace = 11
  union all
  select 1, t.oid, k, x || E'\t' || pg_temp.result(format('%L::pg_catalog.%I', x, s.type))
    from samples s join pg_type t on t.typname = s.type and t.typnamespace = 11, unnest(s.texts) with ordinality as u (x, k)
  union all
  select 2, oid, 0, 'F ' || oid from wanted
  union all
  select 2, oid, row_number() over (order by arguments), array_to_string(arguments || pg_temp.result(format('pg_catalog.%I(%s)', proname,
      (select string_agg(format('%L::pg_catalog.%I', a, types[k]), ', ' order by k) from unnest(arguments) with ordinality as u (a, k)))), E'\t')
    from calls
) as lines order by part, id, n
" > src/testdata/function_results.txt
