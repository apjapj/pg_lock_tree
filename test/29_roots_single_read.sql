-- test/29_roots_single_read.sql: lock_tree_roots() must read the tree once.
--
-- The function joins lock_tree to itself to pair each root with its waiters. Until 1.2.1 it
-- referenced the view twice, so PostgreSQL planned and ran the view's whole CTE chain twice - and,
-- the part that matters more than the milliseconds, the two evaluations were two snapshots: the
-- view reads pg_stat_activity and pg_locks through volatile functions, so the root side and the
-- waiter side could disagree mid-query and join a row against a later snapshot of itself. 1.2.1
-- reads the tree ONCE through a MATERIALIZED CTE, which is what makes the second reference to the
-- CTE reuse the first read rather than re-plan the view.
--
-- The results are identical with and without the fix, so no behavioural assertion can see it. This
-- asserts on the SOURCE, out of the catalog, for the reason test/19 gives: the source is
-- deterministic and it fails loudly when the shape regresses, where a plan or a timing assertion
-- depends on version, statistics and fixture size.
--
-- Needs no dblink and no fixture.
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

-- Read the body the server would run, not the file. \y anchors the end of lock_tree, so the
-- function's own name (lock_tree_roots) cannot satisfy the reference count.
SELECT (SELECT count(*) FROM regexp_matches(
          pg_get_functiondef('lock_tree_roots()'::regprocedure),
          'AS[[:space:]]+MATERIALIZED', 'g'))
         AS materialised,
       (SELECT count(*) FROM regexp_matches(
          pg_get_functiondef('lock_tree_roots()'::regprocedure),
          '(FROM|JOIN)[[:space:]]+[^[:space:]]*lock_tree\y', 'g'))
         AS view_refs
\gset
\o
\set QUIET 0

SELECT plan(3);

SELECT is(:view_refs::int, 1,
          'lock_tree_roots() reads the tree once. Two references were two evaluations, which is the '
          || 'consistency hole: the view reads pg_stat_activity and pg_locks through volatile '
          || 'functions, so the root side and the waiter side could be different moments');

SELECT is(:materialised::int, 1,
          'and that one read is MATERIALIZED, so the second reference in the self-join reuses it '
          || 'instead of re-planning the view. A single reference inside a plain CTE would be '
          || 'inlined back into both join sides and evaluated twice again');

SELECT lives_ok('SELECT * FROM lock_tree_roots()',
                'and the function still runs');

SELECT * FROM finish();
