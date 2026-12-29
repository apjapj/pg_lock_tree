# family reads: what other extensions may call

**For: someone writing the pg_lock_tree side of a link from another extension.** Which function to
call, which columns to read, and how to tell "nothing happened" from "nobody looked". Each link
follows the same contract as the links that already exist (pg_migration_guard and pg_lag_cause read
`lock_tree_roots()` and `lock_tree_root_holds()` this way):

1. Find pg_lock_tree in `pg_extension`. If it is absent, report *not installed* and keep the basic
   answer exactly as it is without it.
2. Compare `extversion` with the version the function below first shipped in. Older: report *not
   supported* and name the version.
3. Call the function schema-qualified, with `format('%I', extnamespace::regnamespace)`, through
   dynamic SQL, so the caller's extension does not depend on pg_lock_tree being installed.
4. Call it with the caller's rights. A permission error is an answer (*not established*, with the
   grant that is missing), not a crash.

Every function here is `SECURITY INVOKER`, read-only, and returns the same columns on PostgreSQL 14
to 19.

## pg_bloat_cause: why autovacuum cannot get onto a table

```sql
SELECT pid, backend_type, state, granted, mode, xact_age, state_age, waiting_for,
       root_pid, depth, path, root_state
FROM lock_tree_relation_blockers('<schema.table>'::regclass);  -- wanted_mode defaults to
                                                                -- 'ShareUpdateExclusiveLock'
```

New in **1.7.0**. One row per lock on the table that conflicts with `SHARE UPDATE EXCLUSIVE`, the
mode `VACUUM` and autovacuum take: granted holders first (`granted = true`), then queued requests.

Why queued requests count: a non-wraparound autovacuum asks for its lock **without waiting** and skips
the table when it is refused, so it never appears as a waiter and the `lock_tree` view shows nothing.
PostgreSQL refuses that conditional request when a conflicting request is already **queued**, not
only when one is granted. Measured on PostgreSQL 18 (`test/34`): a reader holding only `ACCESS SHARE`,
which does not conflict, and an `ALTER TABLE` queued behind it for `ACCESS EXCLUSIVE`; `VACUUM
(SKIP_LOCKED)` printed `skipping vacuum of "lab_t" --- lock not available`, and the function returned
one row, the queued `ALTER`, with `root_pid` = the reader and `root_state = 'idle in transaction'`.

To write the sentence, read each row as:

| columns | meaning |
|---|---|
| `granted = true`, `depth = 0` | this session holds `mode` and waits for nothing: it is the cause |
| `granted = false` | this session is queued for `mode`; `root_pid` and `root_state` name the session it is waiting behind, which is the one to act on |
| `granted = true`, `depth > 0` | this session holds `mode` but is itself waiting (`waiting_for`); `path` is the chain from `root_pid` to it |
| `pid = 0` | a prepared transaction (`state = 'prepared transaction'`); see `pg_prepared_xacts` |
| `backend_type = 'autovacuum worker'` | autovacuum is already on the table; not a blocker |

A **partitioned** table holds no data, and autovacuum works on its partitions: the function reads
locks on the relation it is given and nothing else, so ask about each partition (and each TOAST
table, if that is what autovacuum is on) rather than about the parent.

No rows means no lock on the table stands in autovacuum's way right now. It does not say why
autovacuum has not run: thresholds, cost limits and the xmin horizon are pg_bloat_cause's own
answers. Only a **wraparound** autovacuum waits for the lock, and then it does show in `lock_tree`.

Grants: the same as the `lock_tree` view (`pg_read_all_stats` and `SELECT ON lock_tree`, see
[INSTALL.md](../INSTALL.md#grants)).

## pg_query_regress and pg_slow_cause: did the statement wait?

```sql
SELECT query_id, samples_taken, sample_every, waiting_samples, wait_episodes, waited_at_least,
       longest_wait, first_waited_at, last_waited_at, blocking_samples, unattributed_waits,
       archive_read
FROM lock_tree_query_waits('<window_start>', '<window_end>', ARRAY[<queryid>, ...]::bigint[]);
```

New in **1.7.0**. From the sampled history, so it needs `lock_tree_sample()` on a schedule. Pass the
query ids you care about: with an array you get exactly one row per id, including a row of zeros for
an id that never waited, so a missing row never has to be interpreted.

- **pg_query_regress**: `window_start = baseline_at`, `window_end = current_at` of the comparison.
  The query id is the same number: `pg_stat_statements.queryid` and `pg_stat_activity.query_id`,
  which the sampler records, come from the same core computation. The history is per database, so
  only ask about rows whose `dbid` is the current database.
- **pg_slow_cause**: when the plan carries a `Query Identifier`, ask about that id over a window the
  caller chooses (for example the last day).

It needs `compute_query_id` to be producing ids: `on`, or `auto` with a module such as
pg_stat_statements loaded that asks for them. With it off, every waiting row is recorded without an
id, so every answer is *not established* (`unattributed_waits > 0`). pg_query_regress already
requires pg_stat_statements, so `auto` is enough there; pg_slow_cause does not, so check
`current_setting('compute_query_id')` and say so when it is `off`, or `auto` with nothing asking.

How to read the row, in this order:

| check | answer |
|---|---|
| `samples_taken = 0` | **not established**: nothing sampled the window (no schedule, or pruned) |
| `waiting_samples > 0` | **waited**: `waited_at_least` is the sum of each wait episode's longest observed wait, a lower bound; `longest_wait` the worst single wait; `sample_every` how coarse the sampling was |
| `waiting_samples = 0` and `unattributed_waits = 0` | **did not wait**, at the resolution of `sample_every` |
| `waiting_samples = 0` and `unattributed_waits > 0` | **not established**: some waiting sessions in the window had no query id, and one of them may have been this statement |
| `archive_read = false` | the role may not read `lock_tree_history_archive`; a window older than the hot history may be missing its waits |

`unattributed_waits` is not rare. A session waiting for a **table** lock has no query id while it
waits, because PostgreSQL takes a statement's table locks during parse analysis, before the id
exists; a session waiting for a **row** lock carries its id. Measured on PostgreSQL 18: an `UPDATE`
behind a row lock had `query_id` set, a `SELECT` behind `LOCK ... ACCESS EXCLUSIVE` had it `NULL`.
So this function answers "did it wait for rows" well, and "did it wait for a table" only as
*not established*.

`blocking_samples` is the other direction: samples where a session running the same query id was a
root and made others wait. For an idle-in-transaction root that is its **last** statement's id, not
necessarily the statement that took the lock.

Grants: `SELECT ON lock_tree_history` and `SELECT ON lock_tree_deadlock`. With `SELECT ON
lock_tree_history_archive` as well, archived windows are read too.

## pg_connection_cause: which holders are root blockers

```sql
SELECT root_pid, state, blocked_sessions, max_depth, longest_wait
FROM lock_tree_roots();
```

Nothing new was needed: `lock_tree_roots()` has returned one row per root blocker since the first
release. Join `root_pid` to the connection's `pid` to mark an idle or idle-in-transaction holder that
other sessions are queued behind, with how many (`blocked_sessions`) and for how long
(`longest_wait`). `root_pid = 0` is a prepared transaction, which holds no connection. Ask for
**1.5.3** or later: before it, a waiter behind a waiter behind a prepared transaction could be
reported as a root of its own.

Grants: the same as the `lock_tree` view.

## Not offered

- A per-relation history of autovacuum being kept out. The sampler records lock **waits**, and a
  skipped autovacuum never waits, so there is nothing in the history to read; the live answer above
  is what exists.
- Lock waits by query id from PostgreSQL 19's `pg_stat_lock`. That view is cluster-wide and per lock
  type only (`lock_tree_wait_totals()`); it has no query id.
