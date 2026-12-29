-- 30_prepared_chain.sql: chains, roots and consumers behind prepared transactions.
--
-- A prepared transaction is not in pg_stat_activity and its locks have NULL pid. A waiter behind
-- it gets blocked_by = {0}; a later waiter can be blocked by that waiting session alone. The
-- view must keep that second waiter in the same prepared-root chain, and every aggregate, text
-- renderer, alert sender and history consumer reads the view.
--
-- Also covers two prepared roots, a waiter behind a prepared transaction and a session, a
-- deadlock, and an ordinary session root whose output must stay the same.
--
-- Needs superuser (dblink, PREPARE TRANSACTION), max_prepared_transactions > 0 and dblink.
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

-- Wait until at least n of the listed pids are waiting on a heavyweight lock.
CREATE OR REPLACE FUNCTION public.lt30_wait_locks(pids int[], n int)
RETURNS void
LANGUAGE plpgsql
AS $fn$
DECLARE
  i int;
  seen int;
BEGIN
  FOR i IN 1..300 LOOP
    SELECT count(*) INTO seen
      FROM pg_stat_activity a
     WHERE a.pid = ANY (pids)
       AND a.wait_event_type = 'Lock';
    EXIT WHEN seen >= n;
    PERFORM pg_sleep(0.05);
  END LOOP;
  IF seen < n THEN
    RAISE EXCEPTION 'only % of % waiters reached Lock wait', seen, n;
  END IF;
END
$fn$;

CREATE OR REPLACE FUNCTION public.lt30_wait_unblocked(pids int[])
RETURNS void
LANGUAGE plpgsql
AS $fn$
DECLARE
  i int;
  left_over int;
BEGIN
  FOR i IN 1..300 LOOP
    SELECT count(*) INTO left_over
      FROM pg_stat_activity a
     WHERE a.pid = ANY (pids)
       AND a.wait_event_type = 'Lock';
    EXIT WHEN left_over = 0;
    PERFORM pg_sleep(0.05);
  END LOOP;
  IF left_over <> 0 THEN
    RAISE EXCEPTION '% sessions still waiting on a lock', left_over;
  END IF;
END
$fn$;

-- The shadow pg_notify recorder, as in test/11_alert.sql: lock_tree_notify() and
-- lock_tree_notify_resolved() call pg_notify unqualified, so a capture session with this schema
-- first records the payloads where pgTAP can read them.
DROP SCHEMA IF EXISTS lt30_shadow CASCADE;
-- Since 1.7.0 every function pins search_path = pg_catalog, pg_temp, so a schema ahead of pg_catalog
-- no longer reaches the unqualified pg_notify call. The pin is lifted from the two notifying
-- functions for the length of this file's capture and put back below; test/35 checks the pin itself.
ALTER FUNCTION lock_tree_notify(text, integer, integer, interval) RESET search_path;
ALTER FUNCTION lock_tree_notify_resolved(text, integer, integer, interval) RESET search_path;
CREATE SCHEMA lt30_shadow;
CREATE TABLE lt30_shadow.notifications (
  seq     bigserial PRIMARY KEY,
  channel text,
  payload text
);
CREATE FUNCTION lt30_shadow.pg_notify(channel text, payload text)
RETURNS void
LANGUAGE plpgsql
AS $shadow$
BEGIN
  INSERT INTO lt30_shadow.notifications(channel, payload) VALUES (channel, payload);
END
$shadow$;

SELECT dblink_connect('lt30_cap',
                      format('dbname=%s user=%s application_name=lt30_cap',
                             current_database(), current_user));
SELECT dblink_exec('lt30_cap', 'SET search_path = lt30_shadow, public, pg_catalog');

\o
\unset QUIET

SELECT plan(76);

-- ================================================================== A. one prepared root, two-deep chain
\set QUIET 1
\o /dev/null
DROP TABLE IF EXISTS lt30_pay CASCADE;
DROP TABLE IF EXISTS lt30_pids CASCADE;
CREATE TABLE lt30_pay (id int, v text);
INSERT INTO lt30_pay VALUES (1, 'seed');
CREATE TABLE lt30_pids (name text PRIMARY KEY, pid int);
SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt30_a_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['prep','a','b']) AS n;
INSERT INTO lt30_pids
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['prep','a','b']) AS n;
SELECT dblink_exec('prep', 'BEGIN');
SELECT dblink_exec('prep', 'INSERT INTO lt30_pay VALUES (2, ''prepared'')');
SELECT dblink_exec('prep', 'PREPARE TRANSACTION ''lt30_gid_a''');
SELECT dblink_send_query('a', 'SET application_name = ''lt30_a''; CREATE INDEX lt30_pay_idx ON lt30_pay (id)');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pids WHERE name = 'a')], 1);
SELECT dblink_send_query('b', 'SET application_name = ''lt30_b''; INSERT INTO lt30_pay VALUES (3, ''blocked'')');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pids WHERE name = 'b')], 1);
CREATE TEMP TABLE lt30_a_view AS SELECT * FROM lock_tree;
CREATE TEMP TABLE lt30_a_text AS SELECT lock_tree_text() AS line;
CREATE TEMP TABLE lt30_a_short AS SELECT lock_tree_text_short() AS line;
CREATE TEMP TABLE lt30_a_wide AS SELECT * FROM lock_tree_wide();
CREATE TEMP TABLE lt30_a_sum AS SELECT * FROM lock_tree_summary();
CREATE TEMP TABLE lt30_a_roots AS SELECT * FROM lock_tree_roots();
CREATE TEMP TABLE lt30_a_cmd AS SELECT * FROM lock_tree_command();
CREATE TEMP TABLE lt30_a_actions AS SELECT lock_tree_actions() AS line;
TRUNCATE lock_tree_history;
SELECT lock_tree_sample();
CREATE TEMP TABLE lt30_a_hist AS SELECT * FROM lock_tree_history;
TRUNCATE lt30_shadow.notifications;
TRUNCATE lock_tree_alert;
SELECT n AS a_notify FROM dblink('lt30_cap',
  'SELECT lock_tree_notify(min_blocked => 1, min_depth => 1, min_wait => NULL)') AS t(n bigint) \gset
CREATE TEMP TABLE lt30_a_notif AS SELECT * FROM lt30_shadow.notifications;
CREATE TEMP TABLE lt30_a_alert AS SELECT * FROM lock_tree_alert;
SELECT dblink_exec('prep', 'ROLLBACK PREPARED ''lt30_gid_a''');
SELECT public.lt30_wait_unblocked(ARRAY(SELECT pid FROM lt30_pids WHERE name IN ('a','b')));
TRUNCATE lt30_shadow.notifications;
SELECT n AS a_resolved FROM dblink('lt30_cap',
  'SELECT lock_tree_notify_resolved(min_blocked => 1, min_depth => 1, min_wait => NULL)') AS t(n bigint) \gset
CREATE TEMP TABLE lt30_a_clear AS SELECT * FROM lt30_shadow.notifications;
SELECT count(*) AS a_alert_left FROM lock_tree_alert \gset
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lt30_a_view), 3,
          'A: the prepared root, A and B are three rows in lock_tree');
SELECT is((SELECT count(*)::int FROM lt30_a_view
            WHERE root_pid = 0
              AND root_object = 'RowExclusiveLock on public.lt30_pay'),
          3, 'A: all three rows share the prepared root pid 0 and its lock object');
SELECT is((SELECT depth::int FROM lt30_a_view WHERE pid = (SELECT pid FROM lt30_pids WHERE name = 'a')), 1,
          'A: the first waiter is at depth 1');
SELECT is((SELECT depth::int FROM lt30_a_view WHERE pid = (SELECT pid FROM lt30_pids WHERE name = 'b')), 2,
          'A: the second waiter is at depth 2 under the prepared root, not under the first waiter');
SELECT is((SELECT path FROM lt30_a_view WHERE pid = (SELECT pid FROM lt30_pids WHERE name = 'b')),
          ARRAY[0, (SELECT pid FROM lt30_pids WHERE name = 'a'), (SELECT pid FROM lt30_pids WHERE name = 'b')],
          'A: the second waiter path starts at 0 and goes through the first waiter');
SELECT is((SELECT count(*)::int FROM lt30_a_text), 3, 'A: lock_tree_text() has one line per row');
SELECT ok((SELECT count(*) = 1 FROM lt30_a_text
            WHERE line LIKE '0 (RowExclusiveLock on public.lt30_pay)  %'),
          'A: lock_tree_text() renders the prepared root line at pid 0 with its lock object');
SELECT ok((SELECT count(*) = 1 FROM lt30_a_text
            WHERE line LIKE '└─' || (SELECT pid FROM lt30_pids WHERE name = 'a') || '  %'),
          'A: the first waiter is indented one level in lock_tree_text()');
SELECT ok((SELECT count(*) = 1 FROM lt30_a_text
            WHERE line LIKE '  └─' || (SELECT pid FROM lt30_pids WHERE name = 'b') || '  %'),
          'A: the second waiter is indented two levels in lock_tree_text()');
SELECT ok((SELECT count(*) = 1 FROM lt30_a_short
            WHERE line LIKE '  └─' || (SELECT pid FROM lt30_pids WHERE name = 'b') || '  %'),
          'A: lock_tree_text_short() indents the second waiter two levels too');
SELECT is((SELECT count(*)::int FROM lt30_a_wide), 1,
          'A: lock_tree_wide() returns one row for the one prepared root');
SELECT is((SELECT (min(blocked_sessions), max(blocked_sessions))::text FROM lt30_a_wide), '(2,2)',
          'A: the prepared root blocks both waiters');
SELECT is((SELECT (min(max_depth), max(max_depth))::text FROM lt30_a_wide), '(2,2)',
          'A: the prepared root chain is two deep');
SELECT is((SELECT (blocked_sessions, roots, max_depth)::text FROM lt30_a_sum),
          '(2,1,2)', 'A: lock_tree_summary() agrees: 2 blocked, 1 root, depth 2');
SELECT is((SELECT count(*)::int FROM lt30_a_roots), 1,
          'A: lock_tree_roots() returns only the prepared root');
SELECT is((SELECT (blocked_sessions, max_depth)::text FROM lt30_a_roots),
          '(2,2)', 'A: lock_tree_roots() says the prepared root blocks 2 at depth 2');
SELECT ok((SELECT strpos(suggested_action, 'ROLLBACK PREPARED ' || quote_literal('<gid>') || '.') > 0
             FROM lt30_a_roots),
          'A: suggested_action prints the complete ROLLBACK PREPARED ''<gid>''. placeholder');
SELECT is((SELECT count(*)::int FROM lt30_a_cmd), 0,
          'A: lock_tree_command() offers no session command for the prepared root');
SELECT ok((SELECT bool_and(line LIKE '%blocks 2 session(s), chain depth 2%' OR line LIKE '--%')
             AND count(*) FILTER (WHERE line LIKE '%blocks 2 session(s), chain depth 2%') = 1
             FROM lt30_a_actions AS t(line)),
          'A: lock_tree_actions() describes one root blocking 2 at depth 2');
SELECT is((SELECT count(*)::int FROM lt30_a_hist), 3,
          'A: lock_tree_sample() records three rows');
SELECT ok((SELECT count(*) = 3 FROM lt30_a_hist
            WHERE root_pid = 0
              AND root_object = 'RowExclusiveLock on public.lt30_pay'),
          'A: every sampled row belongs to the prepared root');
SELECT is((SELECT depth::int FROM lt30_a_hist
            WHERE pid = (SELECT pid FROM lt30_pids WHERE name = 'b')), 2,
          'A: sampled history keeps the second waiter at depth 2');
SELECT is(:a_notify::int, 1,
          'A: lock_tree_notify() sends one onset, not one for the waiter as a phantom root');
SELECT is((SELECT count(*)::int FROM lt30_a_notif), 1,
          'A: exactly one alerting payload is recorded');
SELECT ok((SELECT count(*) = 1
                  AND bool_and((payload::jsonb ->> 'subject') = 'RowExclusiveLock on public.lt30_pay'
                               AND (payload::jsonb ->> 'event') = 'alerting'
                               AND (payload::jsonb ->> 'blocked_sessions')::int = 2
                               AND (payload::jsonb ->> 'max_depth')::int = 2)
             FROM lt30_a_notif),
          'A: the payload names the prepared root and carries 2 blocked sessions and depth 2');
SELECT ok((SELECT count(*) = 1
                  AND bool_and(root_pid = 0
                               AND root_object = 'RowExclusiveLock on public.lt30_pay'
                               AND max_blocked_at = 2
                               AND max_depth_at = 2)
             FROM lt30_a_alert),
          'A: the alert state records the prepared root and the true high-water marks');
SELECT is(:a_resolved::int, 1, 'A: the resolver clears the prepared root once');
SELECT is((SELECT count(*)::int FROM lt30_a_clear), 1,
          'A: exactly one cleared payload is recorded');
SELECT ok((SELECT count(*) = 1
                  AND bool_and((payload::jsonb ->> 'subject') = 'RowExclusiveLock on public.lt30_pay'
                               AND (payload::jsonb ->> 'event') = 'cleared'
                               AND (payload::jsonb ->> 'notified_count')::int = 1)
             FROM lt30_a_clear),
          'A: the cleared payload pairs with the prepared root subject');
SELECT is(:a_alert_left::int, 0, 'A: clear forgets the alert state');

-- cleanup A
\set QUIET 1
\o /dev/null
SELECT pg_terminate_backend(pid) FROM lt30_pids;
SELECT pg_sleep(0.2);
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['prep','a','b'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt30_a_view, lt30_a_text, lt30_a_short, lt30_a_wide, lt30_a_sum, lt30_a_roots,
           lt30_a_cmd, lt30_a_actions, lt30_a_hist, lt30_a_notif, lt30_a_alert, lt30_a_clear,
           lt30_pids, lt30_pay CASCADE;
TRUNCATE lock_tree_history;
TRUNCATE lock_tree_alert;
\o
\unset QUIET

-- ================================================================== B. three-deep chain behind one prepared root
\set QUIET 1
\o /dev/null
DROP TABLE IF EXISTS lt30_payb CASCADE;
DROP TABLE IF EXISTS lt30_pidsb CASCADE;
CREATE TABLE lt30_payb (id int, v text);
INSERT INTO lt30_payb VALUES (1, 'seed');
CREATE TABLE lt30_pidsb (name text PRIMARY KEY, pid int);
SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt30_b_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['prep','a','b','c']) AS n;
INSERT INTO lt30_pidsb
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['prep','a','b','c']) AS n;
SELECT dblink_exec('prep', 'BEGIN');
SELECT dblink_exec('prep', 'INSERT INTO lt30_payb VALUES (2, ''prepared'')');
SELECT dblink_exec('prep', 'PREPARE TRANSACTION ''lt30_gid_b''');
SELECT dblink_send_query('a', 'CREATE INDEX lt30_payb_i1 ON lt30_payb (id)');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsb WHERE name = 'a')], 1);
SELECT dblink_send_query('b', 'INSERT INTO lt30_payb VALUES (3, ''b'')');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsb WHERE name = 'b')], 1);
SELECT dblink_send_query('c', 'CREATE INDEX lt30_payb_i2 ON lt30_payb (id)');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsb WHERE name = 'c')], 1);
CREATE TEMP TABLE lt30_b_view AS SELECT * FROM lock_tree;
CREATE TEMP TABLE lt30_b_text AS SELECT lock_tree_text() AS line;
CREATE TEMP TABLE lt30_b_wide AS SELECT * FROM lock_tree_wide();
CREATE TEMP TABLE lt30_b_sum AS SELECT * FROM lock_tree_summary();
CREATE TEMP TABLE lt30_b_roots AS SELECT * FROM lock_tree_roots();
CREATE TEMP TABLE lt30_b_actions AS SELECT lock_tree_actions() AS line;
TRUNCATE lock_tree_history;
SELECT lock_tree_sample();
CREATE TEMP TABLE lt30_b_hist AS SELECT * FROM lock_tree_history;
TRUNCATE lt30_shadow.notifications;
TRUNCATE lock_tree_alert;
SELECT n AS b_notify FROM dblink('lt30_cap',
  'SELECT lock_tree_notify(min_blocked => 1, min_depth => 1, min_wait => NULL)') AS t(n bigint) \gset
CREATE TEMP TABLE lt30_b_notif AS SELECT * FROM lt30_shadow.notifications;
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lt30_b_view), 4,
          'B: root plus three waiters are four rows');
SELECT is((SELECT string_agg(depth::text, ',' ORDER BY depth) FROM lt30_b_view), '0,1,2,3',
          'B: the deeper chain has depths 0,1,2,3');
SELECT ok((SELECT count(*) = 4 FROM lt30_b_view
            WHERE root_pid = 0 AND root_object = 'RowExclusiveLock on public.lt30_payb'),
          'B: all four rows belong to the one prepared root');
SELECT is((SELECT path FROM lt30_b_view WHERE pid = (SELECT pid FROM lt30_pidsb WHERE name = 'c')),
          ARRAY[0,
                (SELECT pid FROM lt30_pidsb WHERE name = 'a'),
                (SELECT pid FROM lt30_pidsb WHERE name = 'b'),
                (SELECT pid FROM lt30_pidsb WHERE name = 'c')],
          'B: the third waiter path is 0, A, B, C');
SELECT ok((SELECT count(*) = 1 FROM lt30_b_text
            WHERE line LIKE '    └─' || (SELECT pid FROM lt30_pidsb WHERE name = 'c') || '  %'),
          'B: lock_tree_text() indents the third waiter three levels');
SELECT ok((SELECT count(*) = 1 AND bool_and(blocked_sessions = 3 AND max_depth = 3)
             FROM lt30_b_wide),
          'B: lock_tree_wide() reports 3 sessions and depth 3');
SELECT is((SELECT (blocked_sessions, roots, max_depth)::text FROM lt30_b_sum), '(3,1,3)',
          'B: lock_tree_summary() reports 3 blocked, 1 root, depth 3');
SELECT ok((SELECT count(*) = 1 AND bool_and(blocked_sessions = 3 AND max_depth = 3)
             FROM lt30_b_roots),
          'B: lock_tree_roots() reports 3 sessions and depth 3');
SELECT ok((SELECT count(*) = 1 FROM lt30_b_actions AS t(line)
            WHERE line LIKE '%blocks 3 session(s), chain depth 3%'),
          'B: lock_tree_actions() names 3 sessions and depth 3');
SELECT is((SELECT count(*)::int FROM lt30_b_hist), 4,
          'B: history records all four rows');
SELECT ok((SELECT count(*) = 4 FROM lt30_b_hist WHERE root_pid = 0),
          'B: history keeps all four rows under the prepared root');
SELECT is(:b_notify::int, 1,
          'B: notify sends one onset for the one prepared root of the deeper chain');
SELECT ok((SELECT count(*) = 1
                  AND bool_and((payload::jsonb ->> 'blocked_sessions')::int = 3
                               AND (payload::jsonb ->> 'max_depth')::int = 3)
             FROM lt30_b_notif),
          'B: the deeper-chain payload carries 3 sessions and depth 3');

\set QUIET 1
\o /dev/null
SELECT dblink_exec('prep', 'ROLLBACK PREPARED ''lt30_gid_b''');
SELECT public.lt30_wait_unblocked(ARRAY(SELECT pid FROM lt30_pidsb WHERE name IN ('a','b','c')));
SELECT pg_terminate_backend(pid) FROM lt30_pidsb;
SELECT pg_sleep(0.2);
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['prep','a','b','c'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt30_b_view, lt30_b_text, lt30_b_wide, lt30_b_sum, lt30_b_roots, lt30_b_actions,
           lt30_b_hist, lt30_b_notif, lt30_pidsb, lt30_payb CASCADE;
TRUNCATE lock_tree_history;
TRUNCATE lock_tree_alert;
\o
\unset QUIET

-- ================================================================== C. two prepared roots, each with a two-deep chain
\set QUIET 1
\o /dev/null
DROP TABLE IF EXISTS lt30_pay1 CASCADE;
DROP TABLE IF EXISTS lt30_pay2 CASCADE;
DROP TABLE IF EXISTS lt30_pidsc CASCADE;
CREATE TABLE lt30_pay1 (id int, v text);
CREATE TABLE lt30_pay2 (id int, v text);
INSERT INTO lt30_pay1 VALUES (1, 'seed1');
INSERT INTO lt30_pay2 VALUES (1, 'seed2');
CREATE TABLE lt30_pidsc (name text PRIMARY KEY, pid int);
SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt30_c_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['prep','a1','b1','a2','b2']) AS n;
INSERT INTO lt30_pidsc
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['prep','a1','b1','a2','b2']) AS n;
SELECT dblink_exec('prep', 'BEGIN');
SELECT dblink_exec('prep', 'INSERT INTO lt30_pay1 VALUES (2, ''prepared1'')');
SELECT dblink_exec('prep', 'PREPARE TRANSACTION ''lt30_gid_c1''');
SELECT dblink_exec('prep', 'BEGIN');
SELECT dblink_exec('prep', 'INSERT INTO lt30_pay2 VALUES (2, ''prepared2'')');
SELECT dblink_exec('prep', 'PREPARE TRANSACTION ''lt30_gid_c2''');
SELECT dblink_send_query('a1', 'CREATE INDEX lt30_pay1_i ON lt30_pay1 (id)');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsc WHERE name = 'a1')], 1);
SELECT dblink_send_query('b1', 'INSERT INTO lt30_pay1 VALUES (3, ''b1'')');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsc WHERE name = 'b1')], 1);
SELECT dblink_send_query('a2', 'CREATE INDEX lt30_pay2_i ON lt30_pay2 (id)');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsc WHERE name = 'a2')], 1);
SELECT dblink_send_query('b2', 'INSERT INTO lt30_pay2 VALUES (3, ''b2'')');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsc WHERE name = 'b2')], 1);
CREATE TEMP TABLE lt30_c_view AS SELECT * FROM lock_tree;
CREATE TEMP TABLE lt30_c_text AS SELECT * FROM lock_tree_text();
CREATE TEMP TABLE lt30_c_wide AS SELECT * FROM lock_tree_wide();
CREATE TEMP TABLE lt30_c_sum AS SELECT * FROM lock_tree_summary();
CREATE TEMP TABLE lt30_c_roots AS SELECT * FROM lock_tree_roots();
TRUNCATE lock_tree_history;
SELECT lock_tree_sample();
CREATE TEMP TABLE lt30_c_hist AS SELECT * FROM lock_tree_history;
TRUNCATE lt30_shadow.notifications;
TRUNCATE lock_tree_alert;
SELECT n AS c_notify FROM dblink('lt30_cap',
  'SELECT lock_tree_notify(min_blocked => 1, min_depth => 1, min_wait => NULL)') AS t(n bigint) \gset
CREATE TEMP TABLE lt30_c_notif AS SELECT * FROM lt30_shadow.notifications;
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lt30_c_view), 6,
          'C: two prepared roots with two-deep chains are six rows');
SELECT is((SELECT count(DISTINCT root_object)::int FROM lt30_c_view),
          2, 'C: the two prepared roots remain two distinct root objects');
SELECT is((SELECT count(*)::int FROM lt30_c_view
            WHERE root_pid = 0
              AND root_object IN ('RowExclusiveLock on public.lt30_pay1',
                                  'RowExclusiveLock on public.lt30_pay2')),
          6, 'C: every row belongs to one of the two prepared roots');
SELECT is((SELECT string_agg(depth::text, ',' ORDER BY root_object, depth) FROM lt30_c_view),
          '0,1,2,0,1,2', 'C: each prepared root has depths 0,1,2');
SELECT ok((SELECT bool_and(max_depth = 2 AND blocked_sessions = 2) FROM lt30_c_wide)
            AND (SELECT count(*) = 2 FROM lt30_c_wide),
          'C: lock_tree_wide() reports two roots, each blocking 2 at depth 2');
SELECT is((SELECT (blocked_sessions, roots, max_depth)::text FROM lt30_c_sum), '(4,2,2)',
          'C: lock_tree_summary() reports 4 blocked, 2 roots, depth 2');
SELECT is((SELECT count(*)::int FROM lt30_c_roots), 2,
          'C: lock_tree_roots() reports both prepared roots');
SELECT ok((SELECT bool_and(blocked_sessions = 2 AND max_depth = 2) FROM lt30_c_roots),
          'C: both roots in lock_tree_roots() block 2 at depth 2');
SELECT is((SELECT count(*)::int FROM lt30_c_text), 6,
          'C: lock_tree_text() has six lines');
SELECT is((SELECT count(*)::int FROM lt30_c_hist), 6,
          'C: history records six rows');
SELECT is((SELECT count(*)::int FROM lt30_c_hist WHERE root_pid = 0), 6,
          'C: history keeps both prepared chains under pid 0');
SELECT is(:c_notify::int, 2,
          'C: lock_tree_notify() sends one onset for each prepared root');
SELECT is((SELECT count(*)::int FROM lt30_c_notif), 2,
          'C: exactly two alerting payloads are recorded');
SELECT ok((SELECT array_agg(payload::jsonb ->> 'subject' ORDER BY payload::jsonb ->> 'subject')
             = ARRAY['RowExclusiveLock on public.lt30_pay1',
                     'RowExclusiveLock on public.lt30_pay2']
             AND bool_and((payload::jsonb ->> 'blocked_sessions')::int = 2
                          AND (payload::jsonb ->> 'max_depth')::int = 2)
           FROM lt30_c_notif),
          'C: each payload names its own prepared root with 2 sessions and depth 2');

\set QUIET 1
\o /dev/null
SELECT dblink_exec('prep', 'ROLLBACK PREPARED ''lt30_gid_c1''');
SELECT dblink_exec('prep', 'ROLLBACK PREPARED ''lt30_gid_c2''');
SELECT public.lt30_wait_unblocked(ARRAY(SELECT pid FROM lt30_pidsc WHERE name IN ('a1','b1','a2','b2')));
SELECT pg_terminate_backend(pid) FROM lt30_pidsc;
SELECT pg_sleep(0.2);
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['prep','a1','b1','a2','b2'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt30_c_view, lt30_c_text, lt30_c_wide, lt30_c_sum, lt30_c_roots, lt30_c_hist,
           lt30_c_notif, lt30_pidsc, lt30_pay1, lt30_pay2 CASCADE;
TRUNCATE lock_tree_history;
TRUNCATE lock_tree_alert;
\o
\unset QUIET

-- ================================================================== D. waiter behind a prepared transaction and a session
\set QUIET 1
\o /dev/null
DROP TABLE IF EXISTS lt30_payd CASCADE;
DROP TABLE IF EXISTS lt30_pidsd CASCADE;
CREATE TABLE lt30_payd (id int, v text);
INSERT INTO lt30_payd VALUES (1, 'seed');
CREATE TABLE lt30_pidsd (name text PRIMARY KEY, pid int);
SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt30_d_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['prep','r','w']) AS n;
INSERT INTO lt30_pidsd
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['prep','r','w']) AS n;
SELECT dblink_exec('prep', 'BEGIN');
SELECT dblink_exec('prep', 'INSERT INTO lt30_payd VALUES (2, ''prepared'')');
SELECT dblink_exec('prep', 'PREPARE TRANSACTION ''lt30_gid_d''');
SELECT dblink_exec('r', 'BEGIN');
SELECT dblink_exec('r', 'LOCK TABLE lt30_payd IN ACCESS SHARE MODE');
SELECT dblink_send_query('w', 'BEGIN; LOCK TABLE lt30_payd IN ACCESS EXCLUSIVE MODE');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_pidsd WHERE name = 'w')], 1);
CREATE TEMP TABLE lt30_d_view AS SELECT * FROM lock_tree;
CREATE TEMP TABLE lt30_d_wide AS SELECT * FROM lock_tree_wide();
CREATE TEMP TABLE lt30_d_sum AS SELECT * FROM lock_tree_summary();
TRUNCATE lt30_shadow.notifications;
TRUNCATE lock_tree_alert;
SELECT n AS d_notify FROM dblink('lt30_cap',
  'SELECT lock_tree_notify(min_blocked => 1, min_depth => 1, min_wait => NULL)') AS t(n bigint) \gset
CREATE TEMP TABLE lt30_d_notif AS SELECT * FROM lt30_shadow.notifications;
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lt30_d_view
            WHERE root_pid = 0
              AND root_object = 'RowExclusiveLock on public.lt30_payd'
              AND depth = 0),
          1, 'D: the prepared transaction still appears as its own root');
SELECT is((SELECT count(*)::int FROM lt30_d_view
            WHERE root_pid = (SELECT pid FROM lt30_pidsd WHERE name = 'r')
              AND root_object IS NULL
              AND depth = 0),
          1, 'D: the session holder is also a root');
SELECT is((SELECT count(*)::int FROM lt30_d_view
            WHERE pid = (SELECT pid FROM lt30_pidsd WHERE name = 'w')),
          1, 'D: the waiter appears once, not once under each root');
SELECT ok((SELECT blocked_by @> ARRAY[0, (SELECT pid FROM lt30_pidsd WHERE name = 'r')]
                  AND depth = 1
                  AND root_pid = 0
                  AND root_object = 'RowExclusiveLock on public.lt30_payd'
             FROM lt30_d_view WHERE pid = (SELECT pid FROM lt30_pidsd WHERE name = 'w')),
          'D: the waiter carries both blockers and is placed on the prepared root chain');
SELECT ok((SELECT count(*) = 1 AND coalesce(bool_and(blocked_sessions = 1 AND max_depth = 1), false)
             FROM lt30_d_wide
            WHERE root_pid = 0
              AND root_object = 'RowExclusiveLock on public.lt30_payd'),
          'D: lock_tree_wide() credits the waiter to the prepared root');
SELECT is((SELECT count(*)::int FROM lt30_d_wide), 2,
          'D: both roots remain in the wide output, the session root with no waiter under it');
SELECT is((SELECT (blocked_sessions, roots, max_depth)::text FROM lt30_d_sum), '(1,2,1)',
          'D: summary reports one blocked session under two roots');
SELECT is(:d_notify::int, 1,
          'D: notify sends one onset for the prepared root');
SELECT ok((SELECT (payload::jsonb ->> 'subject') = 'RowExclusiveLock on public.lt30_payd'
             FROM lt30_d_notif),
          'D: notify names the prepared root, not the session root');

\set QUIET 1
\o /dev/null
SELECT dblink_exec('prep', 'ROLLBACK PREPARED ''lt30_gid_d''');
SELECT pg_terminate_backend(pid) FROM lt30_pidsd;
SELECT pg_sleep(0.2);
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['prep','r','w'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt30_d_view, lt30_d_wide, lt30_d_sum, lt30_d_notif, lt30_pidsd, lt30_payd CASCADE;
TRUNCATE lock_tree_history;
TRUNCATE lock_tree_alert;
\o
\unset QUIET

-- ================================================================== E. deadlock is still unchanged
\set QUIET 1
\o /dev/null
DROP TABLE IF EXISTS lt30_dead_a CASCADE;
DROP TABLE IF EXISTS lt30_dead_b CASCADE;
DROP TABLE IF EXISTS lt30_dead_pids CASCADE;
CREATE TABLE lt30_dead_a (id int);
CREATE TABLE lt30_dead_b (id int);
CREATE TABLE lt30_dead_pids (name text PRIMARY KEY, pid int);
SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt30_e_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['f','g']) AS n;
INSERT INTO lt30_dead_pids
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['f','g']) AS n;
SELECT dblink_exec('f', 'SET deadlock_timeout = ''20s''');
SELECT dblink_exec('g', 'SET deadlock_timeout = ''20s''');
SELECT dblink_exec('f', 'BEGIN');
SELECT dblink_exec('g', 'BEGIN');
SELECT dblink_exec('f', 'LOCK TABLE lt30_dead_a IN ACCESS EXCLUSIVE MODE');
SELECT dblink_exec('g', 'LOCK TABLE lt30_dead_b IN ACCESS EXCLUSIVE MODE');
SELECT dblink_send_query('f', 'LOCK TABLE lt30_dead_b IN ACCESS EXCLUSIVE MODE');
SELECT pg_sleep(0.2);
SELECT dblink_send_query('g', 'LOCK TABLE lt30_dead_a IN ACCESS EXCLUSIVE MODE');
SELECT public.lt30_wait_locks(ARRAY(SELECT pid FROM lt30_dead_pids), 2);
CREATE TEMP TABLE lt30_e_cycle AS SELECT * FROM lock_tree_deadlock_cycle();
CREATE TEMP TABLE lt30_e_view AS SELECT * FROM lock_tree
 WHERE pid IN (SELECT pid FROM lt30_dead_pids);
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lt30_e_view), 2,
          'E: both deadlock participants remain in the view');
SELECT ok((SELECT bool_and(depth = 0 AND root_pid = pid AND cardinality(blocked_by) > 0)
             FROM lt30_e_view),
          'E: each cycle member is still its own depth-0 root with its blocked_by');
SELECT is((SELECT count(*)::int FROM lt30_e_cycle), 2,
          'E: lock_tree_deadlock_cycle() still names both participants');

\set QUIET 1
\o /dev/null
SELECT pg_terminate_backend(pid) FROM lt30_dead_pids;
SELECT pg_sleep(0.2);
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['f','g'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt30_e_cycle, lt30_e_view, lt30_dead_pids, lt30_dead_a, lt30_dead_b CASCADE;
\o
\unset QUIET

-- ================================================================== F. ordinary session root is unchanged
\set QUIET 1
\o /dev/null
DROP TABLE IF EXISTS lt30_ord CASCADE;
DROP TABLE IF EXISTS lt30_ord_pids CASCADE;
CREATE TABLE lt30_ord (id int, v text);
INSERT INTO lt30_ord VALUES (1, 'seed');
CREATE TABLE lt30_ord_pids (name text PRIMARY KEY, pid int);
SELECT dblink_connect(n, format('dbname=%s user=%s application_name=lt30_f_%s',
                                 current_database(), current_user, n))
FROM unnest(ARRAY['r','a','b']) AS n;
INSERT INTO lt30_ord_pids
SELECT n, (SELECT p FROM dblink(n, 'SELECT pg_backend_pid()') AS t(p int))
FROM unnest(ARRAY['r','a','b']) AS n;
SELECT dblink_exec('r', 'BEGIN');
SELECT dblink_exec('r', 'LOCK TABLE lt30_ord IN ACCESS EXCLUSIVE MODE');
SELECT dblink_send_query('a', 'CREATE INDEX lt30_ord_i ON lt30_ord (id)');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_ord_pids WHERE name = 'a')], 1);
SELECT dblink_send_query('b', 'INSERT INTO lt30_ord VALUES (3, ''b'')');
SELECT public.lt30_wait_locks(ARRAY[(SELECT pid FROM lt30_ord_pids WHERE name = 'b')], 1);
CREATE TEMP TABLE lt30_f_view AS SELECT * FROM lock_tree;
CREATE TEMP TABLE lt30_f_text AS SELECT lock_tree_text() AS line;
CREATE TEMP TABLE lt30_f_wide AS SELECT * FROM lock_tree_wide();
CREATE TEMP TABLE lt30_f_sum AS SELECT * FROM lock_tree_summary();
\o
\unset QUIET

SELECT is((SELECT count(*)::int FROM lt30_f_view), 3,
          'F: the ordinary chain still has root, first and second waiter');
SELECT ok((SELECT count(*) = 3 FROM lt30_f_view
            WHERE root_pid = (SELECT pid FROM lt30_ord_pids WHERE name = 'r')
              AND root_object IS NULL),
          'F: all three rows have the session root and a NULL root_object');
SELECT is((SELECT string_agg(depth::text, ',' ORDER BY depth) FROM lt30_f_view), '0,1,2',
          'F: the ordinary chain depths are 0,1,2');
SELECT is((SELECT path FROM lt30_f_view WHERE pid = (SELECT pid FROM lt30_ord_pids WHERE name = 'b')),
          ARRAY[(SELECT pid FROM lt30_ord_pids WHERE name = 'r'),
                (SELECT pid FROM lt30_ord_pids WHERE name = 'a'),
                (SELECT pid FROM lt30_ord_pids WHERE name = 'b')],
          'F: the ordinary second waiter path is unchanged');
SELECT ok((SELECT count(*) = 1 FROM lt30_f_text
            WHERE line LIKE '  └─' || (SELECT pid FROM lt30_ord_pids WHERE name = 'b') || '  %'),
          'F: the ordinary text indentation is unchanged');
SELECT is((SELECT (blocked_sessions, max_depth)::text FROM lt30_f_wide), '(2,2)',
          'F: the ordinary wide output is unchanged');
SELECT is((SELECT (blocked_sessions, roots, max_depth)::text FROM lt30_f_sum), '(2,1,2)',
          'F: the ordinary summary is unchanged');

\set QUIET 1
\o /dev/null
SELECT pg_terminate_backend(pid) FROM lt30_ord_pids;
SELECT pg_sleep(0.2);
DO $disc$ DECLARE c text; BEGIN
  FOREACH c IN ARRAY ARRAY['r','a','b'] LOOP
    BEGIN PERFORM dblink_disconnect(c); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END $disc$;
DROP TABLE lt30_f_view, lt30_f_text, lt30_f_wide, lt30_f_sum, lt30_ord_pids, lt30_ord CASCADE;
DO $disc$ BEGIN
  BEGIN PERFORM dblink_disconnect('lt30_cap'); EXCEPTION WHEN OTHERS THEN NULL; END;
END $disc$;
DROP SCHEMA lt30_shadow CASCADE;
ALTER FUNCTION lock_tree_notify(text, integer, integer, interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION lock_tree_notify_resolved(text, integer, integer, interval)
  SET search_path = pg_catalog, pg_temp;
DROP FUNCTION public.lt30_wait_locks(int[], int);
DROP FUNCTION public.lt30_wait_unblocked(int[]);
\o
\unset QUIET

SELECT * FROM finish();
