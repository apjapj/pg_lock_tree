# wait totals from PostgreSQL 19

**For: whoever wants to know how often lock waits happen, not only who is waiting now.**
`lock_tree_wait_totals()` exposes PostgreSQL 19's cumulative `pg_stat_lock` view through one small
function. It is optional: on PostgreSQL 14 to 18 it returns no rows and a `NOTICE`, and no
existing function or view changes.

PostgreSQL 19 added `pg_stat_lock`, the first built-in history of lock waits. It is cluster-wide and
cumulative, one row per lock type, not a live queue and not per session or per query. Use
`lock_tree` and `lock_tree_roots()` for the live tree; use this for totals since the counters were
reset.

## Use

```sql
SELECT locktype, waits, wait_time_ms, fastpath_exceeded, stats_reset
FROM lock_tree_wait_totals()
ORDER BY locktype;
```

| Column | Meaning |
|---|---|
| `locktype` | The lock type, such as `relation`, `transactionid` or `advisory`. |
| `waits` | Waits since `stats_reset` that ended by acquiring the lock after waiting longer than `deadlock_timeout`. |
| `wait_time_ms` | Total milliseconds spent in those counted waits. |
| `fastpath_exceeded` | Lock acquisitions that could not use a fast-path slot because the per-backend fast-path slots were full. `max_locks_per_transaction` and a restart change the slot supply. |
| `stats_reset` | When these counters were last reset by `pg_stat_reset_shared('lock')`. |

A wait shorter than `deadlock_timeout`, a wait cancelled by `pg_cancel_backend()`, and a wait that
ends in a deadlock are not counted. The counters are always on; there is no collection setting.
Reading `pg_stat_lock` needs no special grant on PostgreSQL 19.0: `PUBLIC` can select it, and
`lock_tree_wait_totals()` is `SECURITY INVOKER`. Resetting it with
`SELECT pg_stat_reset_shared('lock');` needs superuser by default.

## Worked output

These are real observations from PostgreSQL 19.0, each after a reset and one wait longer than the
one-second `deadlock_timeout`:

<!-- illustrative: observed on PostgreSQL 19.0 in the lab; three separate runs, each reset first -->
```text
  locktype      | waits | wait_time_ms | fastpath_exceeded
----------------+-------+--------------+-------------------
  advisory      |     1 |     2829.573 |                 0
  relation      |     1 |     3042.686 |                 0
  transactionid |     1 |     3352.856 |                 0
```

The values differ because they are three separate waits, not a single snapshot: an advisory lock
wait, a relation lock wait and a row-update transaction wait. Each affected only its own lock type.
Forcing more relation locks in one transaction than the fast-path slots allow raises
`fastpath_exceeded`; on the lab server, 80 relation locks at `max_locks_per_transaction = 128`
left it at 0, while the same 80 at 32 raised it.

## From two readings to a rate

The view is cumulative, so take two readings and divide by the time between them. In `psql`, store
one reading for a lock type with `\gset`, then compare the next reading; nothing is stored in the
database:

```sql
SELECT clock_timestamp() AS at, waits, wait_time_ms
FROM lock_tree_wait_totals() WHERE locktype = 'relation' \gset

-- after your interval
SELECT waits - :waits AS added_waits,
       wait_time_ms - :wait_time_ms AS added_wait_ms,
       extract(epoch FROM clock_timestamp() - :'at'::timestamptz) AS elapsed_s,
       (waits - :waits) / extract(epoch FROM clock_timestamp() - :'at'::timestamptz)
         AS waits_per_second,
       (wait_time_ms - :wait_time_ms) / extract(epoch FROM clock_timestamp() - :'at'::timestamptz)
         AS wait_ms_per_second
FROM lock_tree_wait_totals() WHERE locktype = 'relation';
```

If `stats_reset` changes between the readings, the counters were reset: discard that interval and
start again. `waits_per_second` is an arrival rate of counted waits; `wait_ms_per_second` is the
fraction of one second spent in counted waits per second, so a value above 1000 means more than one
waiting session's worth of counted wait time on average.

## PostgreSQL 14 to 18

`pg_stat_lock` does not exist before PostgreSQL 19 and `lock_tree_wait_totals()` does not read it
there. Calling the function returns zero rows and raises:

```text
NOTICE:  lock_tree_wait_totals() needs PostgreSQL 19 or later (pg_stat_lock); this server is 18.6 ...
```

The function is installed by the normal fresh-install and `1.5.3 -> 1.6.0` scripts, and the upgrade
is additive: it creates this function and its comment and touches no existing object, column,
signature or grant.
