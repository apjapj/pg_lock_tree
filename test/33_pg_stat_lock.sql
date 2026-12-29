-- test/33_pg_stat_lock.sql: optional PostgreSQL 19 pg_stat_lock totals.
--
-- On 19 lock_tree_wait_totals() exposes the cumulative pg_stat_lock view: one row per lock type,
-- counted only after a wait longer than deadlock_timeout ends by acquiring the lock, reset by
-- pg_stat_reset_shared('lock'). On 14 to 18 pg_stat_lock does not exist, so the function returns
-- no rows and a NOTICE, and the dynamic query is never planned or run there.
--
-- Superuser needed for dblink and pg_stat_reset_shared().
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

DROP TABLE IF EXISTS lt_pgsl_t;
CREATE TABLE lt_pgsl_t (id int);
INSERT INTO lt_pgsl_t VALUES (1);

SELECT dblink_connect('lt_pgsl_blk',
                      format('dbname=%s user=%s application_name=lt_pgsl_blk',
                             current_database(), current_user));
SELECT dblink_connect('lt_pgsl_wait',
                      format('dbname=%s user=%s application_name=lt_pgsl_wait',
                             current_database(), current_user));

-- Reset only where the view exists; on older servers the function must stay safe without it.
SELECT dblink_exec('lt_pgsl_blk',
  CASE WHEN to_regclass('pg_catalog.pg_stat_lock') IS NOT NULL
       THEN 'DO $r$ BEGIN PERFORM pg_stat_reset_shared(''lock''); END $r$'
       ELSE 'DO $r$ BEGIN NULL; END $r$' END);

SELECT dblink_exec('lt_pgsl_blk', 'BEGIN');
SELECT dblink_exec('lt_pgsl_blk', 'LOCK TABLE lt_pgsl_t IN ACCESS EXCLUSIVE MODE');
SELECT dblink_send_query('lt_pgsl_wait', 'SELECT count(*) FROM lt_pgsl_t');

DO $wait$
DECLARE
  ok boolean := false;
BEGIN
  FOR i IN 1..300 LOOP
    SELECT EXISTS (
      SELECT 1 FROM pg_locks
       WHERE NOT granted
         AND relation = 'lt_pgsl_t'::regclass
         AND clock_timestamp() - waitstart
             > current_setting('deadlock_timeout')::interval + interval '200 ms'
    ) INTO ok;
    EXIT WHEN ok;
    PERFORM pg_sleep(0.05);
  END LOOP;
  IF NOT ok THEN
    RAISE EXCEPTION 'the relation waiter did not pass deadlock_timeout after 15s';
  END IF;
END
$wait$;

SELECT dblink_exec('lt_pgsl_blk', 'COMMIT');
SELECT * FROM dblink_get_result('lt_pgsl_wait') AS t(n bigint);
SELECT * FROM dblink_get_result('lt_pgsl_wait') AS t(n bigint);

\o
\unset QUIET

SELECT plan(8);

SELECT has_function('lock_tree_wait_totals', 'lock_tree_wait_totals() exists on every version');

SELECT is((SELECT pg_get_function_result('lock_tree_wait_totals()'::regprocedure)),
          'TABLE(locktype text, waits bigint, wait_time_ms double precision, fastpath_exceeded bigint, stats_reset timestamp with time zone)',
          'the output columns and types are pinned');

SELECT ok((SELECT count(*)::int FROM lock_tree_wait_totals())
          = CASE WHEN to_regclass('pg_catalog.pg_stat_lock') IS NOT NULL THEN 12 ELSE 0 END,
          'on 19 it returns one row per lock type; on 14-18 it returns no rows safely');

SELECT is((SELECT count(*)::int FROM lock_tree_wait_totals()
           WHERE locktype IS NULL OR waits IS NULL OR wait_time_ms IS NULL
              OR fastpath_exceeded IS NULL OR stats_reset IS NULL), 0,
          'no returned column is null');

SELECT ok((SELECT coalesce(bool_or(locktype = 'relation' AND waits >= 1), false)
             FROM lock_tree_wait_totals())
          = (to_regclass('pg_catalog.pg_stat_lock') IS NOT NULL),
          'on 19 the relation wait longer than deadlock_timeout is counted; on 14-18 it is not reported');

SELECT ok((SELECT coalesce(bool_or(locktype = 'relation' AND wait_time_ms > 0), false)
             FROM lock_tree_wait_totals())
          = (to_regclass('pg_catalog.pg_stat_lock') IS NOT NULL),
          'the counted wait also adds positive wait_time_ms on 19, and nothing on 14-18');

-- Save the reset timestamp before asking for a second reset; on 14-18 this table is empty.
\set QUIET 1
\o /dev/null
CREATE TEMP TABLE lt_pgsl_before AS
SELECT stats_reset FROM lock_tree_wait_totals() LIMIT 1;

SELECT dblink_exec('lt_pgsl_blk',
  CASE WHEN to_regclass('pg_catalog.pg_stat_lock') IS NOT NULL
       THEN 'DO $r$ BEGIN PERFORM pg_stat_reset_shared(''lock''); END $r$'
       ELSE 'DO $r$ BEGIN NULL; END $r$' END);
\o
\unset QUIET

SELECT is((SELECT coalesce(sum(waits), 0)::int FROM lock_tree_wait_totals()), 0,
          'pg_stat_reset_shared(''lock'') clears the cumulative waits on 19; on 14-18 it is already empty');

SELECT ok(CASE WHEN to_regclass('pg_catalog.pg_stat_lock') IS NULL THEN true
               ELSE coalesce((SELECT bool_and(t.stats_reset > b.stats_reset)
                                FROM lock_tree_wait_totals() t
                                CROSS JOIN lt_pgsl_before b), false)
          END,
          'and on 19 the reset timestamp moves forward');

\set QUIET 1
\o /dev/null
SELECT dblink_disconnect('lt_pgsl_wait');
SELECT dblink_disconnect('lt_pgsl_blk');
DROP TABLE lt_pgsl_t;
DROP TABLE lt_pgsl_before;
\o
\unset QUIET

SELECT * FROM finish();
