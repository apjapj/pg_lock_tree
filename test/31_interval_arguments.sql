-- test/31_interval_arguments.sql: NULL, zero and negative interval/retention arguments.
--
-- Destructive retention functions reject NULL and negative older_than with a clear error; zero is
-- valid and means "everything older than now". lock_tree_archive_find() rejects NULL or negative
-- since and negative until, while NULL/zero until and zero since are valid windows. The read-only
-- window functions accept NULL, zero and negative as empty/future windows and return no rows or a
-- neutral advice row rather than erroring. This pins all of those behaviours together.
\set ON_ERROR_STOP 1
\set QUIET 1
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS pgtap;
DO $ext$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_lock_tree')
     AND to_regclass('lock_tree') IS NULL THEN
    CREATE EXTENSION pg_lock_tree;
  END IF;
END
$ext$;
TRUNCATE lock_tree_history;
TRUNCATE lock_tree_history_archive;
TRUNCATE lock_tree_alert;
TRUNCATE lock_tree_deadlock;
INSERT INTO lock_tree_history(sampled_at, pid, root_pid, depth, state, application_name)
VALUES (now() - interval '10 days', 1, 1, 0, 'active', 'old'),
       (now() - interval '1 hour', 2, 2, 0, 'active', 'recent');
\o
\set QUIET 0

SELECT plan(42);

-- Destructive retention: NULL and negative are errors; zero is allowed.
SELECT throws_ok($$ SELECT lock_tree_prune(NULL) $$, '22023', NULL,
                 'lock_tree_prune(NULL) is refused with SQLSTATE 22023');
SELECT throws_ok($$ SELECT lock_tree_prune(interval '-1 day') $$, '22023', NULL,
                 'lock_tree_prune(negative) is refused with SQLSTATE 22023');
SELECT lives_ok($$ SELECT lock_tree_prune(interval '0') $$,
                'lock_tree_prune(zero) is accepted');

SELECT throws_ok($$ CALL lock_tree_prune_batched(NULL) $$, '22023', NULL,
                 'lock_tree_prune_batched(NULL) is refused with SQLSTATE 22023');
SELECT throws_ok($$ CALL lock_tree_prune_batched(interval '-1 day') $$, '22023', NULL,
                 'lock_tree_prune_batched(negative) is refused with SQLSTATE 22023');
CALL lock_tree_prune_batched(interval '0');
SELECT ok(true, 'lock_tree_prune_batched(zero) is accepted');

SELECT throws_ok($$ CALL lock_tree_archive(NULL) $$, '22023', NULL,
                 'lock_tree_archive(NULL) is refused with SQLSTATE 22023');
SELECT throws_ok($$ CALL lock_tree_archive(interval '-1 day') $$, '22023', NULL,
                 'lock_tree_archive(negative) is refused with SQLSTATE 22023');
CALL lock_tree_archive(interval '0');
SELECT ok(true, 'lock_tree_archive(zero) is accepted');

SELECT throws_ok($$ SELECT lock_tree_prune_alerts(NULL) $$, '22023', NULL,
                 'lock_tree_prune_alerts(NULL) is refused with SQLSTATE 22023');
SELECT throws_ok($$ SELECT lock_tree_prune_alerts(interval '-1 day') $$, '22023', NULL,
                 'lock_tree_prune_alerts(negative) is refused with SQLSTATE 22023');
SELECT lives_ok($$ SELECT lock_tree_prune_alerts(interval '0') $$,
                'lock_tree_prune_alerts(zero) is accepted');

-- Archive window: NULL/negative bounds are refused; zero and NULL until are valid.
SELECT throws_ok($$ SELECT count(*) FROM lock_tree_archive_find(NULL) $$, '22023', NULL,
                 'lock_tree_archive_find(NULL since) is refused with SQLSTATE 22023');
SELECT throws_ok($$ SELECT count(*) FROM lock_tree_archive_find(interval '-1 day') $$, '22023', NULL,
                 'lock_tree_archive_find(negative since) is refused with SQLSTATE 22023');
SELECT throws_ok($$ SELECT count(*) FROM lock_tree_archive_find(interval '1 day', interval '-1 day') $$,
                 '22023', NULL,
                 'lock_tree_archive_find(negative until) is refused with SQLSTATE 22023');
SELECT lives_ok($$ SELECT count(*) FROM lock_tree_archive_find(interval '0') $$,
                'lock_tree_archive_find(zero since) is accepted');
SELECT lives_ok($$ SELECT count(*) FROM lock_tree_archive_find(interval '0', interval '0') $$,
                'lock_tree_archive_find(zero since and until) is accepted');
SELECT lives_ok($$ SELECT count(*) FROM lock_tree_archive_find(interval '1 day', NULL) $$,
                'lock_tree_archive_find(NULL until) is accepted');

-- The zero destructive calls above removed the fixture rows; restore the two sample instants for
-- the read-only window assertions below.
INSERT INTO lock_tree_history(sampled_at, pid, root_pid, depth, state, application_name)
VALUES (now() - interval '10 days', 1, 1, 0, 'active', 'old'),
       (now() - interval '1 hour', 2, 2, 0, 'active', 'recent');

-- Read-only window functions accept NULL, zero and negative and return no rows.
SELECT is((SELECT count(*)::int FROM lock_tree_deadlocks(NULL)), 0, 'lock_tree_deadlocks(NULL) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_deadlocks(interval '0')), 0, 'lock_tree_deadlocks(zero) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_deadlocks(interval '-1 day')), 0, 'lock_tree_deadlocks(negative) returns no rows');

SELECT is((SELECT count(*)::int FROM lock_tree_duration(NULL)), 0, 'lock_tree_duration(NULL) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_duration(interval '0')), 0, 'lock_tree_duration(zero) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_duration(interval '-1 day')), 0, 'lock_tree_duration(negative) returns no rows');

SELECT is((SELECT count(*)::int FROM lock_tree_duration_by_application(NULL)), 0, 'lock_tree_duration_by_application(NULL) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_duration_by_application(interval '0')), 0, 'lock_tree_duration_by_application(zero) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_duration_by_application(interval '-1 day')), 0, 'lock_tree_duration_by_application(negative) returns no rows');

SELECT is((SELECT count(*)::int FROM lock_tree_history_statements(NULL)), 0, 'lock_tree_history_statements(NULL) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_history_statements(interval '0')), 0, 'lock_tree_history_statements(zero) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_history_statements(interval '-1 day')), 0, 'lock_tree_history_statements(negative) returns no rows');

SELECT is((SELECT count(*)::int FROM lock_tree_deadlock_participants(NULL)), 0, 'lock_tree_deadlock_participants(NULL) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_deadlock_participants(interval '0')), 0, 'lock_tree_deadlock_participants(zero) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_deadlock_participants(interval '-1 day')), 0, 'lock_tree_deadlock_participants(negative) returns no rows');

SELECT is((SELECT count(*)::int FROM lock_tree_sampling_advice(NULL)), 1, 'lock_tree_sampling_advice(NULL) returns its neutral row');
SELECT is((SELECT count(*)::int FROM lock_tree_sampling_advice(interval '0')), 1, 'lock_tree_sampling_advice(zero) returns its neutral row');
SELECT is((SELECT count(*)::int FROM lock_tree_sampling_advice(interval '-1 day')), 1, 'lock_tree_sampling_advice(negative) returns its neutral row');

SELECT is((SELECT count(*)::int FROM lock_tree_incidents(NULL)), 1, 'lock_tree_incidents(NULL max_gap) treats the NULL gap as unbounded');
SELECT is((SELECT count(*)::int FROM lock_tree_incidents(interval '0')), 2, 'lock_tree_incidents(zero max_gap) keeps separate instants separate');
SELECT is((SELECT count(*)::int FROM lock_tree_incidents(interval '-1 day')), 2, 'lock_tree_incidents(negative max_gap) does not error');
SELECT is((SELECT count(*)::int FROM lock_tree_incidents(interval '5 minutes', interval '0')), 0, 'lock_tree_incidents(zero since) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_incidents(interval '5 minutes', interval '-1 day')), 0, 'lock_tree_incidents(negative since) returns no rows');
SELECT is((SELECT count(*)::int FROM lock_tree_incidents(interval '5 minutes', NULL)), 2, 'lock_tree_incidents(NULL since) keeps the unbounded window');

SELECT * FROM finish();

\set QUIET 1
\o /dev/null
TRUNCATE lock_tree_history;
TRUNCATE lock_tree_history_archive;
TRUNCATE lock_tree_alert;
TRUNCATE lock_tree_deadlock;
\o
\unset QUIET
