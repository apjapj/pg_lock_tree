-- test/32_notify_delivery.sql: one root escalates and another stays quiet; only one notification
-- is delivered. The return value alone is not enough: a regression can send an extra payload
-- without incrementing `fired`, so this records pg_notify calls through a shadow schema.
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

DROP TABLE IF EXISTS lt32_t1 CASCADE;
DROP TABLE IF EXISTS lt32_t2 CASCADE;
DROP TABLE IF EXISTS lt32_pids CASCADE;
DROP SCHEMA IF EXISTS lt32_shadow CASCADE;
CREATE TABLE lt32_t1 (id int);
CREATE TABLE lt32_t2 (id int);
INSERT INTO lt32_t1 VALUES (1);
INSERT INTO lt32_t2 VALUES (1);
CREATE TABLE lt32_pids (name text PRIMARY KEY, pid int);
-- Since 1.7.0 every function pins search_path = pg_catalog, pg_temp, so a schema ahead of pg_catalog
-- no longer reaches the unqualified pg_notify call. The pin is lifted from the two notifying
-- functions for the length of this file's capture and put back below; test/35 checks the pin itself.
ALTER FUNCTION lock_tree_notify(text, integer, integer, interval) RESET search_path;
ALTER FUNCTION lock_tree_notify_resolved(text, integer, integer, interval) RESET search_path;
CREATE SCHEMA lt32_shadow;
CREATE TABLE lt32_shadow.notifications (seq bigserial PRIMARY KEY, channel text, payload text);
CREATE FUNCTION lt32_shadow.pg_notify(channel text, payload text)
RETURNS void LANGUAGE plpgsql AS $shadow$
BEGIN
  INSERT INTO lt32_shadow.notifications(channel, payload) VALUES (channel, payload);
END
$shadow$;
TRUNCATE lock_tree_alert;
TRUNCATE lt32_shadow.notifications;

SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt32_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['r1','r2','w1','w2','w3','w4','cap']) AS n;
INSERT INTO lt32_pids
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['r1','r2','w1','w2','w3','w4']) AS n;
SELECT dblink_exec('cap', 'SET search_path = lt32_shadow, public, pg_catalog');

SELECT dblink_exec('r1', 'BEGIN');
SELECT dblink_exec('r1', 'LOCK TABLE lt32_t1 IN ACCESS EXCLUSIVE MODE');
SELECT dblink_exec('r2', 'BEGIN');
SELECT dblink_exec('r2', 'LOCK TABLE lt32_t2 IN ACCESS EXCLUSIVE MODE');
SELECT dblink_send_query('w1', 'SELECT count(*) FROM lt32_t1');
SELECT dblink_send_query('w2', 'SELECT count(*) FROM lt32_t1');
SELECT dblink_send_query('w3', 'SELECT count(*) FROM lt32_t2');
DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    EXIT WHEN (SELECT count(*) FROM pg_stat_activity a
               JOIN lt32_pids USING (pid)
               WHERE a.wait_event_type = 'Lock') >= 3;
    PERFORM pg_sleep(0.05);
  END LOOP;
END
$wait$;
\o
\set QUIET 0

SELECT plan(7);

-- Onset: both roots are notable, so two notifications are delivered.
SELECT n AS onset FROM dblink('cap',
  'SELECT lock_tree_notify(min_blocked => 1, min_depth => NULL, min_wait => NULL)') AS t(n bigint) \gset
SELECT is(:onset::int, 2, 'onset notifies once per root');
SELECT is((SELECT count(*)::int FROM lt32_shadow.notifications), 2,
          'two onset notifications were delivered');

-- Escalate r1 only: add a third waiter behind r1. r2 is notable but unchanged.
\set QUIET 1
\o /dev/null
SELECT dblink_send_query('w4', 'SELECT count(*) FROM lt32_t1');
DO $wait2$
BEGIN
  FOR i IN 1..300 LOOP
    EXIT WHEN (SELECT count(*) FROM pg_stat_activity
               WHERE application_name = 'lt32_w4' AND wait_event_type = 'Lock') >= 1;
    PERFORM pg_sleep(0.05);
  END LOOP;
END
$wait2$;
TRUNCATE lt32_shadow.notifications;
\o
\set QUIET 0

SELECT n AS escalated FROM dblink('cap',
  'SELECT lock_tree_notify(min_blocked => 1, min_depth => NULL, min_wait => NULL)') AS t(n bigint) \gset
SELECT is(:escalated::int, 1, 'only the root that got worse is counted as notified');
SELECT is((SELECT count(*)::int FROM lt32_shadow.notifications), 1,
          'and only one notification is delivered; the quiet root must not send a second payload');
SELECT is((SELECT count(*)::int FROM lt32_shadow.notifications
           WHERE payload::jsonb ->> 'event' = 'alerting'), 1,
          'the delivered payload is one alerting event');
SELECT is((SELECT notify_count FROM lock_tree_alert WHERE application_name = 'lt32_r1'), 2,
          'the wider root has two notifications stored');
SELECT is((SELECT notify_count FROM lock_tree_alert WHERE application_name = 'lt32_r2'), 1,
          'the quiet root stays at one notification');

SELECT * FROM finish();

\set QUIET 1
\o /dev/null
SELECT pg_terminate_backend(pid) FROM lt32_pids;
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'lt32_w4';
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['r1','r2','w1','w2','w3','w4','cap'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt32_pids, lt32_t1, lt32_t2 CASCADE;
DROP SCHEMA lt32_shadow CASCADE;
ALTER FUNCTION lock_tree_notify(text, integer, integer, interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION lock_tree_notify_resolved(text, integer, integer, interval)
  SET search_path = pg_catalog, pg_temp;
TRUNCATE lock_tree_alert;
\o
\unset QUIET
