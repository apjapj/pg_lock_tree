-- test/34_family_reads.sql: the read functions sibling extensions call, and the history_size rate.
--
-- lock_tree_relation_blockers(rel, wanted_mode) is live: a reader holding ACCESS SHARE with an ALTER
-- queued behind it, and a SHARE holder idle in its transaction. The queued ALTER is reported even
-- though its lock is not granted, because PostgreSQL refuses a conditional acquire (what a
-- non-wraparound autovacuum makes) while a conflicting request waits; VACUUM (SKIP_LOCKED) proves it.
--
-- lock_tree_query_waits(window_start, window_end, query_ids) reads a fixed fixture, so every figure
-- is exact: five samples ten seconds apart, one waiting statement seen in two wait episodes, one root
-- statement, one waiting row with no query id. Then the same window after lock_tree_archive() has
-- moved the rows, read by a superuser and by a role that may not read the archive.
--
-- lock_tree_history_size(): one day sampled every minute must report about one day's bytes per day.
-- Before 1.7.0 it reported 1,440 times that.
--
-- Superuser needed for dblink, roles and the archive procedure.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;

CREATE EXTENSION IF NOT EXISTS pgtap;
CREATE EXTENSION IF NOT EXISTS dblink;
DO $ext$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_lock_tree')
     AND to_regclass('lock_tree') IS NULL THEN
    CREATE EXTENSION pg_lock_tree;
  END IF;
END
$ext$;

DROP TABLE IF EXISTS lt_fr_t;
CREATE TABLE lt_fr_t (id int);
INSERT INTO lt_fr_t VALUES (1);

SELECT dblink_connect('lt_fr_reader',
                      format('dbname=%s user=%s application_name=lt_fr_reader',
                             current_database(), current_user));
SELECT dblink_connect('lt_fr_alter',
                      format('dbname=%s user=%s application_name=lt_fr_alter',
                             current_database(), current_user));
SELECT dblink_connect('lt_fr_share',
                      format('dbname=%s user=%s application_name=lt_fr_share',
                             current_database(), current_user));

SELECT p AS reader_pid FROM dblink('lt_fr_reader', 'SELECT pg_backend_pid()') AS t(p int) \gset
SELECT p AS share_pid  FROM dblink('lt_fr_share',  'SELECT pg_backend_pid()') AS t(p int) \gset

-- Case 1: the reader holds ACCESS SHARE, which does not conflict with SHARE UPDATE EXCLUSIVE, and an
-- ALTER queues behind it for ACCESS EXCLUSIVE, which does.
SELECT dblink_exec('lt_fr_reader', 'BEGIN');
SELECT * FROM dblink('lt_fr_reader', 'SELECT count(*) FROM lt_fr_t') AS t(n bigint);
SELECT dblink_send_query('lt_fr_alter', 'ALTER TABLE lt_fr_t ADD COLUMN c int');

DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    EXIT WHEN EXISTS (SELECT 1 FROM pg_locks
                       WHERE NOT granted AND relation = 'lt_fr_t'::regclass
                         AND mode = 'AccessExclusiveLock');
    PERFORM pg_sleep(0.05);
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_locks
                  WHERE NOT granted AND relation = 'lt_fr_t'::regclass) THEN
    RAISE EXCEPTION 'the ALTER did not queue behind the reader after 15s';
  END IF;
END
$wait$;

CREATE TEMP TABLE lt_fr_case1 AS
SELECT * FROM lock_tree_relation_blockers('lt_fr_t');

-- The claim the function's design rests on: a conditional acquire of SHARE UPDATE EXCLUSIVE is
-- refused while only a QUEUED conflicting request exists. LOCK ... NOWAIT takes the same conditional
-- path in the lock manager that autovacuum and VACUUM (SKIP_LOCKED) take (measured: VACUUM
-- (SKIP_LOCKED) prints "skipping vacuum ... lock not available" in this state on 18), and unlike the
-- VACUUM warning its refusal comes back through dblink as an error we can read.
CREATE TEMP TABLE lt_fr_skip AS
SELECT dblink_connect('lt_fr_vac', format('dbname=%s user=%s', current_database(), current_user)) AS c;
SELECT dblink_exec('lt_fr_vac', 'BEGIN');
CREATE TEMP TABLE lt_fr_nowait AS
SELECT dblink_exec('lt_fr_vac', 'LOCK TABLE lt_fr_t IN SHARE UPDATE EXCLUSIVE MODE NOWAIT', false) AS r,
       dblink_error_message('lt_fr_vac') AS msg;
SELECT dblink_exec('lt_fr_vac', 'ROLLBACK');
SELECT dblink_disconnect('lt_fr_vac');

SELECT dblink_exec('lt_fr_reader', 'ROLLBACK');
SELECT * FROM dblink_get_result('lt_fr_alter') AS t(r text);
SELECT * FROM dblink_get_result('lt_fr_alter') AS t(r text);

-- Case 2: a SHARE holder idle in its transaction.
SELECT dblink_exec('lt_fr_share', 'BEGIN');
SELECT dblink_exec('lt_fr_share', 'LOCK TABLE lt_fr_t IN SHARE MODE');
CREATE TEMP TABLE lt_fr_case2 AS
SELECT * FROM lock_tree_relation_blockers('lt_fr_t');
CREATE TEMP TABLE lt_fr_case2_as AS
SELECT * FROM lock_tree_relation_blockers('lt_fr_t', 'AccessShareLock');
SELECT dblink_exec('lt_fr_share', 'ROLLBACK');

-- The query_waits fixture, in the past so the archive procedure can move it.
TRUNCATE lock_tree_history, lock_tree_history_archive, lock_tree_deadlock;
SELECT date_trunc('second', now()) - interval '2 hours' AS t0 \gset
INSERT INTO lock_tree_deadlock (sampled_at, deadlocks)
SELECT :'t0'::timestamptz + make_interval(secs => s), 0 FROM unnest(ARRAY[0,10,20,30,40]) AS s;
INSERT INTO lock_tree_history (sampled_at, root_pid, depth, pid, state, waiting_for, wait_age, query_id)
VALUES
  -- episode 1 of query 111: waiting since t0+5s, seen at +10 and +20
  (:'t0'::timestamptz + interval '10 s', 400, 0, 400, 'idle in transaction', NULL, NULL, 222),
  (:'t0'::timestamptz + interval '10 s', 400, 1, 501, 'active', 'ShareLock on transactionid', interval '5 s', 111),
  (:'t0'::timestamptz + interval '20 s', 400, 0, 400, 'idle in transaction', NULL, NULL, 222),
  (:'t0'::timestamptz + interval '20 s', 400, 1, 501, 'active', 'ShareLock on transactionid', interval '15 s', 111),
  -- a waiter for a table lock, which has no query id while it waits
  (:'t0'::timestamptz + interval '20 s', 400, 1, 502, 'active', 'AccessShareLock on public.x', interval '4 s', NULL),
  -- episode 2 of query 111: a new wait, started at t0+37s
  (:'t0'::timestamptz + interval '40 s', 400, 0, 400, 'idle in transaction', NULL, NULL, 222),
  (:'t0'::timestamptz + interval '40 s', 400, 1, 501, 'active', 'ShareLock on transactionid', interval '3 s', 111);

CREATE TEMP TABLE lt_fr_all AS
SELECT * FROM lock_tree_query_waits(:'t0'::timestamptz, :'t0'::timestamptz + interval '1 minute');
CREATE TEMP TABLE lt_fr_ids AS
SELECT * FROM lock_tree_query_waits(:'t0'::timestamptz, :'t0'::timestamptz + interval '1 minute',
                                    ARRAY[111, 999]::bigint[]);
CREATE TEMP TABLE lt_fr_before AS
SELECT * FROM lock_tree_query_waits(:'t0'::timestamptz - interval '1 hour', :'t0'::timestamptz,
                                    ARRAY[111]::bigint[]);
\o
\unset QUIET

SELECT plan(26);

-- ------------------------------------------------------------ relation blockers
SELECT is((SELECT pg_get_function_result('lock_tree_relation_blockers(regclass,text)'::regprocedure)),
          'TABLE(pid integer, backend_type text, state text, granted boolean, mode text, xact_age interval, state_age interval, waiting_for text, root_pid integer, depth integer, path integer[], root_state text)',
          'relation_blockers: the output columns and types are pinned');

SELECT is((SELECT count(*)::int FROM lt_fr_case1), 1,
          'a reader holding ACCESS SHARE is not reported; the ALTER queued behind it is');

SELECT is((SELECT row(granted, mode, depth, root_pid = :reader_pid, root_state)::text FROM lt_fr_case1),
          row(false, 'AccessExclusiveLock', 1, true, 'idle in transaction')::text,
          'the queued ALTER: not granted, ACCESS EXCLUSIVE, depth 1, rooted at the idle reader');

SELECT is((SELECT waiting_for FROM lt_fr_case1), 'AccessExclusiveLock on public.lt_fr_t',
          'and it says what it is waiting for');

SELECT ok((SELECT r = 'ERROR' AND msg LIKE '%could not obtain lock on relation%' FROM lt_fr_nowait),
          'a conditional SHARE UPDATE EXCLUSIVE acquire is refused while only that queued request conflicts');

SELECT is((SELECT row(pid = :share_pid, granted, mode, backend_type, state, depth, root_pid = pid,
                      path = ARRAY[pid], root_state, waiting_for IS NULL)::text FROM lt_fr_case2),
          row(true, true, 'ShareLock', 'client backend', 'idle in transaction', 0, true,
              true, 'idle in transaction', true)::text,
          'a SHARE holder that waits for nothing is its own root at depth 0');

SELECT is((SELECT count(*)::int FROM lt_fr_case2_as), 0,
          'wanted_mode is honoured: SHARE does not conflict with ACCESS SHARE');

SELECT throws_ok($$SELECT * FROM lock_tree_relation_blockers('lt_fr_t', 'Share')$$, '22023', NULL,
                 'an unknown mode name is refused, not answered with nothing');

SELECT throws_ok($$SELECT * FROM lock_tree_relation_blockers(NULL)$$, '22023', NULL,
                 'a NULL relation is refused');

SELECT is((SELECT count(*)::int FROM lock_tree_relation_blockers('lt_fr_t')), 0,
          'nothing is reported once every lock is gone');

-- ------------------------------------------------------------ query waits
SELECT is((SELECT pg_get_function_result('lock_tree_query_waits(timestamptz,timestamptz,bigint[])'::regprocedure)),
          'TABLE(query_id bigint, samples_taken bigint, sample_every interval, waiting_samples bigint, wait_episodes bigint, waited_at_least interval, longest_wait interval, first_waited_at timestamp with time zone, last_waited_at timestamp with time zone, blocking_samples bigint, unattributed_waits bigint, archive_read boolean)',
          'query_waits: the output columns and types are pinned');

SELECT is((SELECT array_agg(query_id ORDER BY query_id) FROM lt_fr_all), ARRAY[111]::bigint[],
          'with no ids given, only the query id that waited is reported (the root''s id did not wait)');

SELECT is((SELECT row(samples_taken, sample_every, waiting_samples, wait_episodes, waited_at_least,
                      longest_wait)::text FROM lt_fr_all WHERE query_id = 111),
          row(5::bigint, interval '10 s', 3::bigint, 2::bigint, interval '18 s', interval '15 s')::text,
          '111: five samples ten seconds apart, waiting in three, two episodes, 15 s + 3 s observed');

SELECT is((SELECT row(first_waited_at - :'t0'::timestamptz, last_waited_at - :'t0'::timestamptz)::text
             FROM lt_fr_all WHERE query_id = 111),
          row(interval '10 s', interval '40 s')::text,
          'first and last waited at are the first and last samples that saw it waiting');

SELECT is((SELECT unattributed_waits FROM lt_fr_all WHERE query_id = 111), 1::bigint,
          'the waiting row with no query id is counted as unattributed');

SELECT is((SELECT array_agg(query_id ORDER BY query_id) FROM lt_fr_ids), ARRAY[111, 999]::bigint[],
          'with ids given, exactly one row per id, including one that never waited');

SELECT is((SELECT row(samples_taken, waiting_samples, wait_episodes, waited_at_least, longest_wait IS NULL)::text
             FROM lt_fr_ids WHERE query_id = 999),
          row(5::bigint, 0::bigint, 0::bigint, interval '0', true)::text,
          'the id that never waited gets a zero backed by five samples');

SELECT is((SELECT blocking_samples FROM lock_tree_query_waits(:'t0'::timestamptz,
                                                               :'t0'::timestamptz + interval '1 minute',
                                                               ARRAY[222]::bigint[])),
          3::bigint,
          'blocking_samples counts the samples where the id was a root');

SELECT is((SELECT row(samples_taken, sample_every IS NULL, waiting_samples)::text FROM lt_fr_before),
          row(0::bigint, true, 0::bigint)::text,
          'a window nobody sampled says so: zero samples taken');

SELECT is((SELECT row(samples_taken, waiting_samples)::text
             FROM lock_tree_query_waits(NULL, NULL, ARRAY[111]::bigint[])),
          row(0::bigint, 0::bigint)::text,
          'a NULL window is an empty window, as on the other read-only window functions');

-- Archive the fixture, then ask the same question twice.
\set QUIET 1
\o /dev/null
CALL lock_tree_archive(interval '1 hour');
DROP ROLE IF EXISTS lt_fr_mon;
CREATE ROLE lt_fr_mon;
GRANT SELECT ON lock_tree_history, lock_tree_deadlock TO lt_fr_mon;
GRANT USAGE ON SCHEMA public TO lt_fr_mon;
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lock_tree_history), 0, 'the fixture is in the archive now');

SELECT is((SELECT row(waiting_samples, wait_episodes, waited_at_least, archive_read)::text
             FROM lock_tree_query_waits(:'t0'::timestamptz, :'t0'::timestamptz + interval '1 minute',
                                        ARRAY[111]::bigint[])),
          row(3::bigint, 2::bigint, interval '18 s', true)::text,
          'a caller who may read the archive gets the same answer from it');

SET ROLE lt_fr_mon;
SELECT is((SELECT row(samples_taken, waiting_samples, archive_read)::text
             FROM lock_tree_query_waits(:'t0'::timestamptz, :'t0'::timestamptz + interval '1 minute',
                                        ARRAY[111]::bigint[])),
          row(5::bigint, 0::bigint, false)::text,
          'a role that may not read the archive gets no error, and archive_read says the zero is partial');
RESET ROLE;

-- ------------------------------------------------------------ history_size rate
\set QUIET 1
\o /dev/null
TRUNCATE lock_tree_history, lock_tree_history_archive, lock_tree_deadlock;
INSERT INTO lock_tree_history (sampled_at, root_pid, depth, pid, state)
SELECT now() - interval '1 day' + g * interval '1 minute', 1, s, 1000 + s, 'active'
FROM generate_series(0, 1439) g, generate_series(0, 9) s;
CREATE TEMP TABLE lt_fr_size AS SELECT * FROM lock_tree_history_size();
\o
\unset QUIET

SELECT is((SELECT observed_every FROM lt_fr_size), interval '1 minute',
          'history_size: a day sampled every minute');

SELECT ok((SELECT bytes_per_day BETWEEN total_bytes * 0.95 AND total_bytes * 1.05 FROM lt_fr_size),
          'bytes_per_day is about the table''s bytes, since the table holds one day (was 1,440 times that before 1.7.0)');

SELECT ok((SELECT days_to_1gb = round((1073741824::numeric - total_bytes) / bytes_per_day, 1)
             FROM lt_fr_size),
          'and days_to_1gb is the remaining gigabyte at that rate');

\set QUIET 1
\o /dev/null
TRUNCATE lock_tree_history;
SELECT dblink_disconnect('lt_fr_reader');
SELECT dblink_disconnect('lt_fr_alter');
SELECT dblink_disconnect('lt_fr_share');
DROP TABLE lt_fr_t;
DROP TABLE lt_fr_skip, lt_fr_nowait;
REVOKE ALL ON lock_tree_history, lock_tree_deadlock FROM lt_fr_mon;
REVOKE USAGE ON SCHEMA public FROM lt_fr_mon;
DROP ROLE lt_fr_mon;
\o
\unset QUIET

SELECT * FROM finish();
