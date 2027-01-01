create table t (a int, b text, c numeric(6,2), d float8, e bool)
create table if not exists t (a int)
create table t (a int)
select * from t
select count(*), count(a), sum(a), avg(a), min(a), max(b) from t
select a, count(*) from t group by a
insert into t values (1, 'one', 1.5, 0.5, true), (2, 'two', 2.25, -1e10, false), (3, null, null, null, null)
insert into t (b, a) values ('four', 4)
insert into t (a) select a + 10 from t where a < 3
insert into t values (1/0)
insert into t select 5 - a from t where 10 / (a - 4) > -100
select * from t order by a
select a from t where b is null order by 1
select a from t where e order by a
select a from t where not e order by a
select a from t where e is not true order by a
select a from t where e is unknown order by a desc
select a, e and a > 1, e or a > 1, not e from t order by a
select a, e and null, e or null from t where a < 4 order by a
select true and null, false and null, null and null, true or null, false or null, null or null, not null::bool
select false and 1/(a - a) > 0 from t where a = 1
select 1/0
select 1 where 1/0 > 0
select 2147483647 + 1
select null = null, null <> 1, 1 is distinct from null, null is distinct from null, 1 is not distinct from 1, 1 is distinct from 2
select 1 in (1, 2), 3 in (1, 2), 3 in (1, null), 1 in (1, null), null in (1, 2), 3 not in (1, null), 3 not in (1, 2)
select 2 between 1 and 3, 2 not between 1 and 3, null between 1 and 3, 2 between 3 and null, 2 between null and 1, 2 between 3 and 1, 2 between symmetric 3 and 1
select case when null then 1 when false then 2 else 3 end, case 2 when 1 then 'a' when 2 then 'b' end, case 9 when 1 then 'a' end, case null when null then 1 else 2 end
select case 1 when 1 then case 2 when 1 then 'no' when 2 then 'inner' end when 2 then 'outer' end
select case when a = 4 then 0 else 10 / (a - 4) end from t where a < 5 order by a
select coalesce(null, null, 3), coalesce(b, 'none') from t where a < 5 order by a
select coalesce(1, 1/0)
select nullif(1, 1), nullif(1, 2), nullif(null, 1), greatest(1, null, 3, 2), least(3, null, 1, 2), greatest(null, null)
select greatest(1.0, 1.00), least(1.0, 1.00), greatest('a', 'b'), least(1, 2.5)
select 'a' || null, 'a' || 1, 1 || 'b', null::text is null, 'x' is not null
select '12'::int + 1, 1.5::int, 2.5::int, 2.5::float8::int, 1::bool, true::int, 'yes'::bool, 3::text || '4'
select 'x'::int
select b::int from t where a = 1
select 99999.5::numeric(6,2)
select length('héllo'), upper('abc'), substr('abcdef', 2, 3), abs(-5), round(2.567, 2)
select * from t where a = null
select a as x, a * 2 as y from t order by y desc, x limit 2
select a from t order by b nulls first, a
select a from t order by b desc, a
select a from t order by b desc nulls last, a desc
select a from t order by a desc offset 2
select a from t order by a limit 2 offset 1
select a from t order by a limit null offset null
select a from t order by a limit 0
select a from t order by a limit -1
select a from t order by a offset -1
select a from t order by a limit 1 + 1
select a from t order by a offset 100
select a from t order by -a limit 3
select b from t order by length(b), b
select d from t order by d
select c from t order by c desc
values (1, 'a'), (2, null), (3, 'c')
values (1), (2.5), (null)
values (3), (1), (2) order by 1 desc limit 2
select distinct e from t order by e
select distinct e, a > 3 from t order by 1, 2
select distinct a % 3 from t order by 1
select count(*), count(b), count(distinct e), sum(a), avg(a), min(a), max(a) from t
select sum(c), avg(c), min(c), max(c), sum(d), avg(d), min(d), max(d), min(b), max(b) from t
select sum(a) from t where false
select count(*) from t where false
select count(*) from t where false group by a
select count(*) from t having count(*) > 100
select count(*) from t having count(*) > 1
select 1 from t having true
select e, count(*), sum(a) from t group by e order by e
select e, count(*) from t group by e having count(*) > 1 order by e
select a % 2, sum(a) from t group by a % 2 order by 1
select a % 2 as odd, e, count(*) from t group by odd, 2 order by 1, 2
select e from t group by e order by count(*), e
select sum(a) + count(*), max(a) - min(a) from t
select count(*) filter (where a > 2), sum(a) filter (where e) from t
select sum(distinct a % 3), avg(distinct a % 3), count(distinct a % 3) from t
select sum(a::bigint), avg(a::bigint), sum(a::smallint), avg(a::smallint), sum(a::float4), avg(a::float4) from t
select min(b || 'x'), max(length(b)) from t
select min(x.a::numeric / 3), max(x.a::numeric / 3) from t x
select sum(9223372036854775807) from t
select sum(1e308::float8) from t
create table n (x numeric, y float8)
insert into n values (1.50, 1), (2.500, 'NaN'), (-4, '-Infinity')
select sum(x), avg(x), sum(y), min(y), max(y) from n
select min(x), max(x), count(*) from n where x > 0
insert into n values ('NaN', 0), (1e-10, 1e-300)
select sum(x), avg(x), max(x), min(x) from n
select x, y from n order by x
select y from n order by y desc
select x from n where x = 'NaN'
update n set x = 1.0 where x = 1.50
update n set x = 1.00 where x = -4
select count(distinct x) from n
select count(*) from n where x = 1 group by x
drop table n
create table u (id int not null, name varchar(5), n bigint)
insert into u values (1, 'a', 1), (2, 'b', 2), (3, 'c', null)
insert into u values (null, 'x', 1)
insert into u (name) values ('x')
insert into u values (4, 'toolong', 1)
insert into u values (4, 'cut    ', 1)
insert into u values (5, 'ok', 1), (null, 'bad', 2)
insert into u values (99999999999, 'x', 1)
select * from u order by id
select t.a, u.name from t, u where t.a = u.id order by t.a
select t.a, u.name from t join u on t.a = u.id and u.n is not null order by 1
select count(*) from t cross join u
select count(*) from t, u, t as again
select x.id, y.id from u x join u y on x.id < y.id order by 1, 2
select x.id, y.n from u x join u y on x.n = y.n order by 1, 2
select * from u x join u y on false
select u.*, 1 from u join t on a = id and e order by 1
select name, sum(a) from u join t on a >= id group by name order by name
select x.id from u x, u y, u z where x.id = y.id and y.id = z.id order by 1
update u set n = n + 1
select id, n from u order by id
update u set id = id + 1, name = name || id where id >= 2
update u set id = null where id = 1
update u set name = 'toolong'
update u set n = 1/0 where id = 1
update u set (id, n) = (id * 10, id)
select * from u order by id
update u set n = default where id > 30
update u set n = 5 where false
select * from u order by id
delete from u where n is null
delete from u where id = 10
select * from u order by id
insert into u select id + 1, name, n from u
insert into u select id + 1, name, n from u
select count(*), count(distinct id) from u
delete from u
select count(*) from u
insert into u default values
drop table if exists nope, u
drop table u
select * from u
create table empty ()
insert into empty default values
select count(*) from empty
drop table empty
create table w (v varchar(3), c char(4), s smallint, r real, b bytea, o oid)
insert into w values ('abc', 'ab', 7, 1.1, '\x00ff', 4294967295)
insert into w values ('abcd', 'ab', 7, 1.1, '', 1)
insert into w values ('abc', 'ab', 70000, 1.1, '', 1)
select * from w
select c = 'ab  ', length(c), c || '|', s + 1, r, b, o from w
update w set v = 'x', c = 'longer'
update w set v = 'x', c = 'four'
select v, c from w
drop table w, t
