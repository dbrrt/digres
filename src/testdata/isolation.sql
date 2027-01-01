-- What sessions see and do to each other, see tools/generate_isolation_results.py.

== nothing is visible before the commit
a: CREATE TABLE t (a int, b int); INSERT INTO t VALUES (1, 10), (2, 20), (3, 30)
a: BEGIN; UPDATE t SET b = 11 WHERE a = 1; DELETE FROM t WHERE a = 2; INSERT INTO t VALUES (4, 40); SELECT * FROM t ORDER BY a
b: SELECT * FROM t ORDER BY a
a: COMMIT
b: SELECT * FROM t ORDER BY a
a: BEGIN; DELETE FROM t; SELECT count(*) FROM t; ROLLBACK; SELECT count(*) FROM t
a: INSERT INTO t VALUES (5, 50); SELECT 1 / 0
b: SELECT count(*) FROM t

== no update is lost
a: BEGIN; UPDATE t SET b = b + 1 WHERE a = 1
b> UPDATE t SET b = b + 1 WHERE a = 1
a: COMMIT
b<
b: SELECT b FROM t WHERE a = 1

== after a rollback the old version counts
a: BEGIN; UPDATE t SET b = b + 100 WHERE a = 1
b> UPDATE t SET b = b + 1 WHERE a = 1
a: ROLLBACK
b<
b: SELECT b FROM t WHERE a = 1

== a row that does not fit any more stays as it is
a: BEGIN; UPDATE t SET b = 0 WHERE a = 1
b> UPDATE t SET b = 1000 WHERE b > 5 AND a = 1
a: COMMIT
b<
b: SELECT b FROM t WHERE a = 1
a: BEGIN; UPDATE t SET b = 7 WHERE a = 1
b> DELETE FROM t WHERE b = 0
a: COMMIT
b<

== a row that is gone is gone
a: BEGIN; DELETE FROM t WHERE a = 4
b> UPDATE t SET b = 1 WHERE a = 4
c> DELETE FROM t WHERE a = 4
a: COMMIT
b<
c<

== a row that others updated several times
a: BEGIN; UPDATE t SET b = 1 WHERE a = 1; UPDATE t SET b = b + 1 WHERE a = 1; UPDATE t SET b = b + 1 WHERE a = 1
b> UPDATE t SET b = b * 10 WHERE a = 1
a: COMMIT
b<
b: SELECT b FROM t WHERE a = 1

== read committed sees what was committed before each statement
a: BEGIN; SELECT b FROM t WHERE a = 1
b: UPDATE t SET b = 99 WHERE a = 1
a: SELECT b FROM t WHERE a = 1; COMMIT

== repeatable read sees what was committed before its first query
a: BEGIN ISOLATION LEVEL REPEATABLE READ; SAVEPOINT s
b: UPDATE t SET b = 100 WHERE a = 1
a: SELECT b FROM t WHERE a = 1
b: UPDATE t SET b = 101 WHERE a = 1; INSERT INTO t VALUES (6, 60)
a: SELECT b FROM t WHERE a = 1
a: SELECT nope
a: ROLLBACK TO s; SELECT b FROM t WHERE a = 1; SELECT count(*) FROM t
a: UPDATE t SET b = 1 WHERE a = 3; SELECT b FROM t WHERE a = 3
a: UPDATE t SET b = 1 WHERE a = 1
a: COMMIT
a: SELECT b FROM t WHERE a = 1

== repeatable read can not change what others changed
a: BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM t
b: BEGIN; UPDATE t SET b = 5 WHERE a = 1; DELETE FROM t WHERE a = 6
a> UPDATE t SET b = 6 WHERE a = 1
b: COMMIT
a<
a: ROLLBACK
a: BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM t
b: BEGIN; UPDATE t SET b = 6 WHERE a = 1
a> UPDATE t SET b = b + 1 WHERE a = 1
b: ROLLBACK
a<
a: SELECT b FROM t WHERE a = 1; COMMIT
a: BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM t
b: DELETE FROM t WHERE a = 5; DELETE FROM t WHERE a = 1; INSERT INTO t VALUES (1, 1)
a: SELECT b FROM t WHERE a = 1 FOR UPDATE
a: ROLLBACK

== FOR UPDATE waits and sees the newest version
a: BEGIN; SELECT b FROM t WHERE a = 1 FOR UPDATE
b: SELECT b FROM t WHERE a = 1
b: BEGIN; SELECT b FROM t WHERE a = 1 FOR UPDATE NOWAIT
b: ROLLBACK
b: SELECT a FROM t ORDER BY a FOR UPDATE SKIP LOCKED
b> SELECT b FROM t WHERE a = 1 FOR UPDATE
a: UPDATE t SET b = 2 WHERE a = 1; COMMIT
b<
a: BEGIN; SELECT b FROM t WHERE a = 1 FOR UPDATE
b> UPDATE t SET b = b + 1 WHERE a = 1
a: UPDATE t SET b = 20 WHERE a = 1; COMMIT
b<
b: SELECT b FROM t WHERE a = 1

== shared locks of rows
a: BEGIN; SELECT b FROM t WHERE a = 1 FOR SHARE
b: BEGIN; SELECT b FROM t WHERE a = 1 FOR SHARE; SELECT b FROM t WHERE a = 1 FOR KEY SHARE
b: SELECT b FROM t WHERE a = 1 FOR NO KEY UPDATE NOWAIT
b: ROLLBACK
b> DELETE FROM t WHERE a = 1
a: ROLLBACK
b<
a: INSERT INTO t VALUES (1, 1)
a: BEGIN; SELECT b FROM t WHERE a = 1 FOR KEY SHARE
b: UPDATE t SET b = 2 WHERE a = 1
b: SELECT b FROM t WHERE a = 1 FOR UPDATE NOWAIT
a: COMMIT

== locks of rows in a join
a: CREATE TABLE u (a int, c int); INSERT INTO u VALUES (1, 100), (3, 300)
a: BEGIN; UPDATE u SET c = c + 1 WHERE a = 1; UPDATE t SET b = 77 WHERE a = 3
b> SELECT t.a, b, c FROM t JOIN u ON t.a = u.a ORDER BY t.a FOR UPDATE OF u
a: COMMIT
b<
a: BEGIN; UPDATE u SET a = 2 WHERE a = 1
b> SELECT t.a, b, c FROM t JOIN u ON t.a = u.a ORDER BY t.a FOR UPDATE
a: COMMIT
b<
a: BEGIN; UPDATE t SET b = 500 WHERE a = 3
b> SELECT x.b, y.b FROM t x, t y WHERE x.a = y.a AND x.a = 3 FOR UPDATE OF x
a: COMMIT
b<
a: DROP TABLE u

== locks that savepoints took go with them
a: BEGIN; SAVEPOINT s; SELECT a FROM t WHERE a = 1 FOR UPDATE; UPDATE t SET b = 0 WHERE a = 3
b> UPDATE t SET b = 8 WHERE a = 3
a: ROLLBACK TO s
b<
b: UPDATE t SET b = 9 WHERE a = 1
a: COMMIT
a: BEGIN; SAVEPOINT s; UPDATE t SET b = 10 WHERE a = 1; RELEASE s
b> UPDATE t SET b = b + 1 WHERE a = 1
a: ROLLBACK
b<
b: SELECT b FROM t WHERE a = 1

== nested savepoints
a: BEGIN; INSERT INTO t VALUES (10, 0); SAVEPOINT s; INSERT INTO t VALUES (11, 0); SAVEPOINT r; INSERT INTO t VALUES (12, 0)
a: ROLLBACK TO r; INSERT INTO t VALUES (13, 0); SELECT a FROM t WHERE a >= 10 ORDER BY a
a: RELEASE r; SELECT nope
a: ROLLBACK TO s; INSERT INTO t VALUES (14, 0); RELEASE s; SELECT a FROM t WHERE a >= 10 ORDER BY a
b: SELECT a FROM t WHERE a >= 10 ORDER BY a
a: COMMIT
b: SELECT a FROM t WHERE a >= 10 ORDER BY a
b: BEGIN; DELETE FROM t WHERE a = 10; SAVEPOINT s; DELETE FROM t WHERE a = 14; ROLLBACK TO s; COMMIT
a: SELECT a FROM t WHERE a >= 10 ORDER BY a

== deadlocks
a: SET deadlock_timeout = '60s'; BEGIN; UPDATE t SET b = 1 WHERE a = 1
b: SET deadlock_timeout = '20ms'; BEGIN; UPDATE t SET b = 2 WHERE a = 3
a> UPDATE t SET b = 1 WHERE a = 3
b: UPDATE t SET b = 2 WHERE a = 1
a<
b: ROLLBACK
a: COMMIT
a: BEGIN; LOCK TABLE t IN SHARE MODE
b: BEGIN; LOCK TABLE t IN SHARE MODE
a> INSERT INTO t VALUES (20, 0)
b: INSERT INTO t VALUES (20, 0)
a<
a: ROLLBACK
b: ROLLBACK

== a limit for waiting
a: BEGIN; UPDATE t SET b = 3 WHERE a = 1
b: SET lock_timeout = '20ms'; UPDATE t SET b = 4 WHERE a = 1
b: RESET lock_timeout; SET statement_timeout = '20ms'; SELECT a FROM t WHERE a = 1 FOR UPDATE
a: ROLLBACK

== locks of tables
a: BEGIN; LOCK TABLE t
b: BEGIN; LOCK TABLE t IN ACCESS SHARE MODE NOWAIT
b: ROLLBACK
b> SELECT a FROM t WHERE a = 1
a: COMMIT
b<
a: BEGIN; LOCK t IN SHARE ROW EXCLUSIVE MODE
b: SELECT a FROM t WHERE a = 1
b> DELETE FROM t WHERE a = 14
a: ROLLBACK
b<
a: BEGIN; SELECT a FROM t WHERE a = 1
b> DROP TABLE t
a: UPDATE t SET b = 12 WHERE a = 1; COMMIT
b<
a: SELECT a FROM t

== tables belong to the transaction
a: BEGIN; CREATE TABLE t (a int); INSERT INTO t VALUES (1); SELECT * FROM t
b: SELECT * FROM t
b> CREATE TABLE IF NOT EXISTS t (x text)
a: ROLLBACK
b<
a: INSERT INTO t VALUES ('b')
a: BEGIN; DROP TABLE t; CREATE TABLE t (y int, z int); INSERT INTO t VALUES (1, 2)
b> SELECT * FROM t
a: COMMIT
b<
a: BEGIN; SAVEPOINT s; DROP TABLE t; ROLLBACK TO s; SELECT * FROM t; COMMIT
a: BEGIN; DROP TABLE t; ROLLBACK; SELECT * FROM t

== LOCK TABLE and VACUUM
a: LOCK TABLE t
a: LOCK TABLE t; SELECT 1
a: BEGIN READ ONLY; LOCK TABLE t; SELECT * FROM t FOR UPDATE
a: ROLLBACK
a: BEGIN; LOCK TABLE nope
a: ROLLBACK
a: BEGIN; VACUUM t
a: ROLLBACK
a: VACUUM t; SELECT 1
a: BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT * FROM t
b: UPDATE t SET y = y + 1; UPDATE t SET y = y + 1; DELETE FROM t WHERE y = 9
b: VACUUM t
b: VACUUM
a: SELECT * FROM t; COMMIT
b: VACUUM t
b: VACUUM nope
b: VACUUM t (y)
b: SELECT * FROM t; DROP TABLE t
