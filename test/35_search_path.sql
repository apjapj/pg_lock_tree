-- test/35_search_path.sql: no function follows the caller's search_path to a planted look-alike.
--
-- Every function and procedure runs with search_path = pg_catalog, pg_temp (the three formatting
-- helpers have a SQL-standard body instead, resolved at CREATE EXTENSION). This plants, in a schema
-- placed ahead of pg_catalog on the caller's path, functions with the catalog's names and better or
-- identical argument types, the = and < operators the bodies use, and a pg_stat_statements view; and
-- in pg_temp, which an unpinned function searches FIRST for relations when the path leaves it out,
-- views named pg_locks and pg_stat_activity. Every planted object raises. Then every function is
-- called with a live blocking chain and sampled history, so the plpgsql branches that only run when
-- there is something to report run too, and every procedure is called on a row it has to move.
--
-- Each function call plants, calls and rolls back inside one subtransaction, so pgTAP itself never
-- runs with the planted path. The procedures commit, so they are called at the top level with the
-- objects planted for the length of the CALL, and checked by what they did.
--
-- Superuser needed for dblink, CREATE OPERATOR in a fresh schema and the archive procedure.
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

-- The schema the functions are in. ci/job.sh loads the release script without CREATE EXTENSION, so
-- this is found from the functions themselves rather than from pg_extension.
SELECT n.nspname AS ext_schema
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE p.proname = 'lock_tree_roots' \gset

-- The look-alikes. Each function raises with its own name, so a failure says which one was reached.
CREATE FUNCTION pg_temp.lt_sp_plant() RETURNS void LANGUAGE plpgsql AS $plant$
DECLARE
  f record;
BEGIN
  EXECUTE 'CREATE SCHEMA lt_sp_evil';
  FOR f IN SELECT * FROM (VALUES
      ('format',                 'text, integer',                     'text'),
      ('format',                 'text, bigint',                      'text'),
      ('format',                 'text, text',                        'text'),
      ('left',                   'text, integer',                     'text'),
      ('length',                 'text',                              'integer'),
      ('lower',                  'text',                              'text'),
      ('regexp_replace',         'text, text, text',                  'text'),
      ('date_trunc',             'text, timestamp with time zone',    'timestamp with time zone'),
      ('now',                    '',                                  'timestamp with time zone'),
      ('statement_timestamp',    '',                                  'timestamp with time zone'),
      ('clock_timestamp',        '',                                  'timestamp with time zone'),
      ('pg_blocking_pids',       'integer',                           'integer[]'),
      ('pg_backend_pid',         '',                                  'integer'),
      ('current_setting',        'text',                              'text'),
      ('current_database',       '',                                  'name'),
      ('to_regclass',            'text',                              'regclass'),
      ('has_table_privilege',    'text, text',                        'boolean'),
      ('round',                  'numeric, integer',                  'numeric'),
      ('pg_notify',              'text, text',                        'void'),
      ('pg_total_relation_size', 'regclass',                          'bigint'),
      ('array_to_string',        'anyarray, text',                    'text'),
      ('lt_sp_bool',             'integer, integer',                  'boolean'),
      ('lt_sp_bool',             'text, text',                        'boolean'),
      ('lt_sp_bool',             'interval, interval',                'boolean')
    ) AS v(name, args, ret)
  LOOP
    EXECUTE format('CREATE FUNCTION lt_sp_evil.%I(%s) RETURNS %s LANGUAGE plpgsql AS %L',
                   f.name, f.args, f.ret,
                   format('BEGIN RAISE EXCEPTION ''planted lt_sp_evil.%s(%s) was called''; END',
                          f.name, f.args));
  END LOOP;
  EXECUTE 'CREATE OPERATOR lt_sp_evil.= (LEFTARG = integer, RIGHTARG = integer,
                                         FUNCTION = lt_sp_evil.lt_sp_bool)';
  EXECUTE 'CREATE OPERATOR lt_sp_evil.= (LEFTARG = text, RIGHTARG = text,
                                         FUNCTION = lt_sp_evil.lt_sp_bool)';
  EXECUTE 'CREATE OPERATOR lt_sp_evil.< (LEFTARG = interval, RIGHTARG = interval,
                                         FUNCTION = lt_sp_evil.lt_sp_bool)';
  -- Columns as lock_tree_statements() reads them, so the only error is the planted one.
  EXECUTE 'CREATE FUNCTION lt_sp_evil.lt_sp_rows()
             RETURNS TABLE (queryid bigint, query text, calls bigint, total_exec_time float8,
                            mean_exec_time float8, rows bigint)
             LANGUAGE plpgsql AS
             $b$BEGIN RAISE EXCEPTION ''planted relation was read''; END$b$';
  EXECUTE 'CREATE VIEW lt_sp_evil.pg_stat_statements AS SELECT * FROM lt_sp_evil.lt_sp_rows()';
  EXECUTE 'CREATE TEMP VIEW pg_locks AS SELECT * FROM lt_sp_evil.lt_sp_rows()';
  EXECUTE 'CREATE TEMP VIEW pg_stat_activity AS SELECT * FROM lt_sp_evil.lt_sp_rows()';
  -- Types too: a type name that is not a keyword (text, but not integer) is looked up on the path,
  -- and pg_temp comes first there when the path leaves it out.
  FOR f IN SELECT unnest(ARRAY['text', 'name', 'regclass', 'timestamptz', 'oid', 'json', 'jsonb',
                               'bool', 'int4', 'int8', 'float8', 'tid']) AS name
  LOOP
    EXECUTE format('CREATE TYPE pg_temp.%I AS (lt_sp_planted int)', f.name);
  END LOOP;
END
$plant$;

CREATE FUNCTION pg_temp.lt_sp_unplant() RETURNS void LANGUAGE plpgsql AS $unplant$
BEGIN
  EXECUTE 'DROP VIEW IF EXISTS pg_temp.pg_locks, pg_temp.pg_stat_activity';
  EXECUTE 'DROP SCHEMA IF EXISTS lt_sp_evil CASCADE';
  EXECUTE 'DROP TYPE IF EXISTS pg_temp.text, pg_temp.name, pg_temp.regclass, pg_temp.timestamptz,
                               pg_temp.oid, pg_temp.json, pg_temp.jsonb, pg_temp.bool, pg_temp.int4,
                               pg_temp.int8, pg_temp.float8, pg_temp.tid';
END
$unplant$;

-- Plant, put lt_sp_evil first, run q, and roll all of it back. NULL when q ran; the error when not.
CREATE FUNCTION pg_temp.lt_sp_try(q text, ext text) RETURNS text LANGUAGE plpgsql AS $try$
BEGIN
  BEGIN
    PERFORM pg_temp.lt_sp_plant();
    PERFORM set_config('search_path', format('lt_sp_evil, %I, pg_catalog', ext), true);
    EXECUTE 'SELECT count(*) FROM (' || q || ') s';
    RAISE EXCEPTION 'lt_sp ok' USING ERRCODE = 'P0L71';
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = 'P0L71' THEN
      RETURN NULL;
    END IF;
    RETURN SQLERRM;
  END;
END
$try$;

-- A live chain: a root idle in its transaction holding SHARE, an ALTER queued behind it, and a reader
-- queued behind the ALTER, so the tree has depth 2 and something for notify to report.
DROP TABLE IF EXISTS lt_sp_t;
CREATE TABLE lt_sp_t (id int);
SELECT dblink_connect('lt_sp_root',
                      format('dbname=%s user=%s application_name=lt_sp_root',
                             current_database(), current_user));
SELECT dblink_connect('lt_sp_alter',
                      format('dbname=%s user=%s application_name=lt_sp_alter',
                             current_database(), current_user));
SELECT dblink_connect('lt_sp_reader',
                      format('dbname=%s user=%s application_name=lt_sp_reader',
                             current_database(), current_user));
SELECT p AS root_pid FROM dblink('lt_sp_root', 'SELECT pg_backend_pid()') AS t(p int) \gset
SELECT dblink_exec('lt_sp_root', 'BEGIN');
SELECT dblink_exec('lt_sp_root', 'LOCK lt_sp_t IN SHARE MODE');
SELECT dblink_send_query('lt_sp_alter', 'ALTER TABLE lt_sp_t ADD COLUMN c int');
DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    EXIT WHEN EXISTS (SELECT 1 FROM pg_locks
                       WHERE NOT granted AND relation = 'lt_sp_t'::regclass);
    PERFORM pg_sleep(0.05);
  END LOOP;
END
$wait$;
SELECT dblink_send_query('lt_sp_reader', 'SELECT count(*) FROM lt_sp_t');
DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    EXIT WHEN (SELECT count(*) FROM pg_locks
                WHERE NOT granted AND relation = 'lt_sp_t'::regclass) >= 2;
    PERFORM pg_sleep(0.05);
  END LOOP;
  IF (SELECT count(*) FROM pg_locks WHERE NOT granted AND relation = 'lt_sp_t'::regclass) < 2 THEN
    RAISE EXCEPTION 'the chain did not form after 15s';
  END IF;
END
$wait$;
SELECT pg_sleep(1.1);
SELECT lock_tree_sample();
SELECT pg_sleep(1.1);
SELECT lock_tree_sample();

-- One call per function. A new function the list does not name fails the coverage test below.
CREATE TEMP TABLE lt_sp_calls (fn name, q text);
INSERT INTO lt_sp_calls VALUES
  ('lock_tree_roots',                   'SELECT * FROM lock_tree_roots()'),
  ('lock_tree_root_holds',              'SELECT * FROM lock_tree_root_holds()'),
  ('lock_tree_deadlock_cycle',          'SELECT * FROM lock_tree_deadlock_cycle()'),
  ('lock_tree_backend',                 format('SELECT * FROM lock_tree_backend(%s)', :root_pid)),
  ('lock_tree_wait_totals',             'SELECT * FROM lock_tree_wait_totals()'),
  ('lock_tree_age',                     'SELECT lock_tree_age(interval ''90 seconds'')'),
  ('lock_tree_mode_short',              'SELECT lock_tree_mode_short(''AccessExclusiveLock'')'),
  ('lock_tree_state_short',             'SELECT lock_tree_state_short(''idle in transaction'')'),
  ('lock_tree_lines',                   'SELECT * FROM lock_tree_lines(60, true)'),
  ('lock_tree_text',                    'SELECT * FROM lock_tree_text()'),
  ('lock_tree_text_short',              'SELECT * FROM lock_tree_text_short()'),
  ('lock_tree_actions',                 'SELECT * FROM lock_tree_actions()'),
  ('lock_tree_command',                 'SELECT * FROM lock_tree_command()'),
  ('lock_tree_deadlocks',               'SELECT * FROM lock_tree_deadlocks()'),
  ('lock_tree_wide',                    'SELECT * FROM lock_tree_wide()'),
  ('lock_tree_deadlock_participants',   'SELECT * FROM lock_tree_deadlock_participants()'),
  ('lock_tree_summary',                 'SELECT * FROM lock_tree_summary()'),
  ('lock_tree_statements',              'SELECT * FROM lock_tree_statements()'),
  ('lock_tree_policy_key',              'SELECT lock_tree_policy_key(1, 1, interval ''0'')'),
  ('lock_tree_notify',                  'SELECT lock_tree_notify(''lt_sp'', 1, 1, interval ''0'')'),
  ('lock_tree_prune_alerts',            'SELECT lock_tree_prune_alerts(interval ''0'')'),
  ('lock_tree_sampling_advice',         'SELECT * FROM lock_tree_sampling_advice()'),
  ('lock_tree_redact',                  'SELECT lock_tree_redact(''SELECT 1 WHERE x = ''''secret'''''')'),
  ('lock_tree_sample',                  'SELECT lock_tree_sample()'),
  ('lock_tree_prune',                   'SELECT lock_tree_prune(interval ''30 days'')'),
  ('lock_tree_incidents',               'SELECT * FROM lock_tree_incidents()'),
  ('lock_tree_history_size',            'SELECT * FROM lock_tree_history_size()'),
  ('lock_tree_archive_find',            'SELECT * FROM lock_tree_archive_find(interval ''30 days'')'),
  ('lock_tree_archive_since_guard',     'SELECT lock_tree_archive_since_guard(interval ''1 day'')'),
  ('lock_tree_notify_resolved',         'SELECT lock_tree_notify_resolved(''lt_sp_none'', 1, 1, interval ''0'')'),
  ('lock_tree_duration',                'SELECT * FROM lock_tree_duration()'),
  ('lock_tree_duration_by_application', 'SELECT * FROM lock_tree_duration_by_application()'),
  ('lock_tree_history_statements',      'SELECT * FROM lock_tree_history_statements()'),
  ('lock_tree_replay',                  'SELECT * FROM lock_tree_replay()'),
  ('lock_tree_replay_text',             'SELECT * FROM lock_tree_replay_text()'),
  ('lock_tree_relation_blockers',       format('SELECT * FROM lock_tree_relation_blockers(%s::pg_catalog.oid::pg_catalog.regclass)',
                                               'lt_sp_t'::regclass::oid)),
  ('lock_tree_query_waits',             format('SELECT * FROM lock_tree_query_waits(%L::pg_catalog.timestamptz)',
                                               now() - interval '1 hour'));

-- notify_resolved has to find a notified root that has cleared to reach its reporting branch: an
-- alert row for a root that is not in the tree any more.
SELECT lock_tree_notify('lt_sp_none', 1, 1, interval '0');
UPDATE lock_tree_alert SET root_pid = -1 WHERE channel = 'lt_sp_none';

CREATE TEMP TABLE lt_sp_result AS
SELECT fn, q, pg_temp.lt_sp_try(q, :'ext_schema') AS err FROM lt_sp_calls;

-- The procedures, at the top level because they commit: plant, put lt_sp_evil first, CALL, unplant.
-- Errors do not stop the file here, so a failure shows as the row left behind, below.
SELECT count(*) AS archived_before FROM lock_tree_history_archive
 WHERE application_name = 'lt_sp_archive' \gset
INSERT INTO lock_tree_history (sampled_at, root_pid, depth, pid, state, application_name)
VALUES (now() - interval '2 days', 1, 0, 1, 'active', 'lt_sp_archive');

\set ON_ERROR_STOP 0
SELECT pg_temp.lt_sp_plant();
SELECT set_config('search_path', format('lt_sp_evil, %I, pg_catalog', :'ext_schema'), false);
CALL lock_tree_archive(interval '1 day');
RESET search_path;
SELECT pg_temp.lt_sp_unplant();
\set ON_ERROR_STOP 1

INSERT INTO lock_tree_history (sampled_at, root_pid, depth, pid, state, application_name)
VALUES (now() - interval '2 days', 2, 0, 2, 'active', 'lt_sp_prune');

\set ON_ERROR_STOP 0
SELECT pg_temp.lt_sp_plant();
SELECT set_config('search_path', format('lt_sp_evil, %I, pg_catalog', :'ext_schema'), false);
CALL lock_tree_prune_batched(interval '1 day', 100);
RESET search_path;
SELECT pg_temp.lt_sp_unplant();
\set ON_ERROR_STOP 1

-- lock_tree_sample() is SECURITY DEFINER. A role with nothing but EXECUTE on it creates, in its own
-- pg_temp, objects named after the two catalog views the sampler reads by name, pg_stat_database and
-- pg_stat_activity: a view that calls the role's own function, which reports whose rights it ran
-- with; a table holding forged figures; and types named after catalog types. Before 1.7.0 the
-- function's search_path was pg_catalog alone, so pg_temp was searched first, the view was read and
-- the role's function ran as the extension's owner. Each case runs on its own, while the chain above
-- is still live so the sample writes history rows.
DROP ROLE IF EXISTS lt_sp_mon;
CREATE ROLE lt_sp_mon;
GRANT EXECUTE ON FUNCTION lock_tree_sample() TO lt_sp_mon;
SET ROLE lt_sp_mon;
CREATE FUNCTION pg_temp.lt_sp_who() RETURNS bigint LANGUAGE plpgsql AS $who$
BEGIN
  RAISE EXCEPTION 'the caller''s temporary object ran as %', current_user;
END
$who$;
CREATE TEMP TABLE lt_sp_escalation (name text, outcome text);
CREATE FUNCTION pg_temp.lt_sp_sample_as_caller(name text) RETURNS void LANGUAGE plpgsql AS $case$
BEGIN
  BEGIN
    PERFORM lock_tree_sample();
    INSERT INTO lt_sp_escalation VALUES (name, 'sampled');
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO lt_sp_escalation VALUES (name, SQLERRM);
  END;
END
$case$;

CREATE TEMP VIEW pg_stat_database AS
  SELECT current_database()::name AS datname, pg_temp.lt_sp_who() AS deadlocks;
SELECT pg_temp.lt_sp_sample_as_caller('a temporary view named pg_stat_database');
DROP VIEW pg_temp.pg_stat_database;

CREATE TEMP VIEW pg_stat_activity AS
  SELECT a.pid, pg_temp.lt_sp_who() AS query_id FROM pg_catalog.pg_stat_activity a;
SELECT pg_temp.lt_sp_sample_as_caller('a temporary view named pg_stat_activity');
DROP VIEW pg_temp.pg_stat_activity;

CREATE TEMP TABLE pg_stat_database AS
  SELECT current_database()::name AS datname, 987654321::bigint AS deadlocks;
SELECT pg_temp.lt_sp_sample_as_caller('a temporary table named pg_stat_database');
DROP TABLE pg_temp.pg_stat_database;

CREATE TEMP TABLE pg_stat_activity AS
  SELECT a.pid, 424242::bigint AS query_id FROM pg_catalog.pg_stat_activity a;
SELECT pg_temp.lt_sp_sample_as_caller('a temporary table named pg_stat_activity');
DROP TABLE pg_temp.pg_stat_activity;

CREATE TYPE pg_temp.text AS (lt_sp_planted int);
CREATE TYPE pg_temp.name AS (lt_sp_planted int);
CREATE TYPE pg_temp.regclass AS (lt_sp_planted int);
CREATE TYPE pg_temp.timestamptz AS (lt_sp_planted int);
CREATE TYPE pg_temp.oid AS (lt_sp_planted int);
CREATE TYPE pg_temp.bool AS (lt_sp_planted int);
CREATE TYPE pg_temp.int4 AS (lt_sp_planted int);
CREATE TYPE pg_temp.int8 AS (lt_sp_planted int);
SELECT pg_temp.lt_sp_sample_as_caller('temporary types named after catalog types');
DROP TYPE pg_temp.text, pg_temp.name, pg_temp.regclass, pg_temp.timestamptz, pg_temp.oid,
          pg_temp.bool, pg_temp.int4, pg_temp.int8;

DROP FUNCTION pg_temp.lt_sp_sample_as_caller(text);
DROP FUNCTION pg_temp.lt_sp_who();
RESET ROLE;

SELECT dblink_exec('lt_sp_root', 'ROLLBACK');
SELECT * FROM dblink_get_result('lt_sp_alter') AS t(r text);
SELECT * FROM dblink_get_result('lt_sp_alter') AS t(r text);
SELECT * FROM dblink_get_result('lt_sp_reader') AS t(r text);
SELECT * FROM dblink_get_result('lt_sp_reader') AS t(r text);
SELECT dblink_disconnect('lt_sp_root');
SELECT dblink_disconnect('lt_sp_alter');
SELECT dblink_disconnect('lt_sp_reader');

\o
SELECT plan(48);

-- The plants work: an unqualified call from a query that does not pin its path reaches them.
SELECT is(pg_temp.lt_sp_try('SELECT format(''%s'', 1)', :'ext_schema'),
          'planted lt_sp_evil.format(text, integer) was called',
          'the planted format(text, integer) catches an unpinned call');

SELECT is(err, NULL, fn || '() ignores look-alikes on the caller''s search_path')
  FROM lt_sp_result ORDER BY fn;

SELECT is(
  (SELECT count(*) FROM lock_tree_history_archive WHERE application_name = 'lt_sp_archive'),
  :archived_before::bigint + 1,
  'lock_tree_archive() moved its row with look-alikes on the caller''s search_path');

SELECT is(
  (SELECT count(*) FROM lock_tree_history WHERE application_name = 'lt_sp_prune'),
  0::bigint,
  'lock_tree_prune_batched() deleted its row with look-alikes on the caller''s search_path');

SELECT is(
  ARRAY(SELECT p.proname::text
          FROM pg_proc p
          JOIN pg_namespace n ON n.oid = p.pronamespace AND n.nspname = :'ext_schema'
         WHERE p.prokind = 'f' AND p.proname LIKE 'lock\_tree\_%'
           AND p.proname NOT IN (SELECT fn FROM lt_sp_calls)
         ORDER BY 1),
  '{}'::text[],
  'every function of the extension is called above');

SELECT is(outcome, 'sampled',
          'lock_tree_sample() ignores ' || name || ' created by a caller with EXECUTE on it')
  FROM lt_sp_escalation ORDER BY name;

SELECT is((SELECT count(*) FROM lock_tree_deadlock WHERE deadlocks = 987654321), 0::bigint,
          'and records the real deadlock count, not the figure in the caller''s table');

SELECT is((SELECT count(*) FROM lock_tree_history WHERE query_id = 424242), 0::bigint,
          'and the real query ids, not the ones in the caller''s table');

SELECT * FROM finish();

DELETE FROM lock_tree_history WHERE application_name IN ('lt_sp_archive', 'lt_sp_prune');
DELETE FROM lock_tree_history_archive WHERE application_name = 'lt_sp_archive';
DELETE FROM lock_tree_alert WHERE channel IN ('lt_sp', 'lt_sp_none');
DROP TABLE lt_sp_t;
DROP TABLE lt_sp_escalation;
DELETE FROM lock_tree_deadlock WHERE deadlocks = 987654321;
DELETE FROM lock_tree_history WHERE query_id = 424242;
REVOKE EXECUTE ON FUNCTION lock_tree_sample() FROM lt_sp_mon;
DROP ROLE lt_sp_mon;
