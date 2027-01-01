select a + 1, a + 1.5, a + c, a + d, b || a, '1' + 1, 'a' || 'b', a = '1', a::text, v, v || 'x', c * 2, -a from t
select a || a from t
select b like 'a%' from t
select 1 || b, b || e, c || 'x'::text from t
select not e, a between 1 and 2.5, a in (1, 2, 3.5), e is true, a is null, a is distinct from 1.5, a % 2, 'a' < 'b', e < true from t
select a in (1, 'x') from t
select case when e then 1 else 2.5 end, case when e then 'x' end, case a when 1 then b end, coalesce(a, 1.5), coalesce(null, null), nullif(a, 2.5), greatest(a, d) from t
select case when a then 1 end from t
select case when e then 1 else b end from t
select case when true then 1 else 'x'::text end
select case 1 when true then 1 end
select coalesce(a, b) from t
select coalesce(1, 'x')
select coalesce(1, true)
select greatest(1, 'x'::text)
select a is true from t
select e is distinct from a from t
select a and e from t
select not a from t
select 1 and true
select foo(1)
select foo(a, 'x', b) from t
select abs('a')
select abs(-1.5), abs(a), lower(v), length(b), lower('x'::varchar) from t
select a + 'x' from t
select b + 1 from t
select a = b from t
select row(1) + 2
select nope from t
select x.a from t
select a::foo from t
select e::numeric from t
select 1/0, 9999999999, 99999999999999999999, 1.50, 1e3, null + 1
select lower('a', 'b')
select 'x'::int
select 1::text::boolean::int + 'x'
select 'abc'::varchar(2), c::numeric(3,1), c::numeric(4), a::bool, d::int, c, '1'::char(3), v::varchar, v::varchar(5), v::text from t
select true, null, 'x', 1, t.b, count(*), coalesce(1,2), nullif(1,2), greatest(1,2), least(1,2) from t group by t.b
select 1::int, a::int, lower('x')::varchar(3), 1::int8::text from t
select case when true then 1 end, case when true then 1 else a end, case when true then 1 else 2::int8 end from t
select current_user, current_catalog, session_user, current_schema, 'a' collate "C", b collate "C" from t
select 1+1, -a, a is null, '5'::int::text, pg_catalog.lower('x'), a as "Q r" from t
select 'a' + 'b'
select 1 in ('a'::text)
select 1::boolean::numeric
select 1 is true
select default
select lower(distinct 'a')
select lower(*)
select nope.lower('A')
select min(true)
select sum('1')
select sum(1, 2)
select * from t
select t.*, a from t
select * from t x
select * from t x(p, q)
select p, c from t x(p, q)
select * from t x(c,d,e,f,g,h,i)
select x.* from t
select *
select t.a from t x
select c.a from t
select t.nope from t
select a from t, t
select a from t, t x
select a from t, nope
select * from nope.t
select * from other.public.t
select public.t.a from t
select public.x.a from t x
select nope.t.a from t
select t.a, u.a, u.v from t join t u on t.a = u.a
select * from t cross join t u
select x.a from t x join t y on x.a = z.a
select * from t join t u on a = 1
select * from t, t u join t v on t.a = v.a
select * from t join t u on t.a
select u.a from t, t u join t v on u.a = v.a and v.b = 'x' where t.a = 1
select a from t where b
select a from t where count(*) > 1
select a from t where b = 1
select a, count(*) from t
select count(count(*)) from t
select count(*) + a from t
select b from t group by a
select b as a, count(*) from t group by a
select a from t having true
select a from t group by a, a order by a
select a + 1 from t group by a + 1
select a + 1, a + 2 from t group by a + 1
select a+1 as a, b as a from t group by a
select a x, b x from t group by x
select a x, a x from t group by x
select a + 1 x from t group by x
select a + 1 x, x + 1 from t group by 1
select a from t group by 2
select a from t group by 'x'
select count(*) from t group by 1
select count(*) from t having count(*) > 1
select count(*) from t having b = 'x'
select count(*) from t having count(*)
select count(*) from t order by a
select count(*) from t group by a order by a, sum(a)
select a from t order by a+1, count(*)
select sum(a), avg(a), min(b), max(a), count(distinct b), sum(c), avg(d), sum(d), avg(c), sum(a::int8), sum(d::float4), min(c) from t
select count(*) filter (where a) from t
select count(*) filter (where e) from t
select case a when 1 then b else 'x' end from t group by case a when 1 then b else 'x' end
select case when a in (1, 2) then count(*) end from t group by a
select a from t order by 3
select a from t order by 'x'
select a from t order by 1.5
select a from t order by null
select a from t order by -1
select a from t order by 99999999999
select 1 order by nope
select a as q from t order by q+1
select a as x, b as x from t order by x
select a as x, a as x from t order by x
select a as b, b as q from t order by b, t.b desc nulls last
select distinct a from t order by b
select distinct a from t order by a+1
select distinct a, b from t order by 2, a
select distinct a+1 from t order by a+1
select 'x' as k order by k
select distinct 'x'
select a from t limit a
select a from t limit 'x'
select a from t limit true
select 1 from t limit count(*)
select a from t limit 1 + 1 offset 2
select a from t offset b
select a from t limit null
values (1,2),(3)
values (1),('x'::text)
values (1),('x')
values (1, 'a'), (2.5, null) order by column1, 2
values (1, default)
values (count(*))
insert into t values (1,2,3)
insert into t values (1, 'x'), (2, 3)
insert into t values (default, default), (1, 'x')
insert into t values (1,2,3,4,5,6,7)
insert into t(a,b) values (1)
insert into t(a,a) values (1,2)
insert into t(c, nope) values (1)
insert into t(a) values ('x')
insert into t(a) values ('x'::text)
insert into t(a) values (true)
insert into t(a) values (1.5), (1), ('2')
insert into t(a) values (a)
insert into t(a) values (count(*))
insert into t default values
insert into t select 1,2,3,4,5,6,7
insert into t(a,b) select 1
insert into t select true
insert into t select 'x','y'
insert into t select '1','y'
insert into t select * from t
insert into t select b from t
insert into t(a) select distinct '1'
insert into t values (1,2),(3)
insert into t values (1),(1,2)
insert into nope values (1)
update t set nope = 1
update t set a = 1, a = 2
update t set a = 1, a = 2 where a
update t set a = 'x'::text
update t set a = true
update t set a = b
update t set a = a + 1.5, b = a, v = b
update t set (a,b) = (1,2,3)
update t set (a,b) = (1,default)
update t x set a = t.a
update t x set a = x.a where x.b = 'y'
update t set a = count(*)
update nope set a = 1
delete from t where a
delete from t where a = 1
delete from t x where x.a = 1
delete from nope
create table nope.u(a int)
create table u(a int, a int)
create table u(a foo)
create table u(a varchar(0))
create table u(a numeric(0))
create table u(a numeric(5, 2), b varchar(3), c char, d bytea)
create table u(a unknown)
create table u(ctid int)
create table u(a anyelement)
create table u()
create table pg_catalog.u(a int)
create table other.public.u(a int)
create table t(a int)
create table if not exists t(a int)
drop table t
drop table public.t, t
drop table nope
drop table if exists nope
drop table if exists t, nope
drop table nope.t
drop table if exists nope.t
drop table pg_class
select not 1 + 1
select a from t where a + 1
select a from t where -a
select true and a + 1 is distinct from 2 + b from t
select coalesce(1, b || 'x') from t
insert into t(a) values (1.5 = 2 or true)
insert into t(a) select t.a
insert into t(a) select x.a from t x where b = nope
select u.a from t, t u join t v on c = 1
select * from t a join t b on c = 1
select nope from t a, t b
select case when a + 1 then 2 end from t
create table n(a int not null null)
create table n(a int null not null)
create table n(a int not null not null)
