/* pg_lock_tree--1.5.3--1.6.0.sql
 *
 * 1.6.0 adds lock_tree_wait_totals(), the optional PostgreSQL 19 pg_stat_lock totals.
 *
 * Additive: one function and its COMMENT. No existing object, column, signature or grant changes.
 * On PostgreSQL 14 to 18 the function guards the absent view and returns no rows with a NOTICE;
 * the dynamic query is not planned or run there.
 */
\echo Use "ALTER EXTENSION pg_lock_tree UPDATE TO '1.6.0'" to load this file. \quit

-- Cluster-wide cumulative lock-wait totals, from PostgreSQL 19's pg_stat_lock. One row per lock
-- type; the figures cover every database in the cluster since stats_reset and count only waits
-- that ended by acquiring the lock after waiting longer than deadlock_timeout. PostgreSQL 14-18
-- have no pg_stat_lock: there this returns no rows and a NOTICE, and the dynamic query is never
-- planned or run.
CREATE FUNCTION @extschema@.lock_tree_wait_totals()
RETURNS TABLE (
  locktype          text,
  waits             bigint,
  wait_time_ms      double precision,
  fastpath_exceeded bigint,
  stats_reset       timestamptz
)
LANGUAGE plpgsql VOLATILE
AS $$
BEGIN
  IF current_setting('server_version_num')::int < 190000
     OR to_regclass('pg_catalog.pg_stat_lock') IS NULL THEN
    RAISE NOTICE
      'lock_tree_wait_totals() needs PostgreSQL 19 or later (pg_stat_lock); this server is %',
      current_setting('server_version');
    RETURN;
  END IF;
  RETURN QUERY EXECUTE
    'SELECT locktype, waits, wait_time AS wait_time_ms, fastpath_exceeded, stats_reset
       FROM pg_catalog.pg_stat_lock';
END
$$;

COMMENT ON FUNCTION @extschema@.lock_tree_wait_totals() IS
  'Cluster-wide cumulative lock-wait totals since stats_reset, one row per lock type: waits, '
  'wait_time_ms, fastpath_exceeded and stats_reset. Counts only waits longer than '
  'deadlock_timeout that ended by acquiring the lock. PostgreSQL 19 pg_stat_lock; on 14 to 18 '
  'returns no rows and a NOTICE.';
