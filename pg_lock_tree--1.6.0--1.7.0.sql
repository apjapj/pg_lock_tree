/* pg_lock_tree--1.6.0--1.7.0.sql
 *
 * 1.7.0 adds two read functions for sibling extensions, and nothing else changes.
 *
 *   lock_tree_relation_blockers(rel, wanted_mode)  who holds or is queued for a lock on one table
 *       that conflicts with the mode a caller wants, and the chain each of them sits in. Built for
 *       pg_bloat_cause, which asks why autovacuum cannot get onto a table: a non-wraparound
 *       autovacuum asks for SHARE UPDATE EXCLUSIVE without waiting and skips the table when it is
 *       refused, so there is no waiter and the lock_tree view shows nothing.
 *   lock_tree_query_waits(window_start, window_end, query_ids)  per query id, how often its
 *       sessions were seen waiting on a lock in a time window of the sampled history, and how long,
 *       with the number of samples taken in the window so "did not wait" can be told apart from
 *       "nobody looked". Built for pg_query_regress and pg_slow_cause.
 *
 * One fix to an existing function's VALUES, not its shape:
 *
 *   lock_tree_history_size(): bytes_per_day and days_to_1gb divided the table's bytes by one sample
 *       interval instead of by the time the history took to write, so they overstated the rate by
 *       the number of samples in the table. Same columns, names, order and types; the two values are
 *       now right. CREATE OR REPLACE, so the grant and the COMMENT survive.
 *
 * Otherwise additive: two functions and their COMMENTs. No other object, column, signature or grant
 * changes. The two new functions are SECURITY INVOKER and need the grants their tables already need
 * (INSTALL.md).
 */
\echo Use "ALTER EXTENSION pg_lock_tree UPDATE TO '1.7.0'" to load this file. \quit

-- Every name in this script is resolved in pg_catalog alone. CREATE EXTENSION runs a script with the
-- extension's schema first in search_path, and the parts of a script that are bound when they are
-- created (view queries, SQL-standard function bodies, column defaults, constraints and index
-- expressions) would keep any operator, function or type someone planted in that schema beforehand
-- that fits the arguments better than pg_catalog's. The extension's own objects are all written
-- @extschema@-qualified, so nothing here needs the schema on the path. CREATE EXTENSION and
-- ALTER EXTENSION UPDATE restore the caller's setting when the script ends.
SET LOCAL search_path = pg_catalog, pg_temp;

-- Who stands between a caller and one lock mode on one relation, live.
--
-- One row per lock on rel, in the current database, whose mode conflicts with wanted_mode: the
-- granted ones (holders) and the queued ones. Queued requests count because PostgreSQL refuses a
-- conditional acquire when a conflicting request is already waiting, not only when one is granted,
-- so an ALTER TABLE queued behind a long reader keeps autovacuum off the table just as surely as the
-- reader does. Each row carries the chain the session sits in, from lock_tree: a holder that is
-- itself waiting has a root somewhere else, and that root is the thing to act on.
--
-- The caller's own backend is left out. A prepared transaction has no pid; it is reported as pid 0
-- with state 'prepared transaction', the convention lock_tree uses for its roots.
--
-- The conflict table is PostgreSQL's (lock.c, LockConflicts), written out because no catalog exposes
-- it. It has been the same since 8.2.
CREATE FUNCTION @extschema@.lock_tree_relation_blockers(
  rel         regclass,
  wanted_mode text DEFAULT 'ShareUpdateExclusiveLock'
)
RETURNS TABLE (
  pid          int,
  backend_type text,
  state        text,
  granted      boolean,
  mode         text,
  xact_age     interval,
  state_age    interval,
  waiting_for  text,
  root_pid     int,
  depth        int,
  path         int[],
  root_state   text
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  conflicts text[];
BEGIN
  IF rel IS NULL THEN
    RAISE EXCEPTION 'lock_tree_relation_blockers() needs a relation, got NULL'
      USING ERRCODE = '22023';
  END IF;

  conflicts := CASE wanted_mode
    WHEN 'AccessShareLock'          THEN ARRAY['AccessExclusiveLock']
    WHEN 'RowShareLock'             THEN ARRAY['ExclusiveLock','AccessExclusiveLock']
    WHEN 'RowExclusiveLock'         THEN ARRAY['ShareLock','ShareRowExclusiveLock','ExclusiveLock',
                                               'AccessExclusiveLock']
    WHEN 'ShareUpdateExclusiveLock' THEN ARRAY['ShareUpdateExclusiveLock','ShareLock',
                                               'ShareRowExclusiveLock','ExclusiveLock',
                                               'AccessExclusiveLock']
    WHEN 'ShareLock'                THEN ARRAY['RowExclusiveLock','ShareUpdateExclusiveLock',
                                               'ShareRowExclusiveLock','ExclusiveLock',
                                               'AccessExclusiveLock']
    WHEN 'ShareRowExclusiveLock'    THEN ARRAY['RowExclusiveLock','ShareUpdateExclusiveLock',
                                               'ShareLock','ShareRowExclusiveLock','ExclusiveLock',
                                               'AccessExclusiveLock']
    WHEN 'ExclusiveLock'            THEN ARRAY['RowShareLock','RowExclusiveLock',
                                               'ShareUpdateExclusiveLock','ShareLock',
                                               'ShareRowExclusiveLock','ExclusiveLock',
                                               'AccessExclusiveLock']
    WHEN 'AccessExclusiveLock'      THEN ARRAY['AccessShareLock','RowShareLock','RowExclusiveLock',
                                               'ShareUpdateExclusiveLock','ShareLock',
                                               'ShareRowExclusiveLock','ExclusiveLock',
                                               'AccessExclusiveLock']
  END;
  IF conflicts IS NULL THEN
    RAISE EXCEPTION
      'lock_tree_relation_blockers() needs a table lock mode such as ''ShareUpdateExclusiveLock'', got %',
      coalesce(quote_literal(wanted_mode), 'NULL')
      USING ERRCODE = '22023';
  END IF;

  RETURN QUERY
  WITH tree AS MATERIALIZED (
    SELECT t.pid, t.root_pid, t.depth, t.path, t.state, t.waiting_for
    FROM @extschema@.lock_tree t
  ),
  locks AS (
    SELECT coalesce(l.pid, 0) AS pid, l.mode, l.granted
    FROM pg_catalog.pg_locks l
    WHERE l.locktype = 'relation'
      AND l.relation = rel::oid
      AND l.database IN (0, (SELECT d.oid FROM pg_catalog.pg_database d
                              WHERE d.datname = current_database()))
      AND l.mode = ANY (conflicts)
      AND l.pid IS DISTINCT FROM pg_backend_pid()
  )
  SELECT k.pid,
         a.backend_type,
         CASE WHEN k.pid = 0 THEN 'prepared transaction'
              ELSE coalesce(a.state, 'exited') END,
         k.granted,
         k.mode,
         date_trunc('second', clock_timestamp() - a.xact_start),
         date_trunc('second', clock_timestamp() - a.state_change),
         t.waiting_for,
         coalesce(t.root_pid, k.pid),
         coalesce(t.depth, 0),
         coalesce(t.path, ARRAY[k.pid]),
         CASE WHEN t.root_pid IS NULL OR t.root_pid = k.pid
              THEN CASE WHEN k.pid = 0 THEN 'prepared transaction'
                        ELSE coalesce(a.state, 'exited') END
              ELSE r.state END
  FROM locks k
  LEFT JOIN pg_catalog.pg_stat_activity a ON a.pid = k.pid AND k.pid <> 0
  LEFT JOIN tree t ON t.pid = k.pid AND k.pid <> 0
  LEFT JOIN LATERAL (
    SELECT rt.state FROM tree rt
    WHERE rt.pid = t.root_pid AND rt.depth = 0
    LIMIT 1
  ) r ON true
  ORDER BY k.granted DESC, coalesce(t.depth, 0), a.xact_start NULLS LAST, k.pid;
END
$$;

COMMENT ON FUNCTION @extschema@.lock_tree_relation_blockers(regclass, text) IS
  'Live: one row per lock on one relation whose mode conflicts with wanted_mode (default '
  'ShareUpdateExclusiveLock, what VACUUM and autovacuum take), granted holders first, then queued '
  'requests, which also refuse a conditional acquire. Columns: pid (0 = prepared transaction), '
  'backend_type, state, granted, mode, xact_age, state_age, waiting_for when the session is itself '
  'waiting, and its chain from lock_tree: root_pid, depth, path and the root''s state. A session '
  'that blocks nobody and waits for nothing is its own root at depth 0. Leaves out the caller. '
  'Needs the grants the lock_tree view needs. New in 1.7.0, for pg_bloat_cause.';


-- Per query id, how its sessions waited on locks inside a window of the sampled history.
--
-- query_id here is the WAITING session's query id, recorded by lock_tree_sample() from
-- pg_stat_activity for every row it writes, roots and waiters alike. That is the statement that
-- was slowed down, which is what a caller asking "did this query get slower, or did it wait" needs.
-- lock_tree_history_statements() answers the other question, which root query made others wait.
--
-- samples_taken counts lock_tree_deadlock rows in the window, because lock_tree_sample() writes one
-- of those on every call, blocked or not, while lock_tree_history only gets rows when something is
-- blocked. Zero samples means the window was not observed, and no figure in the row means anything.
--
-- waited_at_least adds, per wait episode, the longest wait_age any sample saw. An episode is one
-- session waiting for one lock: same pid, same query id, and a wait start (sampled_at - wait_age)
-- within two seconds of the previous sample's, which absorbs wait_age's truncation to whole seconds.
-- It is a lower bound: a wait that ended between samples is cut at the last sample that saw it, and
-- one shorter than the sample interval may not be seen at all. It can include time before
-- window_start, because a wait that started earlier is still the same wait.
--
-- The archive is read when the caller may read it, because lock_tree_archive() moves history but
-- leaves lock_tree_deadlock alone, so a window over archived history would otherwise count the
-- samples and miss every wait in them. archive_read says whether it was read.
--
-- With query_ids NULL, one row per query id seen waiting in the window, worst first. With an array,
-- exactly one row per id in it, including ids that never waited, so a caller gets a zero it can
-- trust rather than an absent row.
CREATE FUNCTION @extschema@.lock_tree_query_waits(
  window_start timestamptz,
  window_end   timestamptz DEFAULT statement_timestamp(),
  query_ids    bigint[]    DEFAULT NULL
)
RETURNS TABLE (
  query_id           bigint,
  samples_taken      bigint,
  sample_every       interval,
  waiting_samples    bigint,
  wait_episodes      bigint,
  waited_at_least    interval,
  longest_wait       interval,
  first_waited_at    timestamptz,
  last_waited_at     timestamptz,
  blocking_samples   bigint,
  unattributed_waits bigint,
  archive_read       boolean
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  use_archive boolean;
  archive_rows text := '';
BEGIN
  -- A NULL bound is an empty window, as on every read-only window function since 1.5.3
  -- (test/31): samples_taken comes back 0, which already means "not established".
  -- The archive branch is added to the query text only when the caller may read the table: a
  -- privilege is checked when a statement is planned, so a branch guarded by WHERE false still
  -- fails with permission denied for a role that may read the hot history and not the archive.
  use_archive := has_table_privilege('@extschema@.lock_tree_history_archive', 'SELECT');
  IF use_archive THEN
    archive_rows := '
    UNION ALL
    SELECT h.sampled_at, h.pid, h.depth, h.wait_age, h.query_id
    FROM @extschema@.lock_tree_history_archive h
    WHERE h.sampled_at >= $1 AND h.sampled_at < $2';
  END IF;

  RETURN QUERY EXECUTE format($q$
  WITH beat AS (
    SELECT count(*)::bigint AS n, min(d.sampled_at) AS lo, max(d.sampled_at) AS hi
    FROM @extschema@.lock_tree_deadlock d
    WHERE d.sampled_at >= $1 AND d.sampled_at < $2
  ),
  rows_in AS (
    SELECT h.sampled_at, h.pid, h.depth, h.wait_age, h.query_id
    FROM @extschema@.lock_tree_history h
    WHERE h.sampled_at >= $1 AND h.sampled_at < $2%s
  ),
  waits AS (
    SELECT r.query_id, r.pid, r.sampled_at, r.wait_age,
           r.sampled_at - r.wait_age AS started
    FROM rows_in r
    WHERE r.depth > 0 AND r.wait_age IS NOT NULL
  ),
  marked AS (
    SELECT w.*,
           CASE WHEN lag(w.started) OVER o IS NULL
                  OR abs(extract(epoch FROM w.started - lag(w.started) OVER o)) > 2
                THEN 1 ELSE 0 END AS new_episode
    FROM waits w
    WHERE w.query_id IS NOT NULL
    WINDOW o AS (PARTITION BY w.query_id, w.pid ORDER BY w.sampled_at)
  ),
  numbered AS (
    SELECT m.*, sum(m.new_episode) OVER (PARTITION BY m.query_id, m.pid
                                         ORDER BY m.sampled_at) AS episode
    FROM marked m
  ),
  episodes AS (
    SELECT n.query_id, max(n.wait_age) AS longest
    FROM numbered n
    GROUP BY n.query_id, n.pid, n.episode
  ),
  per_query AS (
    SELECT n.query_id,
           count(DISTINCT n.sampled_at)::bigint AS waiting_samples,
           min(n.sampled_at) AS first_at,
           max(n.sampled_at) AS last_at
    FROM numbered n
    GROUP BY n.query_id
  ),
  per_episode AS (
    SELECT e.query_id, count(*)::bigint AS episodes, sum(e.longest) AS waited, max(e.longest) AS longest
    FROM episodes e
    GROUP BY e.query_id
  ),
  blocking AS (
    SELECT r.query_id, count(DISTINCT r.sampled_at)::bigint AS samples
    FROM rows_in r
    WHERE r.depth = 0 AND r.query_id IS NOT NULL
    GROUP BY r.query_id
  ),
  unattributed AS (
    SELECT count(*)::bigint AS n FROM waits w WHERE w.query_id IS NULL
  ),
  wanted AS (
    SELECT q.id AS query_id
    FROM unnest($3) AS q(id)
    WHERE $3 IS NOT NULL
    UNION
    SELECT p.query_id FROM per_query p WHERE $3 IS NULL
  )
  SELECT w.query_id,
         b.n,
         CASE WHEN b.n > 1 THEN (b.hi - b.lo) / (b.n - 1) END,
         coalesce(p.waiting_samples, 0),
         coalesce(e.episodes, 0),
         coalesce(e.waited, interval '0'),
         e.longest,
         p.first_at,
         p.last_at,
         coalesce(bl.samples, 0),
         u.n,
         $4
  FROM wanted w
  CROSS JOIN beat b
  CROSS JOIN unattributed u
  LEFT JOIN per_query p   ON p.query_id = w.query_id
  LEFT JOIN per_episode e ON e.query_id = w.query_id
  LEFT JOIN blocking bl   ON bl.query_id = w.query_id
  ORDER BY coalesce(e.waited, interval '0') DESC, coalesce(p.waiting_samples, 0) DESC, w.query_id
  $q$, archive_rows)
  USING window_start, window_end, query_ids, use_archive;
END
$$;

COMMENT ON FUNCTION @extschema@.lock_tree_query_waits(timestamptz, timestamptz, bigint[]) IS
  'From the sampled history: per WAITING query id, how its sessions waited on locks in '
  '[window_start, window_end). samples_taken and sample_every say whether the window was observed '
  'at all (0 samples = not established). waiting_samples, wait_episodes, waited_at_least (sum of '
  'each episode''s longest observed wait, a lower bound), longest_wait, first/last_waited_at, and '
  'blocking_samples (samples where the same query id was a root and made others wait). '
  'unattributed_waits counts waiting rows in the window with no query id (compute_query_id off, or a '
  'session between statements); a zero for an id is only a clean zero when that is 0 too. '
  'With query_ids NULL, one row per id seen waiting; with an array, exactly one row per id. Reads '
  'lock_tree_history_archive too when the caller may, and says so in archive_read. Needs SELECT on '
  'lock_tree_history and lock_tree_deadlock. New in 1.7.0, for pg_query_regress and pg_slow_cause.';


-- The rate fix. Same body as 1.6.0 apart from the two rate expressions and their comment.
CREATE OR REPLACE FUNCTION @extschema@.lock_tree_history_size()
RETURNS TABLE (
  rows             bigint,
  samples          bigint,
  total_bytes      bigint,
  oldest           timestamptz,
  newest           timestamptz,
  observed_every   interval,
  bytes_per_day    bigint,
  days_to_1gb      numeric,
  -- Added in 1.1.7, and APPENDED deliberately. The eight columns above are read by name in
  -- test/15_history_size.sql and by anyone who copied the documented output, so their names, order,
  -- types and meanings are unchanged and the new ones go after. A caller doing SELECT * on this
  -- function gets four extra columns, which is the one visible consequence: the project already
  -- documents SELECT * on the tables as outside the contract, and this is the first function to
  -- extend its output rather than change it.
  -- ONE column, not four, and the reduction was measured rather than preferred. archive_bytes alone
  -- fixes what 1.1.6 got wrong, which is that this function could not see the archive at all and so
  -- understated on-disk history by whatever had been moved out. An archive row count, its oldest row
  -- and its newest row were all drafted and all removed: count(*), min and max each need a full
  -- sequential scan of the archive, 495 ms at 12,300,000 rows and growing linearly, where
  -- pg_total_relation_size is a catalog read measuring 0.9 to 1.1 ms at the same size. That would
  -- have re-introduced into this function exactly the flaw it already has, namely that its cost
  -- follows retention, and for figures nobody needs it to give: an operator sizing a disk needs the
  -- bytes, and a row count in a BRIN-indexed table is a `SELECT count(*)` away whenever it is wanted.
  archive_bytes     bigint
)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
  WITH grouped AS (
    -- One row per sample instant. This replaces count(DISTINCT sampled_at), which measured 5.0 s of
    -- a 6.3 s call at 63M rows. The GROUP BY form measured 2.95 s on the same data; both scan the
    -- table once, but the hash aggregate is cheaper than the DISTINCT sort. sum(n) gives the row
    -- count from the same pass, so the function still reads the history once.
    SELECT sampled_at, count(*)::bigint AS n
      FROM @extschema@.lock_tree_history
     GROUP BY sampled_at
  ),
  facts AS (
    SELECT coalesce(sum(n), 0)::bigint AS n_rows,
           count(*)::bigint            AS n_samples,
           min(sampled_at)             AS lo,
           max(sampled_at)             AS hi
    FROM grouped
  ),
  -- The archive's size, and nothing else. Added in 1.1.7 because 1.1.6 shipped an archive this
  -- function could not see, so it understated on-disk history by however much had been moved out,
  -- which is the exact number an operator sizing a disk needs.
  --
  -- pg_total_relation_size is a catalog read, measured at 0.9 to 1.1 ms against a 707 MB archive and
  -- 1.2 ms against the hot table, so it does not grow with the table the way anything derived from
  -- the rows does. That is why this is the only archive figure, and why the draft that also reported
  -- rows, oldest and newest was cut: those need a sequential scan, 495 ms at 12,300,000 rows.
  arch_sized AS (
    SELECT pg_total_relation_size('@extschema@.lock_tree_history_archive')::bigint AS a_bytes
  ),
  sized AS (
    SELECT pg_total_relation_size('@extschema@.lock_tree_history')::bigint AS bytes
  ),
  -- The mean gap between consecutive samples, which is the sample interval the operator actually
  -- chose rather than the one they believe they chose. Computed as (span) / (gaps) rather than by
  -- averaging intervals, because averaging intervals weights a long gap the same as a short one and
  -- the span is the thing that has to be divided.
  rated AS (
    SELECT CASE WHEN f.n_samples > 1
                THEN (f.hi - f.lo) / (f.n_samples - 1)
                ELSE NULL END AS every,
           f.*
    FROM facts f
  )
  SELECT r.n_rows,
         r.n_samples,
         sz.bytes,
         r.lo,
         r.hi,
         r.every,
         -- bytes per day: the table's bytes over the time they took to write, oldest to newest
         -- sample. A single sample gives NULL rather than infinity, because there is no rate to
         -- report and a large number would be a guess.
         --
         -- Before 1.7.0 this divided the bytes by ONE sample interval, which treated the whole
         -- table as one sample's worth: on a day sampled every minute it reported 1,440 times the
         -- real rate (1,992 kB written in a day read as 2,801 MB a day, days_to_1gb 0.4 instead of
         -- about 525). Measured on PostgreSQL 18; test/34_family_reads.sql pins the corrected rate.
         CASE WHEN r.every IS NULL OR r.every <= interval '0' THEN NULL
              ELSE (sz.bytes::numeric / greatest(extract(epoch FROM r.hi - r.lo), 1)
                    * 86400)::bigint
         END,
         -- days until the table reaches a gigabyte, which is the number to put in a monitoring
         -- alert. NULL when the rate is unknown, for the same reason.
         CASE WHEN r.every IS NULL OR r.every <= interval '0' THEN NULL
              ELSE round((1073741824::numeric - sz.bytes)
                         / greatest((sz.bytes::numeric
                                     / greatest(extract(epoch FROM r.hi - r.lo), 1) * 86400), 1), 1)
       END,
         -- The archive's bytes, NOT folded into the ones above. Adding them into total_bytes was
         -- rejected: that column is part of a rate projection built on the observed sample interval
         -- of ONE table, and a second table with its own interval and its own extent does not belong
         -- in that arithmetic. A reader wanting the whole total adds archive_bytes to total_bytes,
         -- which is arithmetic they can see rather than a number they have to trust.
         az.a_bytes
  FROM rated r
  CROSS JOIN sized sz
    CROSS JOIN arch_sized az
$$;


-- ---------------------------------------------------------------------------------------------
-- search_path, pinned on every function
--
-- Every function now runs with search_path = pg_catalog, pg_temp, so a function, operator or
-- relation that another role created on the caller's path cannot stand in for a catalog one. This
-- is the release audit's FAM-2 item.
--
-- pg_temp is named last on purpose. Left out, it is searched FIRST for relations, which is what
-- lock_tree_sample() had since 0.4 and lock_tree_redact() since it was added, with pg_catalog alone.
-- For lock_tree_sample(), which is SECURITY DEFINER, that was a privilege escalation: a role with
-- only EXECUTE on it could create a temporary view named pg_stat_database that calls the role's own
-- function, and lock_tree_sample() ran that function as the extension's owner. Measured on 18: the
-- monitoring role INSTALL.md describes made itself superuser that way. With pg_temp last it cannot.
--
-- ALTER rather than re-create, so grants and comments stay as they are. Re-created:
--   - the three formatting helpers, which take a SQL-standard body instead of a pin, because a
--     pinned SQL function is never inlined (see the note above them in pg_lock_tree--1.7.0.sql);
--   - lock_tree_statements(), which now finds pg_stat_statements through the schema its extension
--     is in, since the pinned path no longer reaches it by name;
--   - lock_tree_prune_batched() and lock_tree_archive(), pinned inside their bodies, because
--     PostgreSQL refuses COMMIT in a procedure that has a SET clause.
-- The two new functions and lock_tree_history_size() are created pinned above.
-- ---------------------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION @extschema@.lock_tree_age(i pg_catalog.interval)
RETURNS pg_catalog.text
LANGUAGE sql IMMUTABLE
PARALLEL SAFE
RETURN CASE
         WHEN i IS NULL THEN '-'::pg_catalog.text
         WHEN i OPERATOR(pg_catalog.<) '1 minute'::pg_catalog.interval
           THEN pg_catalog.format('%ss'::pg_catalog.text,
                                  pg_catalog.trunc(EXTRACT(epoch FROM i))::pg_catalog.int4)
         WHEN i OPERATOR(pg_catalog.<) '1 hour'::pg_catalog.interval
           THEN pg_catalog.format('%sm%ss'::pg_catalog.text,
                                  pg_catalog.trunc(EXTRACT(epoch FROM i)
                                                   OPERATOR(pg_catalog./) 60::pg_catalog.numeric)::pg_catalog.int4,
                                  EXTRACT(epoch FROM i)::pg_catalog.int4
                                    OPERATOR(pg_catalog.%) 60::pg_catalog.int4)
         ELSE pg_catalog.format('%sh%sm'::pg_catalog.text,
                                pg_catalog.trunc(EXTRACT(epoch FROM i)
                                                 OPERATOR(pg_catalog./) 3600::pg_catalog.numeric)::pg_catalog.int4,
                                pg_catalog.trunc(EXTRACT(epoch FROM i)
                                                 OPERATOR(pg_catalog./) 60::pg_catalog.numeric)::pg_catalog.int4
                                  OPERATOR(pg_catalog.%) 60::pg_catalog.int4)
       END;


CREATE OR REPLACE FUNCTION @extschema@.lock_tree_mode_short(mode pg_catalog.text)
RETURNS pg_catalog.text
LANGUAGE sql IMMUTABLE
PARALLEL SAFE
RETURN CASE
           WHEN mode OPERATOR(pg_catalog.=) 'AccessShareLock'::pg_catalog.text           THEN 'AS'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'RowShareLock'::pg_catalog.text              THEN 'RS'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'RowExclusiveLock'::pg_catalog.text          THEN 'RX'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'ShareUpdateExclusiveLock'::pg_catalog.text  THEN 'SUE'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'ShareLock'::pg_catalog.text                 THEN 'S'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'ShareRowExclusiveLock'::pg_catalog.text     THEN 'SRX'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'ExclusiveLock'::pg_catalog.text             THEN 'E'::pg_catalog.text
           WHEN mode OPERATOR(pg_catalog.=) 'AccessExclusiveLock'::pg_catalog.text       THEN 'AX'::pg_catalog.text
           ELSE mode
         END;


CREATE OR REPLACE FUNCTION @extschema@.lock_tree_state_short(s pg_catalog.text)
RETURNS pg_catalog.text
LANGUAGE sql IMMUTABLE
PARALLEL SAFE
RETURN CASE
           WHEN s OPERATOR(pg_catalog.=) 'idle in transaction (aborted)'::pg_catalog.text   THEN 'idle-in-tx (abort)'::pg_catalog.text
           WHEN s OPERATOR(pg_catalog.=) 'idle in transaction'::pg_catalog.text             THEN 'idle-in-tx'::pg_catalog.text
           ELSE s
         END;


CREATE OR REPLACE FUNCTION @extschema@.lock_tree_statements()
RETURNS TABLE (
  root_pid         int,
  root_object      text,
  application_name text,
  state            text,
  blocked_sessions bigint,
  query_id         bigint,
  statement        text,
  calls            bigint,
  total_exec_time  double precision,
  mean_exec_time   double precision,
  rows_returned    bigint
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  -- The join is built as text and run with EXECUTE, which is the only way to reference a
  -- relation that may not exist. A SQL function naming pg_stat_statements directly fails at
  -- CREATE EXTENSION time on a server without it, which would make this optional feature
  -- mandatory. The lookup below decides which query to run; there is no parse to defer here,
  -- because the string is only parsed when executed.
  --
  -- search_path is pinned to pg_catalog, pg_temp, so the view is found through the extension that
  -- owns it rather than by name on the caller's path, where any schema the caller can see could
  -- have put a relation of that name first. NULL when pg_stat_statements is not installed here.
  pgss text := (SELECT format('%I.pg_stat_statements', n.nspname)
                  FROM pg_catalog.pg_extension e
                  JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
                 WHERE e.extname = 'pg_stat_statements');
BEGIN
  IF pgss IS NULL THEN
    -- No pg_stat_statements loaded: report the roots anyway, with the statement columns empty.
    -- A caller asking "which queries are blocking me" should still learn which roots exist and
    -- how much each one blocks. The feature is missing, not the queue.
    RETURN QUERY
      SELECT w.root_pid, w.root_object, w.application_name, w.state, w.blocked_sessions,
             NULL::bigint, NULL::text, NULL::bigint,
             NULL::double precision, NULL::double precision, NULL::bigint
      FROM @extschema@.lock_tree_wide() w
      ORDER BY w.blocked_sessions DESC, w.root_pid, w.root_object;
    RETURN;
  END IF;

  -- The pg_stat_statements side is aggregated in a LATERAL subquery rather than joined
  -- row-for-row, because queryid is not unique there in practice. Measured on PG 18: one
  -- statement that had run six times sat in two rows, with calls of 1 and 5, and the row-for-row
  -- join produced two output rows for one root. Since this function is documented as one row per
  -- root, and its caller groups incidents by it, a duplicate row is a duplicate incident.
  --
  -- Summing is the right reduction rather than picking a row: the buckets are the same statement,
  -- and the total cost of a statement is what the reader wants. The mean is recomputed from the
  -- sum, not averaged across buckets, because an unweighted mean of means is wrong whenever the
  -- buckets have different call counts, which is the entire reason they are separate.
  RETURN QUERY EXECUTE format(
    'SELECT w.root_pid, w.root_object, w.application_name, w.state, w.blocked_sessions,
            a.query_id,
            agg.statement,
            agg.calls,
            agg.total_exec_time,
            agg.mean_exec_time,
            agg.rows
     FROM @extschema@.lock_tree_wide() w
     LEFT JOIN pg_catalog.pg_stat_activity a ON a.pid = w.root_pid
     LEFT JOIN LATERAL (
       SELECT left(min(s.query), 120) AS statement,
              sum(s.calls)::bigint    AS calls,
              sum(s.total_exec_time) AS total_exec_time,
              sum(s.mean_exec_time * s.calls) / NULLIF(sum(s.calls), 0) AS mean_exec_time,
              max(s.rows)             AS rows
       FROM %s s
       WHERE s.queryid = a.query_id
     ) agg ON true
     ORDER BY w.blocked_sessions DESC, w.root_pid, w.root_object', pgss);
END
$fn$;

CREATE OR REPLACE PROCEDURE @extschema@.lock_tree_prune_batched(
  older_than interval,
  batch_size integer DEFAULT 10000
)
LANGUAGE plpgsql
AS $proc$
DECLARE
  caller_path pg_catalog.text := pg_catalog.current_setting('search_path');
  total bigint := 0;
  took  bigint;
  n     integer;
BEGIN
  -- search_path is pinned here and not with a SET clause, because PostgreSQL refuses COMMIT in a
  -- procedure that has one ("invalid transaction termination"). A transaction-local setting ends
  -- at each COMMIT, so it is set again after every one, and the caller's is put back at the end.
  -- Nothing before this line looks a name up in the caller's path: the DECLARE section's types and
  -- defaults are qualified (a type such as text is looked up when the body is compiled, and a
  -- caller's pg_temp comes first there; integer and bigint are keywords, always pg_catalog's).
  PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

  IF older_than IS NULL OR older_than < interval '0' THEN
    RAISE EXCEPTION
      'lock_tree_prune_batched() needs older_than >= 0, got %', coalesce(older_than::text, 'NULL')
      USING ERRCODE = '22023';
  END IF;
  IF batch_size IS NULL OR batch_size < 1 THEN
    RAISE EXCEPTION
      'lock_tree_prune_batched() needs batch_size >= 1, got %', coalesce(batch_size::text, 'NULL');
  END IF;

  -- Check for a transaction block before deleting anything.
  --
  -- PostgreSQL exposes no way to ask, so the only way to find out is to COMMIT and see. Doing that
  -- here rather than at the first batch means that calling this inside BEGIN/COMMIT fails having
  -- deleted NOTHING, rather than failing part-way through with half the table gone.
  --
  -- No exception handler around it, deliberately. A plpgsql block with an EXCEPTION clause runs in
  -- a subtransaction, and a COMMIT is never allowed in one, so the check would fail every time
  -- rather than only inside a transaction block. That was the first version, and it refused to work
  -- outside a transaction block too.
  --
  -- The error PostgreSQL raises here is "invalid transaction termination", which does not say why.
  -- The COMMENT ON this procedure says what it means, and the README shows the working call.
  COMMIT;
  PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

  LOOP
    -- One batch, chosen by primary key rather than by OFFSET. OFFSET is O(rows skipped), so the
    -- tenth batch walks past every row already deleted and the last one is quadratic in the number
    -- of batches. The index on sampled_at makes this a bounded range scan instead.
    DELETE FROM @extschema@.lock_tree_history h
     WHERE h.ctid IN (
             SELECT c.ctid
             FROM @extschema@.lock_tree_history c
             WHERE c.sampled_at < pg_catalog.statement_timestamp() - older_than
             LIMIT batch_size
           );
    GET DIAGNOSTICS n = ROW_COUNT;
    total := total + n;
    EXIT WHEN n = 0;
    COMMIT;
    PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
  END LOOP;

  -- The deadlock samples too, for the same reason lock_tree_prune() does them. Deleted in one
  -- statement rather than in batches, because there is one row per sample rather than one per
  -- blocked session, so it is already a thousand times smaller.
  DELETE FROM @extschema@.lock_tree_deadlock
   WHERE sampled_at < pg_catalog.statement_timestamp() - older_than;

  RAISE NOTICE 'lock_tree_prune_batched: removed % history rows older than %', total, older_than;
  PERFORM pg_catalog.set_config('search_path', caller_path, true);
END
$proc$;

CREATE OR REPLACE PROCEDURE @extschema@.lock_tree_archive(
  older_than interval,
  batch_size integer DEFAULT 10000
)
LANGUAGE plpgsql
AS $proc$
DECLARE
  caller_path pg_catalog.text := pg_catalog.current_setting('search_path');
  cutoff   pg_catalog.timestamptz;
  total    bigint := 0;
  n        integer;
  batch    pg_catalog.tid[];
BEGIN
  -- search_path is pinned here and not with a SET clause, because PostgreSQL refuses COMMIT in a
  -- procedure that has one ("invalid transaction termination"). A transaction-local setting ends
  -- at each COMMIT, so it is set again after every one, and the caller's is put back at the end.
  -- Nothing before this line looks a name up in the caller's path: the DECLARE section's types and
  -- defaults are qualified (a type such as text is looked up when the body is compiled, and a
  -- caller's pg_temp comes first there; integer and bigint are keywords, always pg_catalog's).
  PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

  IF older_than IS NULL OR older_than < interval '0' THEN
    RAISE EXCEPTION
      'lock_tree_archive() needs older_than >= 0, got %', coalesce(older_than::text, 'NULL')
      USING ERRCODE = '22023';
  END IF;
  IF batch_size IS NULL OR batch_size < 1 THEN
    RAISE EXCEPTION
      'lock_tree_archive() needs batch_size >= 1, got %', coalesce(batch_size::text, 'NULL');
  END IF;

  -- No exception handler, deliberately: a plpgsql block with an EXCEPTION clause runs in a
  -- subtransaction and COMMIT is never allowed in one, so this would fail every time rather than
  -- only inside a transaction block. That was the first version of lock_tree_prune_batched() and it
  -- refused to work outside a transaction block too.
  COMMIT;
  PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);

  -- Frozen once, outside the loop. pg_catalog.statement_timestamp() moves as the batches commit, so a cutoff
  -- recomputed per batch would drift and the last batches would move a slightly different set than
  -- the first. These functions do not agree with themselves across two calls for the same reason,
  -- and here the drift would be written to disk rather than merely printed.
  cutoff := pg_catalog.statement_timestamp() - older_than;

  LOOP
    -- One batch, chosen by the sampled_at index and then captured by ctid, so that the INSERT and
    -- the DELETE below act on provably the SAME rows.
    --
    -- The obvious version of this loop, and it is the version that was written first, is
    --
    --   INSERT INTO archive SELECT ... WHERE sampled_at < cutoff ORDER BY sampled_at LIMIT batch_size;
    --   DELETE FROM history  WHERE ctid IN (SELECT ctid ... ORDER BY sampled_at LIMIT batch_size);
    --
    -- and it does not work. Measured on the 62-row test fixture with batch_size 7, against 20-row
    -- ties, it produced 34 rows in the archive from 21 that were eligible: thirteen duplicates. Then
    -- it looped forever, because the DELETE's subquery kept selecting rows that the INSERT had
    -- already taken, so the count of eligible rows never fell and the EXIT was never reached. It was
    -- killed after 179 seconds having moved a table of 21 rows, and it would have run until someone
    -- noticed, growing the archive on every pass.
    --
    -- The reason is that the two statements do not see the same rows, and neither is wrong on its
    -- own. The INSERT and the DELETE take independent LIMIT batches, sampled_at is not unique
    -- because twenty sessions share one sample, and rows inserted by this loop are still present in
    -- the source for the DELETE's subquery to find. Ordering by sampled_at does not help, because the
    -- rows inside a tie are in no defined order.
    --
    -- Capturing the ctids once and using that one set for both statements is what makes the pair
    -- converge: the INSERT copies exactly what the DELETE then removes, so the eligible count falls
    -- by batch_size every pass and the loop terminates. It is also why this is not one statement.
    --
    -- ctid is the row identity because the table has no primary key. It is stable between the
    -- capture and the delete because nothing commits in between and nothing here updates or moves a
    -- row, so the only hazard, a concurrent VACUUM FULL relocating rows, needs ACCESS EXCLUSIVE and
    -- cannot have it while this transaction holds the rows it named.
    --
    -- The whole array is captured rather than a page of it because the DELETE has to remove exactly
    -- what was inserted, and because the alternative, two independent LIMIT batches, both duplicates
    -- rows and never converges. The reasoning and the measurement are above.
    SELECT pg_catalog.array_agg(c.ctid) INTO batch
    FROM (
      SELECT ctid
      FROM @extschema@.lock_tree_history
      WHERE sampled_at < cutoff
      ORDER BY sampled_at
      LIMIT batch_size
    ) c;

    EXIT WHEN batch IS NULL;

    -- lock_tree_redact() on the query column is the re-redaction described above. It is IMMUTABLE, so
    -- this costs nothing beyond the call, and the NULL test keeps a NULL query NULL rather than
    -- turning it into an empty string, which matters because lock_tree.history_query = 'none' stores
    -- NULL and an empty string would read as a query that was genuinely blank.
    INSERT INTO @extschema@.lock_tree_history_archive (
      sampled_at, root_pid, depth, pid, state, waiting_for, wait_age,
      application_name, query, root_object, query_id
    )
    SELECT h.sampled_at, h.root_pid, h.depth, h.pid, h.state, h.waiting_for, h.wait_age,
           h.application_name,
           CASE WHEN h.query IS NULL THEN NULL ELSE @extschema@.lock_tree_redact(h.query) END,
           h.root_object, h.query_id
    FROM @extschema@.lock_tree_history h
    WHERE h.ctid = ANY(batch);

    DELETE FROM @extschema@.lock_tree_history h
     WHERE h.ctid = ANY(batch);
    GET DIAGNOSTICS n = ROW_COUNT;
    total := total + n;

    COMMIT;
    PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
  END LOOP;

  RAISE NOTICE
    'lock_tree_archive: moved % history rows older than % into lock_tree_history_archive',
    total, older_than;
  PERFORM pg_catalog.set_config('search_path', caller_path, true);
END
$proc$;

ALTER FUNCTION @extschema@.lock_tree_actions()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_archive_find(since interval, until interval, waiting_like text, application text, min_wait interval, limit_rows integer)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_archive_since_guard(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_backend(p_pid integer)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_command()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_deadlock_cycle()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_deadlock_participants(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_deadlocks(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_duration(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_duration_by_application(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_history_statements(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_incidents(max_gap interval, since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_lines(query_width integer, short boolean)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_notify(channel text, min_blocked integer, min_depth integer, min_wait interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_notify_resolved(channel text, min_blocked integer, min_depth integer, min_wait interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_policy_key(min_blocked integer, min_depth integer, min_wait interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_prune(older_than interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_prune_alerts(older_than interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_redact(q text)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_replay(as_of timestamp with time zone)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_replay_text(as_of timestamp with time zone, query_width integer)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_root_holds()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_roots()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_sample()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_sampling_advice(since interval)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_summary()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_text(query_width integer)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_text_short(query_width integer)
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_wait_totals()
  SET search_path = pg_catalog, pg_temp;
ALTER FUNCTION @extschema@.lock_tree_wide()
  SET search_path = pg_catalog, pg_temp;


-- The two views, created again with the same definitions. A view's query is bound when the view is
-- created, in the installer's search_path, so an install of an earlier version may hold an operator
-- that was planted in the extension's schema before it. Re-creating them here, under the path set at
-- the top of this script, binds them to pg_catalog. CREATE OR REPLACE VIEW keeps grants and comments.

CREATE OR REPLACE VIEW @extschema@.lock_tree AS
WITH RECURSIVE
act AS (
  SELECT a.pid,
         a.usename::text           AS usename,
         a.datname::text           AS datname,
         a.application_name,
         a.client_addr,
         a.state,
         a.wait_event_type,
         a.wait_event,
         a.xact_start,
         a.state_change,
         a.query,
         -- Appended in 0.16 so the final SELECT can carry it. pg_stat_activity has carried query_id
         -- since PostgreSQL 14, which is this extension's floor, so there is no version guard to
         -- write here and therefore none.
         a.query_id,
         CASE WHEN a.wait_event_type = 'Lock'
              THEN pg_blocking_pids(a.pid)
              ELSE '{}'::int[] END AS blocked_by
  FROM pg_stat_activity a
  WHERE a.pid IS NOT NULL
),
prep AS (                       -- what prepared transactions are holding
  -- pg_locks reports a prepared transaction's locks with pid NULL and granted true. That is the
  -- only handle there is on it: there is no gid to join to, and pg_blocking_pids() has already
  -- flattened every prepared blocker to 0. So the lock itself is the identity.
  --
  -- Grouped by the lock OBJECT, locktype plus everything that says which thing is locked, and not
  -- by the mode. Two prepared transactions holding different modes on one relation are one root,
  -- because a waiter wanting an AccessExclusiveLock on it cannot be attributed to either of them
  -- and PostgreSQL itself does not distinguish them. Grouping by mode would report two roots and
  -- count the same waiter against both.
  SELECT min(mode) AS mode, locktype, database, relation, page, tuple,
         classid, objid, objsubid, virtualxid, transactionid
  FROM pg_locks
  WHERE pid IS NULL AND granted
  GROUP BY 2,3,4,5,6,7,8,9,10,11
),
prep_edge AS (                  -- waiters blocked by a prepared transaction, and what they want
  SELECT DISTINCT w.pid AS blocked, p.*
  FROM act a
  JOIN pg_locks w ON w.pid = a.pid AND NOT w.granted
  JOIN prep p
    ON  p.locktype       =  w.locktype
    AND p.database    IS NOT DISTINCT FROM  w.database
    AND p.relation    IS NOT DISTINCT FROM  w.relation
    AND p.page        IS NOT DISTINCT FROM  w.page
    AND p.tuple       IS NOT DISTINCT FROM  w.tuple
    AND p.classid     IS NOT DISTINCT FROM  w.classid
    AND p.objid       IS NOT DISTINCT FROM  w.objid
    AND p.objsubid    IS NOT DISTINCT FROM  w.objsubid
    AND p.virtualxid  IS NOT DISTINCT FROM  w.virtualxid
    AND p.transactionid IS NOT DISTINCT FROM w.transactionid
  -- 0 can be one of several blockers: a waiter blocked by a prepared transaction and a session
  -- still has to get its prepared edge, or the prepared root disappears from the tree.
  WHERE 0 = ANY(a.blocked_by)
),
edge AS (                       -- one row per (blocked, blocker) pair, with the object if any
  -- A session blocker. The object is NULL because root_pid already identifies it.
  SELECT a.pid AS blocked, b AS blocker, NULL::text AS object
  FROM act a, unnest(a.blocked_by) AS b
  WHERE b <> 0
  UNION ALL
  -- A prepared blocker, attributed to the object it holds.
  -- Always schema-qualified, deliberately. relation::regclass::text would be shorter, but it
  -- qualifies only when the schema is not in the search_path, so the same lock renders as "z1" in
  -- one session and "public.z1" in another. root_object is half of lock_tree_alert's primary key,
  -- and a value that changes with search_path would make an alert fire again for an incident it
  -- had already reported. An identity has to be stable; the cost is one extra word in the output.
  -- waiting_for in this view still uses regclass and is still path dependent, which is cosmetic
  -- there because nothing keys on it.
  SELECT pe.blocked, 0, coalesce(
           CASE
             WHEN pe.relation IS NOT NULL
                  AND pe.database = (SELECT oid FROM pg_database WHERE datname = current_database())
               THEN pe.mode || ' on ' || coalesce(
                      (SELECT n.nspname || '.' || c.relname
                         FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                        WHERE c.oid = pe.relation),
                      pe.relation::text)
             WHEN pe.relation IS NOT NULL
               THEN pe.mode || ' on relation ' || pe.relation || ' in database ' || pe.database
             ELSE pe.mode || ' on ' || pe.locktype
           END, 'a prepared transaction')
  FROM prep_edge pe
  UNION ALL
  -- A waiter blocked by a prepared transaction whose held lock could not be matched: the relation
  -- was dropped, or it belongs to a database whose regclass cannot resolve here. Without this
  -- branch the waiter would have no edge at all and would vanish from the tree, which is a much
  -- worse failure than being reported with a root nobody can tell apart.
  SELECT a.pid, 0, NULL::text
  FROM act a
  WHERE 0 = ANY(a.blocked_by)
    AND NOT EXISTS (SELECT 1 FROM prep_edge pe WHERE pe.blocked = a.pid)
),
seed AS (                       -- every blocker can head a chain...
  -- DISTINCT over the pair, not the pid. A prepared blocker is (0, <object>), so two prepared
  -- transactions holding different objects are two seeds, which is the whole point of the fix.
  SELECT DISTINCT e.blocker AS pid, e.object
  FROM edge e
),
root AS (                       -- ...but only an unblocked blocker is a real head of the queue;
  SELECT s.pid, s.object        -- pid 0 is not in pg_stat_activity, so a prepared transaction
  FROM seed s                   -- (which holds its locks until COMMIT PREPARED) qualifies here
  LEFT JOIN act a ON a.pid = s.pid
  WHERE a.pid IS NULL OR cardinality(a.blocked_by) = 0
),
walk AS (
  -- Seeding from every blocker, not just the unblocked ones, means a component with no
  -- unblocked blocker at all (a deadlock: everybody in it waits on somebody else in it)
  -- is still reported, as one depth-0 root per member, instead of vanishing. Rooting from
  -- the unblocked blockers alone would drop the whole component, because the cycle has no
  -- head. `rooted` records whether this chain descends from a real head of the queue.
  SELECT s.pid, s.pid AS root_pid, s.object AS root_object, 0 AS depth, ARRAY[s.pid] AS path,
         (r.pid IS NOT NULL) AS rooted
  FROM seed s
  LEFT JOIN root r ON r.pid = s.pid AND r.object IS NOT DISTINCT FROM s.object
  UNION ALL
  SELECT e.blocked, w.root_pid, w.root_object, w.depth + 1, w.path || e.blocked, w.rooted
  FROM walk w
  JOIN edge e ON e.blocker = w.pid
  -- A prepared chain may only pick up its own prepared edge, matched on the object, or every
  -- prepared chain would pick up every other prepared waiter's chain. An objectless edge is a
  -- session blocker (or the unmatched-prepared fallback on pid 0): a session edge may be followed
  -- under either a session root or a prepared root, because a waiter can sit behind a session that
  -- is itself waiting behind a prepared transaction. The unmatched prepared edge has blocker 0 and
  -- is only followed from the unidentified prepared root with a NULL object, never from a matched
  -- prepared root.
  WHERE ((e.object IS NULL
          AND (w.root_object IS NULL OR w.pid <> 0))
      OR (e.object IS NOT NULL
          AND w.root_object IS NOT NULL
          AND e.object = w.root_object))
    AND e.blocked <> ALL (w.path)          -- guard against transient wait-for cycles
),
ranked AS (                    -- rank the chains each session appears in
  SELECT w.*,
         row_number() OVER (PARTITION BY w.pid
                            ORDER BY w.rooted DESC, (w.root_pid = w.pid) DESC,
                                     w.depth DESC, w.path) AS rn
  FROM walk w
),
placed AS (                     -- a waiter can sit behind several blockers: keep its deepest chain
  SELECT pid, root_pid, root_object, depth, path
  FROM ranked
  -- One row per session: a waiter behind several blockers lands in its deepest chain and nowhere
  -- else. The exception is pid 0, which is not a session. Every prepared-transaction root shares
  -- it, because pg_blocking_pids() reports them all as 0, so partitioning on pid alone collapsed
  -- them into whichever sorted first, and the merged root claimed the sum of their wait counts.
  -- That was the bug this column exists to fix, and it was in this line rather than in the walk.
  --
  -- pid 0 only ever appears at depth 0, since edge.blocked comes from pg_stat_activity and those
  -- pids are never 0, so exempting it cannot duplicate a real session.
  WHERE rn = 1 OR pid = 0
),
waiting AS (                    -- a backend waits for at most one heavyweight lock at a time
  SELECT DISTINCT ON (l.pid)
         l.pid,
         l.mode,
         l.locktype,
         l.waitstart,
         CASE
           WHEN l.relation IS NULL THEN NULL
           WHEN l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
             THEN l.relation::regclass::text
           ELSE 'relation ' || l.relation || ' in database ' || l.database   -- regclass only resolves in this database
         END AS relation
  FROM pg_locks l
  WHERE NOT l.granted
  ORDER BY l.pid, l.waitstart NULLS LAST
)
SELECT p.root_pid,
       p.depth,
       p.path,
       p.pid,
       coalesce(a.blocked_by, '{}'::int[])                                 AS blocked_by,
       coalesce(a.state, CASE WHEN p.pid = 0
                              THEN 'prepared transaction (see pg_prepared_xacts)'
                              ELSE 'exited' END)                           AS state,
       a.usename,
       a.datname,
       a.application_name,
       a.client_addr,
       a.wait_event_type,
       a.wait_event,
       CASE WHEN w.pid IS NULL THEN NULL
            ELSE w.mode || ' on ' || coalesce(w.relation, w.locktype) END   AS waiting_for,
       date_trunc('second', clock_timestamp() - w.waitstart)               AS wait_age,
       date_trunc('second', clock_timestamp() - a.xact_start)              AS xact_age,
       date_trunc('second', clock_timestamp() - a.state_change)            AS state_age,
       a.query,
       -- Appended in 0.8, and NULL for a session root on purpose: root_pid identifies that one
       -- already, and leaving the column NULL there says so rather than padding it. For a
       -- prepared-transaction root this is the lock it is holding, which is the only thing that
       -- tells two of them apart.
       p.root_object,
      -- Appended in 0.16, and for the same reason as root_object: appending is the only change a
      -- view may make to itself, since CREATE OR REPLACE VIEW cannot drop or reorder a column.
      --
      -- Without it the live tree cannot be joined to lock_tree_history on query_id, and query_id is
      -- what the whole duration family is keyed on, so the two halves of the extension could not be
      -- tied together in one query. lock_tree_replay() has carried this since 0.14 and its changelog
      -- entry noted the asymmetry rather than fixing it.
      --
      -- NULL for a waiter, always, and that is not an omission: a query blocked on a lock has no
      -- query_id for as long as it is blocked and only gains one when it completes. The root is the
      -- opposite and always has one. Same rule the history follows, so the two line up.
       a.query_id
FROM placed p
LEFT JOIN act a   ON a.pid = p.pid
LEFT JOIN waiting w ON w.pid = p.pid
ORDER BY p.root_pid, p.root_object NULLS FIRST, p.path;

CREATE OR REPLACE VIEW @extschema@.lock_tree_replay_samples AS
SELECT h.sampled_at,
       count(*) FILTER (WHERE h.depth = 0) AS roots,
       count(*) FILTER (WHERE h.depth > 0) AS sessions_blocked,
       max(h.depth)                       AS max_depth,
       max(h.wait_age)                    AS longest_wait,
       -- FILTER rather than a WHERE on a second aggregate, so one pass over the table gives every
       -- column. array_agg on root rows only: a waiter's application is not who was blocking.
       array_agg(DISTINCT h.application_name ORDER BY h.application_name)
         FILTER (WHERE h.depth = 0)      AS applications,
       -- Which statement was at the head, where it was recorded. query_id is on root rows only.
       array_agg(DISTINCT h.query_id ORDER BY h.query_id)
         FILTER (WHERE h.depth = 0 AND h.query_id IS NOT NULL) AS query_ids
FROM @extschema@.lock_tree_history h
GROUP BY h.sampled_at;
