/* pg_lock_tree--1.5.2--1.5.3.sql
 *
 * 1.5.3 fixes prepared-transaction chains and the prepared-transaction suggestion.
 *
 * The view definition changes; the output columns, names, types and order do not. CREATE OR
 * REPLACE VIEW keeps the view OID and grants. lock_tree_roots() changes only the suggested
 * action text, with CREATE OR REPLACE FUNCTION so grants survive. The definitions are lifted from
 * pg_lock_tree--1.5.3.sql.
 */
\echo Use "ALTER EXTENSION pg_lock_tree UPDATE TO '1.5.3'" to load this file. \quit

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

COMMENT ON VIEW @extschema@.lock_tree IS
  'Sessions in lock-wait chains. depth 0 = root blocker; path = chain from the root. '
  'Names are unabbreviated; see lock_tree_text_short() for a compact rendering. '
  'Needs pg_read_all_stats (or superuser) to see other users'' queries.';


CREATE OR REPLACE FUNCTION @extschema@.lock_tree_roots()
RETURNS TABLE (
  root_pid          int,
  -- Beside root_pid, which is the only place it can go: the two are one identity, and a session
  -- root has this NULL while a prepared-transaction root has the lock it is holding.
  root_object       text,
  state             text,
  usename           text,
  datname           text,
  application_name  text,
  xact_age          interval,
  state_age         interval,
  blocked_sessions  bigint,
  max_depth         int,
  longest_wait      interval,
  query             text,
  suggested_action  text
)
LANGUAGE sql STABLE
AS $$
  -- The tree is read ONCE, through a MATERIALIZED CTE. This function joins the tree to itself, and
  -- two direct references to lock_tree made PostgreSQL plan and run the view's whole CTE chain
  -- twice: planning alone was 5 to 8 ms warm (18 to 26 ms cold) and execution doubled. Reading it
  -- once halves that, and it also removes a consistency hole: the view reads pg_stat_activity and
  -- pg_locks through volatile functions, so two independent evaluations can disagree mid-query and
  -- join a row against a later snapshot of itself.
  WITH tree AS MATERIALIZED (
    SELECT * FROM @extschema@.lock_tree
  )
  SELECT r.pid,
         r.root_object,
         r.state,
         r.usename,
         r.datname,
         r.application_name,
         r.xact_age,
         r.state_age,
         count(t.pid) FILTER (WHERE t.depth > 0),
         max(t.depth),
         max(t.wait_age),
         r.query,
         CASE
           -- pid 0 is a prepared transaction. It has no backend, so cancel and terminate are
           -- both no-ops on it: pg_cancel_backend(0) returns false and warns that PID 0 is
           -- not a PostgreSQL backend process. The only thing that clears it is ROLLBACK
           -- PREPARED, and the gid is not reachable from here, so name the catalog instead.
           WHEN r.pid = 0
             THEN 'Prepared transaction holding '
                  || coalesce(r.root_object, 'an unidentified object')
                  || ': it has no backend, so cancelling or terminating it does nothing. Run '
                  || 'SELECT gid FROM pg_prepared_xacts, then ROLLBACK PREPARED ''<gid>''.'
           -- Never hand the operator a command that kills the session they are typing in.
           WHEN r.pid = pg_backend_pid()
             THEN 'This is your own session, so there is nothing to terminate. Re-run from '
                  || 'another connection.'
           WHEN r.state LIKE 'idle in transaction%'
             THEN format('Idle in an open transaction. SELECT pg_terminate_backend(%s);', r.pid)
           ELSE format('Try SELECT pg_cancel_backend(%s); then pg_terminate_backend(%s) if it does not clear.',
                       r.pid, r.pid)
         END
  -- Both sides of the join carry root_object, because it is part of the root's identity. Joining
  -- on pid alone put every prepared root against every prepared waiter, so two of them summed
  -- into one row claiming the combined wait count.
  FROM tree r
  JOIN tree t
    ON t.root_pid = r.pid AND t.root_object IS NOT DISTINCT FROM r.root_object
  WHERE r.depth = 0
  GROUP BY r.pid, r.state, r.usename, r.datname, r.application_name,
           r.xact_age, r.state_age, r.query, r.root_object
  ORDER BY count(t.pid) DESC, r.pid, r.root_object
$$;

COMMENT ON FUNCTION @extschema@.lock_tree_roots() IS
  'Head-of-line blockers, most sessions blocked first, with a suggested next step.';

-- 1.5.3 also tightens the interval and retention argument guards. These are CREATE OR REPLACE
-- definitions, so grants and comments survive; the only behaviour change is that NULL or negative
-- older_than/since/until values are refused with a clear error instead of silently pruning or
-- moving rows.

CREATE OR REPLACE FUNCTION @extschema@.lock_tree_prune_alerts(older_than interval DEFAULT interval '1 day')
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
  v_count bigint;
BEGIN
  IF older_than IS NULL OR older_than < interval '0' THEN
    RAISE EXCEPTION
      'lock_tree_prune_alerts() needs older_than >= 0, got %', coalesce(older_than::text, 'NULL')
      USING ERRCODE = '22023';
  END IF;
  WITH gone AS (
    DELETE FROM @extschema@.lock_tree_alert
    WHERE last_notified IS NOT NULL
      AND last_notified < statement_timestamp() - older_than
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM gone;
  RETURN v_count;
END
$$;

CREATE OR REPLACE FUNCTION @extschema@.lock_tree_prune(older_than interval)
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
  v_count bigint;
BEGIN
  IF older_than IS NULL OR older_than < interval '0' THEN
    RAISE EXCEPTION
      'lock_tree_prune() needs older_than >= 0, got %', coalesce(older_than::text, 'NULL')
      USING ERRCODE = '22023';
  END IF;
  -- RETURNING 1 for the same reason as above: without it the CTE cannot be counted.
  --
  -- The deadlock samples are pruned by the same call, and the return value deliberately counts only
  -- the HISTORY rows. That is the number every existing caller reads, and it is the number that
  -- tells you whether the table you care about shrank. Including the deadlock rows would change the
  -- meaning of a function that has returned a history count since 0.4, and at a five second sample
  -- interval it would inflate the figure by a factor of the sample rate for no benefit. One call to
  -- remember rather than two is worth the asymmetry, and this comment is where that lives.
  WITH pruned AS (
    DELETE FROM @extschema@.lock_tree_history
    WHERE sampled_at < statement_timestamp() - older_than
    RETURNING 1
  ),
  -- Not counted, but not optional either: a deadlock sample that is never pruned grows by one row
  -- per sample forever, and an unpruned table is how a diagnostic tool becomes an outage.
  dropped AS (
    DELETE FROM @extschema@.lock_tree_deadlock
    WHERE sampled_at < statement_timestamp() - older_than
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM pruned;
  RETURN v_count;
END
$$;

CREATE OR REPLACE PROCEDURE @extschema@.lock_tree_prune_batched(
  older_than interval,
  batch_size integer DEFAULT 10000
)
LANGUAGE plpgsql
AS $proc$
DECLARE
  total bigint := 0;
  took  bigint;
  n     integer;
BEGIN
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

  LOOP
    -- One batch, chosen by primary key rather than by OFFSET. OFFSET is O(rows skipped), so the
    -- tenth batch walks past every row already deleted and the last one is quadratic in the number
    -- of batches. The index on sampled_at makes this a bounded range scan instead.
    DELETE FROM @extschema@.lock_tree_history h
     WHERE h.ctid IN (
             SELECT c.ctid
             FROM @extschema@.lock_tree_history c
             WHERE c.sampled_at < statement_timestamp() - older_than
             LIMIT batch_size
           );
    GET DIAGNOSTICS n = ROW_COUNT;
    total := total + n;
    EXIT WHEN n = 0;
    COMMIT;
  END LOOP;

  -- The deadlock samples too, for the same reason lock_tree_prune() does them. Deleted in one
  -- statement rather than in batches, because there is one row per sample rather than one per
  -- blocked session, so it is already a thousand times smaller.
  DELETE FROM @extschema@.lock_tree_deadlock
   WHERE sampled_at < statement_timestamp() - older_than;

  RAISE NOTICE 'lock_tree_prune_batched: removed % history rows older than %', total, older_than;
END
$proc$;

CREATE OR REPLACE FUNCTION @extschema@.lock_tree_archive_find(
  since        interval,
  until        interval DEFAULT NULL,
  waiting_like text     DEFAULT NULL,
  application  text     DEFAULT NULL,
  min_wait     interval DEFAULT NULL,
  limit_rows   integer  DEFAULT 200
)
RETURNS TABLE (
  sampled_at    timestamptz,
  peak_sessions int,
  longest_wait  interval,
  total_wait    interval,
  applications  text[],
  queries       text[]
)
LANGUAGE plpgsql STABLE
AS $$
BEGIN
  -- The check, first, before the query is assembled. It raises rather than returning a flag, so a
  -- caller that passes NULL gets an error naming the measurement rather than an empty answer.
  PERFORM @extschema@.lock_tree_archive_since_guard(since);
  IF until IS NOT NULL AND until < interval '0' THEN
    RAISE EXCEPTION
      'lock_tree_archive_find() needs until >= 0, got %', until
      USING ERRCODE = '22023';
  END IF;

  -- One row per sample instant inside the window, and only samples that matched. Counting rows per
  -- timestamp is what a reader wants from an archive: how wide the queue got and for how long, not
  -- one row per blocked session per sample, which is the grain the history is stored at and which
  -- nobody wants to read directly.
  --
  -- The window is applied to sampled_at in both directions. until is optional and defaults to the
  -- present, which is a sensible thing for it to mean; since is not optional because a NULL cannot
  -- become an index bound and would silently become a full scan.
  --
  -- No `samples` column in 1.1.9. It was here in 1.1.8 and was hard-coded to 1::bigint, because the
  -- result is already one row per instant and the column therefore carried no information at all: one
  -- distinct value across 100,000 rows. A column that cannot vary is a column a caller has to wonder
  -- about, and it was dropped rather than given a meaning it could not have.
  RETURN QUERY
  WITH matched AS (
    SELECT a.sampled_at, a.pid, a.wait_age, a.application_name, a.query
    FROM @extschema@.lock_tree_history_archive a
    WHERE a.sampled_at >= statement_timestamp() - since
      AND a.sampled_at < coalesce(statement_timestamp() - until, statement_timestamp())
      -- NULL passes, so a caller who does not care about the lock tag does not have to name one.
      --
      -- ESCAPED, which is the 1.1.9 correction. This was ILIKE '%' || waiting_like || '%', so the
      -- argument behaved as a PATTERN and a search for a relation named t_ matched every tag in the
      -- archive. Measured on the 5,184,000-row fixture: waiting_like => 't_' returned 2,708,221
      -- samples across four different tags, and 't%' returned every sample, where no relation was
      -- named t_ at all. With both characters escaped, 't_' correctly returns nothing.
      --
      -- The argument is documented and named as a SUBSTRING, which is what a DBA searching for a lock
      -- tag means. The escape character is a backslash, chosen because it is not the default for
      -- ILIKE and therefore does not collide with a caller's own habit, and the backslash itself is
      -- doubled first so a caller can still match a literal one.
      AND (waiting_like IS NULL
           OR a.waiting_for ILIKE '%'
                || replace(replace(replace(waiting_like, '\', '\\'), '%', '\%'), '_', '\_')
                || '%' ESCAPE '\')
      AND (application IS NULL OR a.application_name = application)
      -- A null wait_age on a root row is not a short wait, it is an unrecorded one, so the
      -- comparison is explicit rather than relying on NULL ordering.
      AND (min_wait IS NULL
           OR (a.wait_age IS NOT NULL AND a.wait_age >= min_wait))
  ),
  per_sample AS (
    SELECT m.sampled_at,
           count(*)::int                          AS peak_sessions,
           max(m.wait_age)                        AS longest_wait,
           sum(coalesce(m.wait_age, interval '0')) AS total_wait,
           -- NULL elements excluded rather than rendered as empty: an empty application name in
           -- this array would be indistinguishable from a session that set one to the empty string,
           -- and lock_tree_duration_by_application() reports the empty case as its own row for the
           -- same reason.
           array_agg(DISTINCT m.application_name) FILTER (WHERE m.application_name IS NOT NULL)
                                                    AS applications,
           -- The distinct statements rather than one per session, because a sample of twelve waiters
           -- on the same SELECT is one statement that happened twelve times.
           array_agg(DISTINCT m.query) FILTER (WHERE m.query IS NOT NULL AND m.query <> '')
                                                    AS queries
    FROM matched m
    GROUP BY m.sampled_at
  )
  SELECT p.sampled_at,
         p.peak_sessions,
         p.longest_wait,
         p.total_wait,
         p.applications,
         p.queries
  FROM per_sample p
  -- Newest first, and capped. A caller searching an archive is looking for when something happened,
  -- not for a census, and an uncapped result from a year of history is a result nobody reads.
  -- The cap is applied OUTSIDE the aggregation, so the per-sample figures are not silently wrong:
  -- only the number of instants returned is limited.
  ORDER BY p.sampled_at DESC
  LIMIT greatest(coalesce(limit_rows, 200), 1);
END
$$;

CREATE OR REPLACE FUNCTION @extschema@.lock_tree_archive_since_guard(since interval)
RETURNS boolean
LANGUAGE plpgsql VOLATILE
AS $$
BEGIN
  IF since IS NULL THEN
    RAISE EXCEPTION
      'lock_tree_archive_find() needs a since window, because a NULL cannot become an index bound and would scan the whole archive. Note that since is not a performance limit: a window wider than the archive is accepted and reads all of it. Cost follows the rows the window contains, so a narrower window is cheaper in proportion, but the window is never the difference between working and hanging.'
      USING ERRCODE = '22023';
  END IF;
  IF since < interval '0' THEN
    RAISE EXCEPTION
      'lock_tree_archive_find() needs since >= 0, got %', since
      USING ERRCODE = '22023';
  END IF;
  RETURN true;
END
$$;

COMMENT ON FUNCTION @extschema@.lock_tree_archive_since_guard(interval) IS
  'Refuses a NULL or negative window for lock_tree_archive_find(), which needs a bound and cannot enforce one from a SQL body: a guard joined into the query is below its LIMIT and is never reached. A very wide non-negative since is accepted, because the archive''s span changes as rows are archived and computing it would cost the scan the check exists to avoid. Not useful on its own, call lock_tree_archive_find() instead.';

CREATE OR REPLACE PROCEDURE @extschema@.lock_tree_archive(
  older_than interval,
  batch_size integer DEFAULT 10000
)
LANGUAGE plpgsql
AS $proc$
DECLARE
  cutoff   timestamptz;
  total    bigint := 0;
  n        integer;
  batch    tid[];
BEGIN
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

  -- Frozen once, outside the loop. statement_timestamp() moves as the batches commit, so a cutoff
  -- recomputed per batch would drift and the last batches would move a slightly different set than
  -- the first. These functions do not agree with themselves across two calls for the same reason,
  -- and here the drift would be written to disk rather than merely printed.
  cutoff := statement_timestamp() - older_than;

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
    SELECT array_agg(c.ctid) INTO batch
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
  END LOOP;

  RAISE NOTICE
    'lock_tree_archive: moved % history rows older than % into lock_tree_history_archive',
    total, older_than;
END
$proc$;
