# pg_lock_tree changelog

## 1.7.0 (2026-12-29)

Two read functions for the extensions that link to pg_lock_tree, a fix to the rate
`lock_tree_history_size()` reports, and a pinned `search_path` on every function with install and
update scripts that bind only to `pg_catalog`, which closes two privilege issues in every earlier
version (`SECURITY.md`). Update path 1.6.0 -> 1.7.0; see `docs/family-reads.md` for which sibling
calls what.

**`lock_tree_relation_blockers(rel, wanted_mode)`**, for pg_bloat_cause: live, one row per lock on one
relation whose mode conflicts with `wanted_mode` (default `ShareUpdateExclusiveLock`), granted holders
first, then queued requests, each with its chain from `lock_tree` (`root_pid`, `depth`, `path`,
`root_state`). Queued requests are included because PostgreSQL refuses a conditional acquire, which
is what a non-wraparound autovacuum makes, while a conflicting request is waiting; measured with a
queued `ALTER TABLE` behind an `ACCESS SHARE` reader, where `VACUUM (SKIP_LOCKED)` skipped the table.

**`lock_tree_query_waits(window_start, window_end, query_ids)`**, for pg_query_regress and
pg_slow_cause: from the sampled history, per waiting query id, samples waiting, wait episodes, a
lower-bound wait time, the longest wait, and `samples_taken` from `lock_tree_deadlock` so an
unsampled window reads as not established rather than as zero. Reads the archive when the caller may
(`archive_read`). `unattributed_waits` counts waiting rows with no query id: a session waiting for a
table lock has none while it waits, because table locks are taken during parse analysis, before the
id is computed (measured on 18; row-lock waiters carry their id). `docs/reference.md` and `demo.sql`
said every waiter had a NULL query id; both now say which waiters do.

**Fixed: `lock_tree_history_size()` overstated `bytes_per_day` and understated `days_to_1gb`** by the
number of samples in the table, since the function was added: it divided the table's bytes by one
sample interval instead of by the time the history took to write. One day sampled every minute
(1,992 kB) read as 2,801 MB a day and 0.4 days to a gigabyte instead of about 525. Same columns;
`CREATE OR REPLACE`, so the grant survives. Recorded as `defects/history-size-rate`; `test/34` catches
it. The docs also stop quoting the pre-1.5.1 timing: the `GROUP BY` rewrite in 1.5.1 measured 2.95 s
on a year of history, down from 6.3 s.

**Security: every function now pins `search_path = pg_catalog, pg_temp`.** Before 1.7.0 only
`lock_tree_sample()` and `lock_tree_redact()` pinned it, to `pg_catalog` alone, which leaves PostgreSQL
searching `pg_temp` first for relations. For `lock_tree_sample()`, which is `SECURITY DEFINER`, that let
a role with `EXECUTE` on it run code with the owner's rights. Every version from 0.4, which added the
function, to 1.6.0 is affected and no longer supported; before 1.0.1 that was any role, since
`EXECUTE` was granted to `PUBLIC` (`SECURITY.md` has the workaround). Every other function followed the caller's path. The
update script sets the pin with `ALTER FUNCTION`, so grants and comments survive. Three exceptions:
`lock_tree_age()`, `lock_tree_mode_short()` and `lock_tree_state_short()` take a SQL-standard body
instead, because a pinned SQL function is never inlined and these run once per tree line. Such a
body binds its names when the extension is installed or updated, so every operator in it is written
`OPERATOR(pg_catalog.x)` and every type pg_catalog-qualified, and `scripts/check-install-binding.sh`
checks in `pg_depend`, with look-alike operators created beforehand, that they bind to nothing else; and
`lock_tree_archive()` and `lock_tree_prune_batched()` set the path inside their bodies, after every
`COMMIT`, because PostgreSQL refuses `COMMIT` in a procedure with a `SET` clause.
`lock_tree_statements()` now finds `pg_stat_statements` through the schema its extension is installed
in. The install and update scripts now resolve every name in `pg_catalog` alone, and the update
re-creates `lock_tree` and `lock_tree_replay_samples`. In every earlier version, from 0.1, the views
were bound to whatever operators and functions the installing role's search_path found, starting
with the extension's own schema. So a role able to create objects there beforehand could get its
own operator bound into `lock_tree`, and run it with the rights of whoever read the view
(`SECURITY.md`). `scripts/check-install-binding.sh` puts look-alikes of every operator and function
the scripts name into the schema, then installs fresh and updates from 1.6.0 after an install that
had bound them. It requires nothing outside `pg_catalog` in `pg_depend`. One visible change follows from the pin: relations in reader output and alert payloads
are always schema-qualified (`on public.ledger`), where they used to follow the caller's path;
`SELECT * FROM lock_tree` still does. Measured on a 320-session queue on 18, before and after: no incident reader got slower, and the
SQL readers were 18 to 25% faster, probably because a pinned function keeps its plan. `test/35` plants look-alike
functions, operators and temporary views in front of `pg_catalog` and calls every function;
`defects/sample-temp-first` and `defects/roots-unpinned` record the two shapes it catches.

**Smaller fixes.** `demo.sql` now refuses to run when `lock_tree_history` holds rows it did not write,
instead of emptying them; its header said "safe to re-run". `ci/job.sh`, `ci/server.sh`, `ci/psql`
and `scripts/check-defects.sh` name their container `pg-test-lock-tree-ci-<major>` (override with
`CI_CONTAINER`), a name shared test hosts recognise, and two majors no longer clash. The Dependabot
configuration no longer names a reviewer account. The release kit is re-vendored from the shared harness, whose
public-release scan is stricter; the replication CI files, which name internal hosts and accounts,
are left out of the public tree and the PGXN archive.

## 1.6.0 (2026-12-26)

`lock_tree_wait_totals()` exposes PostgreSQL 19's `pg_stat_lock` totals: one row per lock type with
`waits`, `wait_time_ms`, `fastpath_exceeded` and `stats_reset`, cumulative cluster-wide since reset
and counting only waits longer than `deadlock_timeout` that ended by acquiring the lock. On
PostgreSQL 14 to 18 it returns no rows and a `NOTICE`; the dynamic query is never planned or run
there. Optional and additive: one function and its comment, with the 1.5.3 -> 1.6.0 update path; no
existing object, column, signature or grant changes. See `docs/wait-totals.md` and `test/33`.

**PGXN listing.** The PGXN page now lists only reader documentation. Test, CI, script, defect and
generated example files stay in the archive but are marked `no_index`; the GitHub issue and pull
request templates, the release route and the 1.5.3 close-out audit no longer ship in the PGXN
archive. The distribution also states its release status and topic tags, and `scripts/release.sh`
fails if noise returns to the documentation list or the git identity is not the maintainer address.

## 1.5.3 (2026-12-16)

Fixes two defects in prepared-transaction roots, both introduced in 0.8: a waiter behind a
session that is itself waiting behind a prepared transaction was split into a phantom chain, and
the prepared-transaction suggestion omitted the `>` from `'<gid>'`. No signature, returned column,
returned row type, table or grant changes.

**Retention argument guards.** `lock_tree_prune()`, `lock_tree_prune_batched()`,
`lock_tree_archive()` and `lock_tree_prune_alerts()` now reject a NULL or negative `older_than`
with SQLSTATE 22023 instead of silently pruning or moving rows (a negative interval made the
cutoff a future time and could delete or archive rows with future timestamps).
`lock_tree_archive_find()` rejects a negative `since` or `until`; zero and a NULL `until` remain
valid. The read-only window functions keep accepting NULL, zero and negative windows as
empty/future windows. This is a behaviour change for bad inputs only; valid calls are unchanged.

### A waiter behind a waiter behind a prepared transaction was split off

Reproduced on PostgreSQL 14.24, 18.6 and 19.0 with 1.5.2: one prepared transaction holds a table
lock (`pay-991`), session A waits on `CREATE INDEX` (`pg_blocking_pids(A) = {0}`), and session B
waits on `INSERT` behind A (`pg_blocking_pids(B) = {A}`). The view returned the prepared root at
depth 0, A at depth 1 under pid 0, and B at depth 1 under **root pid A** with path `{A,B}`: B was
split off under a root that was itself waiting, and A had no depth-0 row. `lock_tree_text()` and
`lock_tree_text_short()` drew A and B at equal indentation. `lock_tree_roots()` reported
`blocked_sessions = 1, max_depth = 1` instead of 2 and 2, and `lock_tree_actions()` described the
same undercount. `lock_tree_wide()` returned two roots, the second with NULL state/application and
the name of a waiting session; `lock_tree_summary()` reported `max_depth = 1`; history sampled the
split rows; `lock_tree_notify()` sent two onsets (one for the prepared root with 1 blocked and one
for the phantom session root A), and `lock_tree_notify_resolved()` cleared both.

The cause was in the view's traversal, not in aggregation. `prep_edge` only recognised a waiter
whose `blocked_by` was exactly `{0}`, and the recursive `walk` under a prepared root (`root_object`
non-NULL) accepted only edges carrying that same root object. Every session-to-session edge carries
`object = NULL`, so the walk could not follow A → B under the prepared root. Because `walk` also
seeds from every blocker to preserve deadlock cycles, A's seed formed a rootless chain A → B; the
ranking kept A with the real prepared root but had nowhere else to put B, so B stayed under the
seed A. When a waiter was blocked by a prepared transaction **and** another blocker,
`blocked_by = {0, R}`, the exact-array condition dropped the prepared edge entirely, so the
prepared root disappeared from the view entirely.

The view now:

- keeps a prepared edge whenever `0 = ANY(blocked_by)`, for both matched and fallback prepared
  edges, so a prepared root that shares a waiter with a session remains visible;
- lets the walk follow objectless session edges under a prepared root as well as a session root
  (while still not crossing prepared root objects or attaching the unmatched prepared fallback to
  a matched prepared root).

`lock_tree`, `lock_tree_text()`, `lock_tree_text_short()`, `lock_tree_wide()`,
`lock_tree_summary()`, `lock_tree_roots()`, `lock_tree_actions()`, `lock_tree_sample()` and its
history, `lock_tree_notify()` and `lock_tree_notify_resolved()` are all fixed through the view.
`lock_tree_command()` still returns no statement for a prepared root (correct: there is no backend
to cancel or terminate). `lock_tree_root_holds()` and `lock_tree_deadlock_cycle()` were checked and
are unchanged in shape. An ordinary session-root chain is unchanged.

### The prepared-transaction suggestion had a malformed placeholder

`lock_tree_roots()` told the operator to run
`ROLLBACK PREPARED '<gid'.` - the closing `>` was missing. The string was correct through 0.7 and
the regression arrived in 0.8 with the new suggestion text. It is now
`ROLLBACK PREPARED '<gid>'.`, matching the docs and test/04. Also introduced in 0.8.

### Tests and upgrade paths

`test/30_prepared_chain.sql` adds **76 assertions**: the two-deep chain, a three-deep chain, two
prepared roots with their own two-deep chains, a waiter behind both a prepared transaction and a
session, an ordinary deadlock, and an ordinary session-root chain. On 1.5.2 it fails 47 of 76
assertions on 14, 18 and 19.0; the ordinary-session and deadlock controls pass. The full suite is
now 718 assertions (was 642).

Upgrade paths from 1.5.2 and from 1.4.0 are tested: the 1.5.2 → 1.5.3 script replaces the view
and `lock_tree_roots()` with `CREATE OR REPLACE` so OIDs, grants and comments survive, and
`1.4.0` follows its existing path through 1.5.0, 1.5.1 and 1.5.2. `defects/` patches are retargeted
at 1.5.3. No released SQL file is edited.

## 1.5.2 (2026-12-02)

PGXN packaging and public-name cleanup release. No SQL changes over 1.5.1: the 1.5.2 release
script is the 1.5.1 SQL unchanged, and the 1.5.1 -> 1.5.2 update path is empty.

The public tree no longer names the private runner host, the private harness, the private image
pipeline, or the reserved extension. CI labels and image locations come from repository variables.

## 1.5.1 (2026-10-21)

`lock_tree_history_size()` counts samples with one `GROUP BY` pass instead of `count(DISTINCT
sampled_at)`. On the 63M-row fixture the old form measured 5.0 s of a 6.3 s call; the `GROUP BY`
form measured 2.95 s. The row count comes from the same pass as `sum(n)`, so the function still
reads the history once.

No row type, name, order or grant changes. The update path from 1.5.0 replaces one function.

## 1.5.0 (2026-10-21)

`lock_tree_backend(pid)` reports one backend by pid: database, backend type, application, the lock
it waits for and how long, its immediate blockers, and every granted lock it holds as "mode on
object". It starts from `pg_stat_activity`, so it answers for a session that is not in the wait tree
as well; a pid that has gone returns no row.

Additive: one function and its `COMMENT`; no existing object, column, signature or grant changes.
The update path from 1.4.0 is one `CREATE FUNCTION`.

## 1.4.0 (2026-10-21)

`lock_tree_deadlock_cycle()` names a live wait-for cycle: one row per participant, with
`blocked_by` naming the immediate blocker (the other participant in a two-party cycle; the next one
in a longer cycle), the lock each is waiting for and the query. PostgreSQL resolves
a deadlock after `deadlock_timeout` and the history only catches a cycle a sample landed inside;
while the cycle still exists, this reports it directly.

Additive: one function and its `COMMENT`. No existing object, column, signature or grant changes.
The after-the-fact record is still the server log and the sampled history; this function does not
read the log and is empty once the server has resolved the deadlock.

## 1.3.0 (2026-10-21)

`lock_tree_root_holds()` reports the hold side of the tree: one row per granted lock a root holds
that at least one session in its tree is waiting for, with the held mode, the requested mode and the
number of waiting sessions. `lock_tree` already said what each waiter asked for; this says which lock
the root holds and how the two modes differ.

New function only. No existing object, column, signature or grant changes, so the update path is one
`CREATE FUNCTION` and its `COMMENT`, and the extension's default permissions are unchanged.
`lock_tree_sample()` also gains `SET lock_timeout = '1s'`, matching the two sibling samplers: a
scheduled sample now fails visibly rather than waiting behind a lock on the history table. The
function groups by requested mode because two waiters can ask for different modes on one held lock;
a prepared-transaction root is matched by the same lock identity the view already uses, since it has
no pid.

## 1.2.1 (2026-10-20)

One function body changes: `lock_tree_roots()` now reads the `lock_tree` view **once**, through a
`MATERIALIZED` CTE, instead of referencing it twice. It returns exactly the same columns and rows.
The function changes with `CREATE OR REPLACE`, never a `DROP`, so grants and the `COMMENT` survive;
`scripts/check-upgrade.sh` compares the 1.2.0 update path to a fresh install.

### Why the two reads were a defect, not just a cost

The function joins the tree to itself to pair each root with its waiters. Two direct references to
the view made PostgreSQL inline it twice, so the view's whole CTE chain (`act`, `prep`, `prep_edge`,
`edge`, `seed`, `walk`, `waiting`) was planned and executed twice per call. On PostgreSQL 18.6, idle:
planning 5 to 8 ms warm (18 to 26 ms in a cold backend) and execution about 2.6 ms before, against
about 4 ms planning and 1.5 ms execution after one materialized read. The median call went from about
8 ms to about 6 ms warm, beside a 1 ms `pg_blocking_pids()` floor, which is what
the read-overhead benchmark measures.

The second reason matters more than the milliseconds: the view reads `pg_stat_activity` and
`pg_locks` through volatile functions. Two independent evaluations are two snapshots, so the root
side and the waiter side could disagree in the middle of a query and pair a root with a waiter from
a different moment. One materialized read is one snapshot.

### For the book

This release changes no measured output. The release delta report's correct verdict is
"re-measure only"; the book's pin stays at v1.2.0 until that report is reviewed, and the measured
numbers in the existing entry remain valid.

## 1.2.0 (2026-10-18)

Two additive payload keys on both `NOTIFY` payloads, the `level` and `previous_level` the
pg_incident_watch family contract reserves for escalation. No signature, returned column or table
changes. Both functions change with `CREATE OR REPLACE`, never a `DROP`, so grants and `COMMENT`s
survive; `scripts/check-upgrade.sh` compares every starting version to a fresh install and confirms
it.

### Escalation is carried by a payload field, not a third event

The family contract carries an onset and an escalation on the same `alerting` event. A consumer tells
them apart by `previous_level`: null at onset, the previous level at each escalation. `level` is the
count of notifications for the subject read AFTER the increment, so it is 1 at onset, 2 at the first
escalation, 3 at the second. The `cleared` payload carries the last level reached at `level`, with
`previous_level` absent rather than present-and-null, so a listener sees how far the incident got.

`lock_tree_notify()` computes both in the branch that sends the payload: the onset sets level 1 and a
null previous, and the escalation reads `prior.notify_count + 1` from the row it is updating, which
is the level after the increment. `lock_tree_notify_resolved()` sets `level` from the swept row's
`notify_count`. `notified_count` stays on the cleared payload; keys are added, never removed, and the
two carry the same value.

`test/11_alert.sql` asserts the exact levels: onset 1 with a null previous, first escalation 2 with
previous 1, a sample at the same level silent, and `cleared` at the last level with no
`previous_level`. The meaning of the keys is pinned in ALERTS.md in the umbrella repository, not
here, and this release is the first tool to send them.

## 1.1.16 (2026-10-11)

The smaller half of the review behind 1.1.15, and one defect that review led to. One helper function
is added; four function bodies change with `CREATE OR REPLACE` and three helpers with `ALTER
FUNCTION`, so existing grants survive the update, checked by comparing `proacl` before and after. No
signature, returned column or table changes.

### A root that came back while being resolved was reported cleared and then never alerted again

`lock_tree_notify_resolved()` read the live tree twice: a `SELECT` chose which roots to report
`cleared`, and a separate `DELETE` chose which stored state to forget. A root that started blocking
again between the two was reported cleared and kept. The next `lock_tree_notify()` found its row,
treated it as already alerted, and sent nothing: a listener had been told the incident was over while
it was still going on, and was told nothing more.

Measured on PostgreSQL 14 and 16 by opening the gap deterministically: the resolver ran with a
`search_path` putting a `pg_notify` that sleeps three seconds ahead of `pg_catalog`'s, and a session
connected beforehand started waiting on the same root while it slept. It reported 1 cleared, kept 1
alert row, and the next `lock_tree_notify()` sent 0. The window in normal running is the time between
two statements, and only a session already connected can fall into it, because a newer backend is not
in the resolver's `pg_stat_activity` snapshot; a first attempt with a fresh session could not
reproduce it for exactly that reason.

The decision and the deletion are now one statement: `DELETE ... RETURNING` forgets a root and its
`RETURNING` is what is reported, so a root is reported cleared exactly when its state is gone, and its
return is a new incident that alerts again. `scripts/check-alert.sh` gains this case and fails three
checks against 1.1.15.

### One definition of the alert policy key

`lock_tree_policy_key(min_blocked, min_depth, min_wait)` renders the thresholds as the string half of
`lock_tree_alert`'s key. `lock_tree_notify()` wrote rows under it and `lock_tree_notify_resolved()`
read them back, and each built it by hand, three times in all, under a comment warning that if they
ever disagreed resolutions would be reported for alerts never sent. Both now call the helper. It is
`STABLE`, not `IMMUTABLE`, because an interval's text form follows `IntervalStyle`, and it is listed in
docs/reference.md as not stable.

### first_waiting_for is what the longest waiter wants

`lock_tree_wide().first_waiting_for` was `min(waiting_for)`, the alphabetically least lock
description, which agreed with "first" only when every waiter in the tree wanted the same lock. It is
now the lock the longest-waiting session wants. `test/25_first_waiting_for.sql` builds one root whose
older waiter queues on the table that sorts last; it fails against 1.1.15.

### Smaller

- `lock_tree_actions()` returns no lines on a quiet database, as `lock_tree_command()` returns none.
  It returned a lone header, "-- 0 root blocker(s)".
- `lock_tree_age()`, `lock_tree_mode_short()` and `lock_tree_state_short()` are `PARALLEL SAFE`.

## 1.1.15 (2026-10-11)

Three defects, found by a review of 1.1.14 and each measured on PostgreSQL 14 and 16 before anything
was changed. Three function bodies change, each with `CREATE OR REPLACE`, and nothing else: no
signature, no returned column, no table, no grant. `pg_lock_tree--1.1.14--1.1.15.sql` replaces the
three functions and keeps existing grants, which was checked by granting `EXECUTE` on each to a role,
revoking it from `PUBLIC`, updating, and comparing `proacl` before and after.

### Alert payloads carried the wrong application name

**Alert payloads could name the wrong application in every release that sends them, up to and
including 1.1.14.** The aggregate dates from 0.5, which introduced `lock_tree_wide()`. It took
`max(application_name)` over the whole tree, waiters included, so the root was reported under
whichever name in its tree sorted last: a root running as
`nightly_batch` with one waiter running as `web` was reported as `web`. That value is the
`application_name` in the alert payload and in `lock_tree_alert`, the key docs/alerting.md tells a
listener to route on. A page routed by application went to the team owning the waiting application,
not the blocking one, whenever the waiter's name sorted after the blocker's.

It is now the root row's own name, as the `state` column beside it already was. `test/08_wide.sql`
passed throughout because its waiters were named `api_worker_N`, which sorts before the root's
`nightly_reconciliation`; they now sort after it, and the assertion fails against 1.1.14.

### A quiet root was notified again when another root escalated

`lock_tree_notify()` keeps a per-root flag so that a root which is notable but unchanged stays quiet.
The flag was reset only for roots below every threshold, so once one root fired in a call, every
later notable-but-unchanged root inherited it and was sent the payload it had already received. The
return value did not count those. Measured with two roots, one escalating from 1 waiter to 6 and one
steady at 3: the call returned 1 and a listener received 2. The flag is now reset for every root.

`test/11_alert.sql` asserts return values, and pgTAP cannot see notifications, so it could not catch
this. `scripts/check-alert.sh` gains a two-root section that counts what a separate listener actually
receives, and checks the application name in every payload. Against 1.1.14 it fails three checks.

### lock_tree_history_statements() described the roots, not the sessions they held up

It aggregated over rows carrying a `query_id`, which are exactly the root rows, so
`blocked_sessions` equalled `samples`, `deepest_chain` was 0, and `longest_wait` was the root's own
`wait_age`, NULL in a real sample. On test/12's fixture, 5 waiters at each of 3 samples reported 3
blocked sessions instead of 15. It now joins each root to its waiters at the same sample, on
`root_pid` and `root_object`, the join `lock_tree_duration()` has had since 0.13, with the explicit
`sampled_at` bound 1.1.5 added there. `applications` is the blockers' applications, as before, with
NULLs left out as `lock_tree_duration()` leaves them out.

`test/12_history_statements.sql` asserted the old values as correct ("3 samples, not the 15 rows of
the chain"), and its fixture wrote root and waiter rows with `now()` in separate autocommitted
statements, so they never shared a `sampled_at` and no join could have matched them. The fixture now
runs in one transaction and the expectations are counted from it by hand.

### A spliced sentence in the install script header

Since 1.1.11 the header read "1.1.10 was * 1.1.10 is a soak release". Fixed in
`pg_lock_tree--1.1.15.sql`; the released scripts are not edited.

## 1.1.14 (2026-10-11)

Documentation and repository scaffolding only. No SQL changes, and therefore no object difference
from 1.1.13: `pg_lock_tree--1.1.14.sql` is byte-for-byte what 1.1.13 creates below its header, and
`pg_lock_tree--1.1.13--1.1.14.sql` is a comment, like 1.1.12 to 1.1.13 was.

### The README meets a new reader

The README already routed by audience, in "Where to go", and then listed all eleven documents flat
underneath it. So a reader was routed and then immediately shown everything anyway, including
`CHANGELOG.md`, `CONTRIBUTING.md` and `scenarios/`, which a first-time user has no reason to open.
The list is now grouped: read this first, read this when the situation arrives, reference. Nothing was
deleted; the grouping is the whole change.

### Two requirements and one caveat, moved out of INSTALL.md

`make install` needs a superuser shell and the server development headers. That was in INSTALL.md ten
times and in the README twice, which is the wrong way round for the two facts a reader meets first.

RDS, Aurora and other managed instances were the sharper case. `INSTALL.md` section C says the path is
untested and adds "Stated plainly, because the README has claimed it before without evidence." The
README now carries the caveat itself, in the same terms: plausible via `pg_tle`, not tested.

### SECURITY.md no longer dates itself

It said the e-mail "works today, while the repository is private", which stops being true the moment
the repository is public, and told readers the GitHub advisory route "is not available until the
repository is public", which stops being useful at exactly the same moment. Both now describe the
e-mail as the channel that works either way and the GitHub button as one that appears when the
repository is public.

### CI badge

Added, and it renders as a broken image until this repository is public. That was the deliberate
trade: the alternative is a second commit after publication purely to add a badge.

### Issue and pull request templates

Short forms asking for the version, the PostgreSQL version, and the output of
`SELECT * FROM lock_tree_text()`, which usually answers the question by itself. The pull request
template links `CONTRIBUTING.md`'s md5 copy rule and asks for the "saw it fail, then saw it pass"
evidence, because a check that was never seen to fail is not evidence that it can.

## 1.1.13 (2026-10-09)

Documentation only. No SQL changes, and therefore no update script: 1.1.12 and 1.1.13 install the same
objects, and `check-upgrade` confirms every path still converges on a fresh install.

### A false claim about payload size, corrected

`docs/alerting.md` said "The server enforces an 8000-byte payload limit and this is far below it."
The first half is true and the sentence as a whole is not: nothing in this extension measures the
payload. There is no `octet_length` or any equivalent in `pg_lock_tree--1.1.12.sql`, so the margin
between the shipped payload and the limit is arithmetic rather than a guarantee, and the document
implied a check that does not exist.

Measured on PostgreSQL 18.6 while correcting it, because the original sentence was written from memory
and was wrong in a second way as well. PostgreSQL **refuses** an oversized `NOTIFY`, it does not
truncate:

```
payload 7995 + channel "ch"  -> NOTIFY
payload 8000 + channel "ch"  -> NOTIFY
payload 8003 + channel "ch"  -> ERROR:  payload string too long
```

The bound is on the whole message including the channel, not on the payload alone, so "8000 bytes or
more" is off by a couple of bytes in the permissive direction. Over the bound the statement raises,
and because `lock_tree_notify()` is a PL/pgSQL sweep over `lock_tree_alert`, that exception aborts the
sweep and returns an error to the caller. It does not drop one message quietly.

The payload as shipped measures 334 bytes, and 4,624 in a worst case built to be absurd, with
4,000-character names in every text key. Both figures come from building the same `json_build_object`
the function builds.

This does not change what the extension does. It changes what the documentation claims about it, which
is worth a release of its own because a reader sizing a future payload key would otherwise reason from
a guarantee that was never built.

**Correction, made on main after the v1.1.13 tag.** The entry above is left as it shipped, and the tag
is not moved. Its measurement was wrong: 8000 bytes is not accepted, and the limit does not include
the channel. Re-measured with `pg_notify(channel, repeat('x', n))` on PostgreSQL 14, 18.6 and 19beta4:

```
payload 7999, channel "ab" (2 chars)   -> sent
payload 8000, channel "ab" (2 chars)   -> ERROR:  payload string too long
payload 7999, channel of 31 chars      -> sent
payload 8000, channel of 31 chars      -> ERROR:  payload string too long
NOTIFY ch, '<8000-byte literal>'       -> ERROR:  payload string too long
```

The largest payload that is sent is 7999 bytes, and the channel name's length makes no difference.
That matches PostgreSQL's source, which compares the payload alone with `NOTIFY_PAYLOAD_MAX_LENGTH`
(8000) and refuses anything that long or longer. The conclusion of the entry stands: an oversized
payload is refused with an error, never truncated. Corrected in `docs/alerting.md`, and in rule 4 of the
umbrella's alert contract in pg_incident_watch.

**Removed on main after the v1.1.13 tag: the 0.x scripts.** The 32 release and update scripts from
0.1 to 0.16, including `0.16--1.0.0`, are gone from the tree, so `make install` installs 1.0.0 and later
only and the oldest version an update starts from is 1.0.0. Nothing is lost: every one of them is in
git history, at the `v0.*` tags while those stand, and in the backup archive taken before this. No 0.x
installation is known to exist; one that did would update with a checkout from before the removal.
The 0.x entries below stay as written, including the file names they mention, because they describe
what those releases shipped. `scripts/check-upgrade.sh` lost its list of columns whose position drifts,
since every path that drifted started before 0.8.

## 1.1.12 (2026-10-09)

Two fixes. Neither changes any SQL, any behaviour, or any payload key. If you are installing fresh,
read nothing further and run the normal install. If you are **upgrading**, read the grant note below,
because two earlier versions quietly removed a privilege you had granted.

### `make install` works again

1.1.11 could not be installed by anyone following `INSTALL.md`, on any PostgreSQL version. Its
upgrade script was listed in the Makefile's `DATA` line twice, because the same edit was applied to
that line twice. GNU `install` refuses to install one file twice in one command and stops:

```
install: will not overwrite just-created '/usr/share/postgresql/18/extension/pg_lock_tree--1.1.10--1.1.11.sql' with './/pg_lock_tree--1.1.10--1.1.11.sql'
```

Nothing in this repository caught it. Every existing check asks whether a file is **present** and
none asked whether it appears more than once, and the containers the previous verification ran in
already had the files because they had been copied in by hand. It was found by running `make install`
in six fresh clones, which is the first thing a stranger does. Two checks now cover the class: no name
repeated in `DATA`, and every name in `DATA` has a file behind it. The first was confirmed by putting
the duplicate back and watching it fail.

### Upgrading no longer removes your grants

If you granted `EXECUTE` on `lock_tree_notify()` or `lock_tree_notify_resolved()` to a role, or
revoked it from `PUBLIC`, and you upgraded **through 1.1.11**, that privilege is now gone and both
functions are back to their defaults. Re-apply it:

```sql
REVOKE EXECUTE ON FUNCTION lock_tree_notify(text,integer,integer,interval) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION lock_tree_notify(text,integer,integer,interval) TO your_role;
```

**If you are on 1.1.10 or earlier, this does not affect you.** 1.1.12 adds a direct `1.1.10` to
`1.1.12` script, one hop rather than two, so PostgreSQL chooses it and 1.1.11's `DROP` never runs.
Check what you have:

```sql
SELECT extversion FROM pg_extension WHERE extname = 'pg_lock_tree';
```

**`lock_tree_archive_find()` is the same case from 1.1.9**, and is not fixable retroactively. That
release had to drop the function because removing its `samples` output column changes the return type,
which `CREATE OR REPLACE` refuses to do. If you granted anything on it and upgraded through 1.1.9,
re-apply it too.

The cause was one wrong assumption. 1.1.11 dropped and recreated both functions because a plpgsql
function was believed to have to be dropped to change its body. That is false; `CREATE OR REPLACE`
handles it and keeps existing privileges, since neither the signature nor the return type changed.
Measured on PostgreSQL 18:

```
before                  {postgres=X/postgres,alerter=X/postgres}
after DROP + CREATE     default
after CREATE OR REPLACE {postgres=X/postgres,alerter=X/postgres}
```

`scripts/check-upgrade.sh` could not have caught this. It compares an upgraded database against a
fresh install, and a fresh install never has a custom grant to compare against, so both sides agree.
That is a limit of comparing against fresh rather than a gap in the check.

`CREATE OR REPLACE` is not universal, and the two exceptions are recorded in the update script's
header, because they are what made 1.1.9 and 1.1.11 look alike from outside: it refuses when the
`RETURN` type changes, and it refuses when an input parameter is renamed.

### Also in this release

- Two lint checks: no name listed twice in `DATA`, and every name in `DATA` has a file on disk behind it.
- `1.1.11` to `1.1.12` is a no-op by design, and says so in its own header, including the instruction
  to re-apply grants.
- The `1.1.8` to `1.1.12` path still bypasses 1.1.9's faulty guard, so that check is unchanged.

## 1.1.11 (2026-10-09)

Three keys added to the NOTIFY payload: `tool`, `subject` and `sampled_at`. Nothing is removed,
renamed or re-valued, and no behaviour changes.

### Why, and why it is not more than this

This extension is one of three in the pg_incident_watch family: `pg_lock_tree` for what is stuck
now, `pg_bloat_cause` for what is slowing down, and `pg_limit_runway` for what will break next. The
umbrella promises that all three announce themselves in one payload format so a single listener can
route on it. Until now the only thing identifying which extension sent a message was the **channel
name**, which is fine until you run more than one of them and then a listener has to hard-code a
channel-to-tool mapping somewhere outside the payload. `tool` fixes that and costs one line.

`subject` and `sampled_at` complete the required set the shared contract defines. `subject` is the
one worth arguing for: it is the alert's identity, stable for as long as the incident lasts, and it is
what lets a consumer pair an escalation with its onset and a clearing with both. For a session root
it is the pid; for a prepared transaction it is the lock name, because a prepared transaction has no
session to name and the pid alone cannot tell two of them apart.

### The contract is a document, and it was written before the second tool has code

The contract lives in the umbrella repository rather than here, and it was written before
`pg_bloat_cause` or `pg_limit_runway` has a line of SQL. That is the whole point of writing it early:
neither tool has to invent a payload shape locally, and neither can drift from this one without a
test failing.

**Considered and declined: a shared extension providing the payload builder.** It would have been one
function taking five arguments and pasting them into `json_build_object`, in exchange for a hard
dependency on a fourth extension. That breaks the umbrella's own "install any one, or all three"
promise, adds a version to three tools' compatibility matrices, and buys nothing a listener can use,
because a listener parses JSON and never calls it. The thing worth sharing between the tools is a set
of conformance assertions, not a library. The seven added to `test/11_alert.sql` are those assertions
for this tool, and they read the function bodies rather than a hand-written replica, so a dropped key
cannot pass.

### What this extension still does not do

It sends **no `escalated` event**. The contract defines one and lets a tool omit it; this one omits
it, because it sends `alerting` for both an onset and an escalation. The escalation logic exists in
`lock_tree_alert`, which stores the value at the last notification, but nothing emits the
distinction. Sending it is a behaviour change and belongs in its own release, where it can be
tested against the deduplication rules rather than smuggled in beside an additive payload change.

### The upgrade

`lock_tree_notify()` and `lock_tree_notify_resolved()` are plpgsql bodies carrying the new keys, so
the update drops and recreates both rather than patching them. Each is lifted verbatim from
`pg_lock_tree--1.1.11.sql` so the two files cannot drift. A guard refuses the upgrade if anything
outside the extension depends on either function, and names what does. As always here, `DROP
FUNCTION` would refuse on its own and `ALTER EXTENSION UPDATE` rolls back whole; the guard exists to
give a better message, not to add safety.

## 1.1.10 (2026-10-08)

A soak release: one defect fix in an upgrade path, the text corrections that review of 1.1.9 found,
and nothing else. No function behaves differently. No payload changes: the `tool` key the
pg_incident_watch umbrella asks for waits for 1.2.0 and the shared contract it depends on.

### The 1.1.8 -> 1.1.9 dependents check was wrong, and 1.1.10 goes around it

1.1.9 drops and recreates `lock_tree_archive_find()` to remove `samples`, and checks first for objects
depending on it. Found by review and reproduced before fixing, three ways that check was wrong:

1. **A view outside the extension's schema passed silently.** It found the dependent view and then
   joined `pg_proc` on `proname = 'lock_tree_archive_find'` inside the *view's* schema, which matched
   nothing anywhere else.
2. **A view inside the extension's schema was reported by the wrong name**: the function's,
   `public.lock_tree_archive_find`, not the view's.
3. **Its comment claimed an aborted upgrade leaves the extension with a function missing.** It does
   not. `ALTER EXTENSION ... UPDATE` is one transaction and `DROP FUNCTION` without CASCADE refuses on
   its own, so the update rolled back whole: version still 1.1.8, function intact, `samples` still
   there. That is the real safety story, and it held in 1.1.9 too. The message was what was missing.

1.1.9 is a frozen tag, and a `1.1.9--1.1.10` step cannot fix a check that has already run. So 1.1.10
ships a **direct `pg_lock_tree--1.1.8--1.1.10.sql`**, which PostgreSQL takes because it is the
shortest path. Its check **refuses** with `2BP01`, the code the DROP itself would raise, names every
dependent view, materialized view and `BEGIN ATOMIC` function by its schema-qualified name, gives the
six-columns recovery, and says in so many words that a plpgsql or string-body SQL function calling
`lock_tree_archive_find()` records no dependency and must be checked by hand. Refuse rather than warn,
because warning was never available: the DROP that follows refuses on the same dependency, and the
only way past it is CASCADE, which would delete the operator's views.

**An explicit `ALTER EXTENSION pg_lock_tree UPDATE TO '1.1.9'` still runs the old check.** It is
still safe, with PostgreSQL's generic error. Update from 1.1.8 to 1.1.10, which a plain `UPDATE`
does. [INSTALL.md](INSTALL.md) says so.

`scripts/check-upgrade.sh` now proves each part: that `pg_extension_update_paths()` reports
`1.1.8--1.1.10` as the path from 1.1.8; that a view in another schema, and one in the extension's
schema, each refuse the update, are named, get the recovery text, and leave the database at 1.1.8
with the seven-column function intact; and that an explicit `UPDATE TO '1.1.9'` still refuses with
the old message, so an edit to the frozen script would be noticed. Shown to fail: with the new check's
`RAISE` disabled in an installed copy, both view cases report FAIL; restored, both pass.

### Two figures 1.1.9 shipped were not measurements of what they described

**"At full coverage the index costs about 2.5 times an unbounded scan"** was in 1.1.9's
`COMMENT ON FUNCTION lock_tree_archive_find`, and "the index is a small penalty" in its release-file
comments and in the entries below. It came from reading a 60-day single-backend bitmap scan (820 ms)
against an unbounded two-worker parallel sequential scan (319 ms), which differ in parallelism rather
than in the index. Measured for 1.1.10 with only the plan changed: 1,209,600 archived rows aged 7 to
14 days in `sampled_at` order, `pg_stats` correlation 1.0, PostgreSQL 18, 128 MB shared buffers, best
of three, `count(*)` and `count(DISTINCT sampled_at)` over the window:

| window | rows read | planner (bitmap) | forced seq scan | forced seq, no parallel |
|---|---|---|---|---|
| 8 days | 172,760 | 71 ms | 164 ms | 296 ms |
| 10 days | 518,340 | 249 ms | 389 ms | 399 ms |
| 11 days | 691,140 | 346 ms | 450 ms | 456 ms |
| 13 days | 1,036,700 | 495 ms | 526 ms | 531 ms |
| none | 1,209,600 | no bound: seq scan, 353 to 381 ms | | |

The bitmap scan wins at every coverage measured. An independent run on a fixture of the same size
reported correlation 0.9998619 and the same ordering at every coverage including 100%; that run is
recorded as reported, not repeated here. **"A bound usually saves a factor of two to four"**, in the
guard's error, does not survive either: `lock_tree_archive_find()` itself took 467 ms, 1.42 s, 1.88 s,
2.25 s and 2.63 s on those windows, four to seven times the scan, because the per-sample aggregation is
the expensive part. The saving follows the rows a window excludes and no single factor describes it.
The comment and the error now say that, and test/24 asserts the new error text.

### Also corrected

- **`docs/reference.md` lost its first 31 lines in 1.1.9**: the heading, the introduction, the
  monitoring-roles note, the table header and fifteen object rows from `lock_tree` to
  `lock_tree_history_archive`. Restored from 1.1.8, where they were last correct.
- **`lock_tree_history_size()`'s 6.3 s at a year, re-measured with its row count**, since 1.1.8 showed
  a timing without one can be a timing of nothing: 7.10, 6.67 and 6.71 s on a rebuilt 63,072,020-row,
  3,153,601-sample, 14 GB fixture, all pages all-visible, PostgreSQL 18. The figure stands.
- **`scripts/check-schema.sh` still described the two-pass strip** that 1.1.9 replaced. It now
  describes the single alternating pass, and notes what that pass does not handle: a dollar-quoted
  string nested inside a body, and `/* */` comments. Neither occurs in a shipped body (a `/*` or `$`
  inside an ordinary literal, as in `lock_tree_redact()`, is consumed by the string branch first).
- **test/24 still said VOLATILE is load-bearing** in the comment above the assertion that pins it.
  Corrected to what 1.1.9 established: position, not volatility, is what makes the guard unskippable.

## 1.1.9 (2026-10-08)

Four defect fixes, all found by review of 1.1.8 rather than by a failing test, and all recorded
rather than edited into the frozen 1.1.8 entry above. Two of the four had reached a place a caller
relies on: an error message and the reference table.

### What changed

1. **`samples` is gone from `lock_tree_archive_find()`.** It was `1::bigint`, because the result is
   already one row per sample instant, so it had one distinct value across 100,000 rows. A column
   that cannot vary is a column every caller has to wonder about. This is the only breaking change,
   and it is why the upgrade drops and recreates the function.
2. **`waiting_like` escapes `%` and `_`, so it is a substring and not a pattern.** On 1.1.8 it went
   straight into `ILIKE`. Measured on the 5,184,000-row fixture, `waiting_like => 't_'` returned
   2,708,221 samples across four different tags, and `'t%'` returned every sample in the window, where
   no relation was named `t_` at all. Both now return nothing, and a real tag still matches. Corrected
   as a fix rather than preserved as a documented pattern behaviour, because a search that silently
   returns rows the caller did not ask for is a wrong answer.
3. **The `since` guard no longer claims to bound anything it cannot measure.** It refuses NULL and
   says what a wide window costs. It does not cap `since`.
4. **Every timing in 1.1.8 was measured on windows containing no rows.** Corrected throughout, with
   row counts beside every figure.

### A guard cannot be enforced from a SQL body, and three attempts at it failed

`lock_tree_archive_find()` requires a `since` window. Three ways of enforcing that from a `LANGUAGE
sql` body all failed while looking correct:

1. **A guard function joined into the query, marked STABLE.** The planner inlines a STABLE function
   whose result feeds nothing but a filter and drops it. `EXPLAIN` showed a plan with no call to it.
2. **The same guard marked VOLATILE.** The call appeared in the plan and still did not fire, because it
   sat below the function's own `LIMIT` and a query returning no rows never reaches the node beneath
   it.
3. **The guard as a scalar subquery in the outer list.** Recorded in 1.1.8 as "still elided", which
   was never tested and is false: `select count(*) from (select lock_tree_archive_since_guard(NULL)
   as ok limit 1) t` raises. Dropped rather than restated.

The working shape is `LANGUAGE plpgsql` with the check as the first statement. **VOLATILE is kept but
1.1.8's reason for it was wrong**: it was called load-bearing, and while volatility was necessary for
the SQL-body shape that failed, it is irrelevant to the plpgsql `PERFORM` that shipped. A STABLE guard
called from a STABLE plpgsql `PERFORM` fires perfectly. What makes the check reliable is being the
first statement, and `test/24_archive_find.sql` now asserts that order rather than the volatility.

## 1.1.8 (2026-10-08)

The read side of the cold tier. `lock_tree_archive_find()` searches `lock_tree_history_archive` and
is the first shipped function to read it: 1.1.6 shipped that table write-only. One new function, one
to support it, and nothing existing is replaced or dropped.

Records the measurements behind the decisions, so the next person does not rediscover them: what an
archive-side read costs and must be bounded, that a recurrence report cannot be a sample count, and
that the unqualified-call check had been blind since it was written.

Also adds a defect fix to `scripts/check-schema.sh` and `test/22_schema_install.sql`, and
`lock_tree_archive_find()` is the first function to touch a locked-down area (private schema
installs), which is what exposed it.

### The archive read: bounded by the BRIN, and the bound is required

**This section was wrong in 1.1.8 and is corrected here.** The table below is what 1.1.8 recorded:

| query | time | plan |
|---|---|---|
| `count(distinct sampled_at)`, 1-day window | 1.6 ms | Bitmap Heap Scan on the BRIN |
| same, 7-day window | 1.5 ms | Bitmap Heap Scan on the BRIN |
| same, 14-day window | 1.4 ms | Bitmap Heap Scan on the BRIN |
| same, no window | **did not finish in 10 minutes** | Parallel Seq Scan plus HashAggregate |

Two claims in it were false, and both were load-bearing. **The three fast windows were empty.** The
fixture was built as `now()` minus an offset and then `CALL lock_tree_archive(interval '28 days')`
moved every row already older than 28 days into the archive, so a "7-day window" matched **zero rows**:
the BRIN pruned every range and the query returned nothing in about a millisecond. That was recorded as
the cost of reading the archive. **And the unbounded case does not hang.** It finishes in 319 ms. The
10 minutes was an autovacuum of a freshly-archived 1.3 GB table competing for a 128 MB buffer pool,
and the contention was recorded as the query's cost.

Re-measured on a fixture with an **explicit age distribution**, 5,184,000 rows spread from 7 to 67 days
at 664 MB, PostgreSQL 18. The rows-read column is `count(*)` over the same window, so a figure cannot
be read as the cost of reading nothing:

| window | rows read | time | plan |
|---|---|---|---|
| 7 days | **0** | 1.5 ms | Bitmap Heap Scan, every range pruned |
| 14 days | 604,523 | 133.7 ms | Bitmap Heap Scan |
| 20 days | 1,122,915 | 240.6 ms | Bitmap Heap Scan |
| 30 days | 1,986,923 | 386.1 ms | Bitmap Heap Scan |
| 40 days | 2,850,915 | 473.9 ms | Bitmap Heap Scan |
| 60 days | 4,578,922 | 820.3 ms | Bitmap Heap Scan |
| no window | 5,184,000 | 319.1 ms | Parallel Seq Scan |

The bounded cases are **not** flat, and 1.1.8's flat 1.6/1.5/1.4 ms were three empty windows rather
than a plane the BRIN produced. And the honest version of the design's justification is narrower than
the one that shipped: when the window prunes, the BRIN wins and cost is roughly linear in rows read;
when it does not prune, the index is a small **penalty**, since a 60-day bitmap scan at 820 ms is
slower than an unbounded parallel sequential scan at 319 ms over the same table. A bound is worth
having because it usually makes a search 2 to 4 times faster, not because the alternative hangs.

`since` is therefore required (a NULL cannot become an index bound) and is **not** a performance
bound. A window of `interval '10 years'` is accepted and reads all of it, measured at 13.2 seconds on
the fixture above. The guard refuses NULL and says what a wide window costs; it does not cap, because
the archive's span changes as rows are archived and computing it would cost the scan the check exists
to avoid.

### A guard cannot be enforced from a SQL body, and three attempts at it failed

`lock_tree_archive_find()` requires a `since` window. Enforcing that in a `LANGUAGE sql` function is
not possible, and the ways of trying all failed in ways worth recording, because each looked correct:

1. **A guard function joined into the query, marked STABLE.** The planner inlines a STABLE function
   whose result feeds nothing but a filter and drops it. `EXPLAIN` showed a plan with no call to it.
2. **The same guard marked VOLATILE.** The call appeared in the plan and still did not fire, because
   it sat below the function's own `LIMIT` and a query returning no rows never reaches the node
   beneath it. The plan showed the call present and unreachable.
3. **`archive_find` itself as a scalar subquery.** Under a LIMIT it is still elided.

The working shape is `LANGUAGE plpgsql` with the check as the first statement, before the query is
assembled, so no plan shape can avoid it. The `LANGUAGE plpgsql` is forced by this, not preferred,
and the comment in the release file says so.

This is the third time in two releases that a check which cannot report its own failure has been the
hardest thing to get right, and the pattern is consistent: a verification step that can be skipped is
worse than none, because it reports success.

### A recurrence report is not a sample count

The question asked was whether archive tooling should support "has this happened before, and is it
getting worse", on the reasoning that a review instance is where it would run and speed does not
matter there. The answer on speed is yes and it is cheap: 271 ms to count **every** incident in a
216,072-row archive, and 1.9 ms for a bounded search on six times that.

The answer on shape is the interesting one, and it is a negative result. A fixture with 12
distinguishable incidents, each 20 minutes long, was queried the obvious way, counting samples per
lock tag:

```
tag           bursts   worst_wait
incident_01      900   00:01:40
incident_02      900   00:01:40
...
```

**900 is not 900 recurrences.** It is one incident, sampled 900 times. Every tag gave the same
figure, because the fixture is uniform, and a report that says "900 recurrences" when the truth is
"1 incident, 12 times over" is worse than no report, because it is confidently wrong.

Segmenting on the same data, which is what `lock_tree_incidents()` already does and what a
`PARTITION BY` over `lag()` on a 5-minute gap gives:

```
tag           incidents   samples
incident_01         1       900
```

1 against 900, and 1 is the truth.

**So the fingerprint discussion was the wrong question, and the data says so.** The candidates were
`waiting_for`, `waiting_for + application_name` and `query_id`. Measured cardinality over 338,688
samples: `waiting_for` 12 distinct, `waiting_for + application_name` 20, and `query_id` 2 distinct
with NULL on 6,435,072 of 6,773,760 rows. But the cardinalities are a property of the fixture, not
of the schema, and the first fixture built for this had 12 tags where every sample contained every
tag, so every fingerprint gave the same answer. **A fingerprint cannot be chosen from a fixture**,
because a fixture you design will confirm whatever you expected. What decides it is the *incident*
segmentation, which is why the report has to be built on the gap logic `lock_tree_incidents()` already
implements rather than on a group-by.

### What the recurrence report should be, given that

Not a new fingerprint but the existing incident segmentation applied to the archive and grouped by
whatever the caller names. The shape is: segment the archive into incidents per fingerprint, then
report count, worst wait and total session-samples per fingerprint, newest first. That is
`lock_tree_archive_find()` plus the `lag()` window it does not currently do, which is a small
addition rather than a new idea.

`query_id` cannot be the fingerprint and should not be offered as one: NULL on every waiter row,
2 distinct values on a realistic archive, so it identifies a statement only on root rows and a
recurrence is made of waiter rows.

### The unqualified-call check had been blind since it was written, and a planted defect proved it

**Fixed again in 1.1.9, because the 1.1.8 fix was also wrong.** Two passes cannot do this
job, in either order. Strings first, then comments, is what 1.1.8 shipped, and it pairs an apostrophe
in one comment with an apostrophe in a *later* comment, deleting every real code character between
them. Measured against the true code of the shipped bodies:

| function | real code | what 1.1.8 read | lost |
|---|---|---|---|
| `lock_tree_sampling_advice` | 770 | 93 | **677, 88%** |
| `lock_tree_history_size` | 914 | 248 | 666, 73% |
| `lock_tree_duration` | 2267 | 1199 | 1068, 47% |
| `lock_tree_notify` | 3422 | 1493 | 1929, 56% |

And the 1.1.8 planted defect was planted in `lock_tree_archive_find()`, which has **zero**
apostrophes, so the strip happened to work on it. The same defect planted in `lock_tree_notify()`
(57 apostrophes) is **missed** by the 1.1.8 expression and **caught** by the one below.

The replacement is a single left-to-right pass whose pattern alternates between the two constructs,
so a scanner never has to decide which one comes first:

```sql
regexp_replace(prosrc, '''[^'']*''|--[^\n]*', ' ', 'g')
```

One pass loses **zero** real code characters on every shipped body, still ignores a name inside a
genuine string literal, and is shorter than the two passes it replaces.


Not part of 1.1.8's feature work, found while adding to it, and it changes what the previous
release's verification actually established.

`scripts/check-schema.sh` and `test/22_schema_install.sql` both assert that no function in the
extension schema calls a sibling without qualifying it, which is what breaks a private-schema
install while working everywhere else. Both strip `--` comments before matching. The strip was:

```sql
regexp_replace(pg_get_functiondef(p.oid), '--.*$', '', 'g')
```

In PostgreSQL ARE a bare dot **does** match a newline, and `$` then anchors at end of *string*, not
end of line. So the strip removed everything from the first `--` in a body to the end of that body.
Measured on a real install of 1.1.8:

| function | body | what survived the strip |
|---|---|---|
| `lock_tree_duration()` | 7391 chars | **1 char** |
| `lock_tree_archive_find()` | 4035 chars | **9 chars** |
| `lock_tree_incidents()` | 3593 chars | **3 chars** |
| `lock_tree_actions()` | 2332 chars | 289 chars |

The assertion was being applied to a handful of characters of preamble, so it could not fail. It had
reported every function clean since it was written, which is exactly the failure mode this project
keeps meeting: a check that cannot report its own blindness reads as a check that passes.

The fix is the `n` flag, and the three bodies above now survive at 1626, 1649 and 1521 characters.

**The second defect only appeared because the first was fixed.** With real bodies being scanned, the
guard's exception message `lock_tree_archive_find() needs a since window` matched as a bare call. A
message that names a sibling is prose. Stripping string literals fixes it, and the class has to be
anchored between quotes: `[^']*` on its own also matches the empty string at every position, and an
anchored version that did that deleted the whole body again. Found by planting a bare
`PERFORM lock_tree_archive_since_guard(since)` and watching the check stay silent.

Both checks were then re-verified against that planted defect in the private schema and in the
public one, and both fire:

```
FAIL  1 unqualified sibling calls in lt_check
        lock_tree_archive_find

test/22: Failed tests 8-9, naming lock_tree_archive_find(1)
```

and both are clean once the file is restored. That is the whole claim: not that the corrected
expression is right, but that a known defect in it is now caught.

### What is not answered

Whether to ship this at all is a decision, not a measurement. The case for it is that the archive is
currently write-only except for one search function, and the case against is that it is a reporting
feature on a diagnostic tool and the extension has no reporting features. The honest position is
that item 5 is not blocked by anything technical: the segmentation is measured at 271 ms, the
fingerprint question is answered by the data above, and what remains is whether a Friday 21:00 job is
a use case this project wants to own.


## 1.1.7 (2026-10-08)

Two gaps 1.1.6 left open, one of them a function's output. No existing result changes and no object is
dropped.

### `lock_tree_history_size()` can see the archive

It could not, which is a number an operator sizing a disk needs and 1.1.6 made it wrong. 1.1.6 shipped
`lock_tree_history_archive` and this function still reported only `lock_tree_history`, so it
understated on-disk history by however much had been moved out.

**One column, appended: `archive_bytes`.** The eight columns it already returned keep their names,
order, types, meaning and values, so no existing caller breaks. A caller doing `SELECT *` gets one
more column, which is the single visible consequence of the release.

**Why one and not four.** An archive row count, its oldest row and its newest row were all drafted and
all removed, because each needs a full sequential scan. Measured on a 707 MB archive holding
12,300,000 rows: `count(*)`, `min` and `max` together took **495 ms**, and the function with them took
**1189 ms**. `pg_total_relation_size` is a catalog read, **0.9 to 1.1 ms** at the same size, and the
function with only `archive_bytes` takes **3 to 5 ms**. That distinction matters because the one flaw
this function already has is that its cost follows retention: `count(DISTINCT sampled_at)` over the
history is 5.0 of the 6.3 seconds it costs at a year. A second scan of a second, larger table would
have made the flaw considerably worse for figures nobody needs it to give. An operator wants the
bytes; a row count in a BRIN-indexed table is a `SELECT count(*)` away.

**`archive_bytes` is reported separately, not folded into `total_bytes`.** That column is part of a
rate projection built on the observed sample interval of one table, and a second table with its own
interval and extent does not belong in that arithmetic. Add the two yourself: `total_bytes +
archive_bytes`.

**The upgrade drops and recreates the function rather than replacing it, and that is forced.** Adding
an OUT parameter changes the row type, which `CREATE OR REPLACE` refuses:

```
ERROR:  cannot change return type of existing function
DETAIL:  Row type defined by OUT parameters is different.
HINT:  Use DROP FUNCTION lock_tree_history_size() first.
```

So a `RETURNS TABLE` function cannot gain a column in place, and this is the constraint every
extension meets when it grows a function's output. The drop was checked rather than assumed: nothing
depends on this function, it is not in a view, default, constraint or trigger, and it is
`SECURITY INVOKER`, so no privilege is lost with the object. What is lost and not restored is any
`GRANT EXECUTE` an operator had given, which matches how this project treats privileges on upgrade,
and the recommended monitoring grants do not include it.

### `scripts/check-install.sh` no longer reports a healthy install as complete

It listed twenty objects while 1.1.4, 1.1.5 and 1.1.6 all added more, so it checked for neither
`lock_tree_duration`, `lock_tree_replay`, `lock_tree_replay_samples`, `lock_tree_deadlocks`,
`lock_tree_deadlock_participants`, `lock_tree_history_size`, `lock_tree_notify_resolved`,
`lock_tree_duration_by_application`, `lock_tree_replay_text`, the `lock_tree_deadlock` table nor the
`lock_tree_history_archive` table.

The list is still written out, because it is the readable inventory, but the check no longer trusts
it: it now derives the extension's objects from `pg_depend` and **fails on anything the extension
owns that the list does not name**. Verified by running the query with `lock_tree_history_archive`
removed from the exclusion, where it reports it by name. A probe table in the schema is not a valid
test of this and testing with one proves nothing, since `pg_depend` lists only members.

The first version of the new check excluded anything matching `lock_tree%`, which defeated it
completely: a newly added object called `lock_tree_anything` would match the pattern, be exempted and
pass. The exclusions are explicit lists now, and a comment says why.

### Verified

The canary fired on the v1.1.7 tag, successful in 24s, its second release tag in a row.

473 tests on each of PG 14 through 19beta4, up from 466, through both install paths: `CREATE
EXTENSION` and the direct load with `check_function_bodies` off that CI uses. All 26 upgrade paths to
1.1.7 match a fresh install, with the function body and its comment lifted verbatim from the release
file so the two cannot drift. The four new assertions fail against 1.1.6, which is the check that they
are testing the change rather than the shape of the test.

## 1.1.6 (2026-10-08)

A cold tier, and one function. `lock_tree_history_archive` is a second table with the same columns as
`lock_tree_history`, indexed by BRIN on `sampled_at` and by nothing else, and `lock_tree_archive()`
moves history into it in committed batches. **Nothing existing is replaced and no shipped read
function changes**, so no result any existing function returns can differ.

### Why the read functions were left alone

The obvious design is to teach `lock_tree_incidents()`, `lock_tree_duration()` and the rest to read
hot and archive together. It was measured and rejected, twice over, and both findings are worth
stating because both were expected to go the other way.

**It is 9.6 times slower.** With the archive as a `UNION ALL` on the inner side of the root-to-waiter
join, the planner stops choosing the index probe and switches from a `Nested Loop Semi Join` to a
`HashAggregate` over a sequential scan of both tables: 96 ms against **924 ms** on the same data,
reading 1,149,120 of 1,209,600 available rows to answer a question the hot table answers by probing.
That is the same failure that sank monthly partitioning, recorded in the roadmap, and it arrives
again in a different shape.

**An empty archive still costs 50%.** 50 ms to 75 ms on a plain count with nothing archived at all, so
installations that never archive would pay, permanently, for a feature they do not use.

It also could not be done as a view. The sampler `INSERT`s into the history table on every run, and
PostgreSQL refuses with `cannot insert into view` for any view containing `UNION`, so a
boundary-spanning read would have to be inlined into every read function body. Dedicated archive
objects are the only shape that works.

### `lock_tree_archive()` re-redacts on the way across

`lock_tree_sample()` applies `lock_tree_redact()` on the way **in**, under whatever
`lock_tree.history_query` said at the time. So a row sampled while that was `full` carries a verbatim
query, and copying it into a table you intend to keep for a year would preserve that indefinitely. A
physical backup, a filesystem snapshot or a streaming replica copies the archive whatever `pg_dump`
policy says, and the extension has no control over that.

So the move re-applies the function as rows cross. It is `IMMUTABLE`, so it costs one call per row on
what measures 1.8 seconds for a week, and it makes the archive **strictly safer than its source**: a
row archived under a laxer policy than you run today stops being a liability. Verified end to end,
`ALTER ROLE app LOGIN PASSWORD 'sekrit'` arriving in the archive as
`ALTER ROLE app LOGIN PASSWORD '<redacted>'` with the hot copy untouched, and a `NULL` query staying
`NULL` rather than becoming an empty string.

### A bug the design was chosen to prevent, and what it actually does

The batch loop takes one set of row identities and uses it for both the copy and the delete. The
obvious version takes two independent `LIMIT batch_size` batches, and it was built and timed before
it was replaced. **It writes duplicates and then never terminates.** On the 62-row test fixture with
`batch_size` 7 against 20-row ties it wrote 34 rows into the archive from 21 eligible, thirteen of
them duplicates, and then looped forever, killed after 179 seconds, because the rows it had just
copied were still in the source for the next delete to select, so the eligible count never fell.

That is recorded because the failure mode was expected to be data loss and turned out to be a
non-terminating loop that manufactures duplicates while it spins. Either way it is silent, which is
the property that makes it worth a test. `test/23_archive.sql` asserts the row count across both
tables, and its fixture is built so every batch boundary lands inside a tie so the bug fires on the
first pass.

### What this does not do, stated plainly

**It does not free disk.** The hot table keeps its file's high-water mark, as it does after any
`DELETE`. What a fixed cadence changes is that the high-water mark stops being a problem: a table
pruned on a cycle never exceeds its window plus one cycle, so the file never grows past that and no
`TRUNCATE` or `ACCESS EXCLUSIVE` rewrite is ever needed.

**Nothing shipped reads the archive.** A `since` window silently stops at the hot boundary rather
than erroring, so `lock_tree_incidents(since => interval '90 days')` against a 30-day hot window
returns 30 days. That is the limitation to know about, it is asserted in the tests rather than left
to be discovered when a quarterly report comes back short, and closing it is the open question this
release deliberately leaves.

The archive is not registered for `pg_dump`, on the same reasoning as the other three tables, which
is now four.

### Documentation, from a year of history measured rather than projected

No code changes to the extension. The 365-day fixture this project had only ever projected was built
and run, and several things the documentation asserted turned out to be wrong. All of it is now
measured, and the prose tells you the number rather than the shape of the worry.

**The 365-day projection was pessimistic, and `by_application()` no longer follows retention at
all.** `docs/history.md` carried a table predicting 30.3 s for `by_application()` at a year, against
2.3 s at a week, extrapolating a 1.1.2 trend. Measured on 63,072,020 rows and 3,153,601 samples it is
**1.9 s**, so the year is cheaper to read than the week was. `duration()` measured 2.1 s against a
predicted 2.2 s, and `incidents()` over the whole year 89.0 s against a predicted 110.5 s. The
projection had been made before 1.1.5 removed the cause, so it kept predicting the old shape; the
general lesson, now written into the page, is that a per-retention figure measured before a fix that
changes per-retention behaviour will mispredict indefinitely.

**Keeping a year was never in tension with alerting, and that is now measured rather than asserted.**
`lock_tree_notify()` reads `lock_tree_wide()` and `lock_tree_alert` and never reads the history
table at all, which is a property of the shape rather than the size. On 63M rows it takes 6 to 24 ms,
the same as on an empty table.

**`lock_tree_history_size()` is the one function whose cost follows retention**, at 6.3 s on the
fixture, 5.0 s of it `count(DISTINCT sampled_at)`. Recorded as open rather than fixed, because the
same function reports the file's high-water mark and so cannot tell you the disk is wasted, which is
the more useful thing it ought to say.

**Archiving old history into a second table costs five minutes, doubles peak disk, and gives no disk
back.** New section in `docs/history.md`, because this is the plan people form and it is worth having
the numbers for. Copying 61,862,400 rows into a table in the same database took **298 s** and roughly
doubled peak disk while it ran. The hot table then still measured 9740 MB, because deleting rows does
not move the high-water mark and a plain `VACUUM` does not either. `VACUUM FULL` on the same table
held `ACCESS EXCLUSIVE` for **260 s** and reclaimed 26 MB, because 62.9M live rows need that space.

**Partitioning's rejection is now re-checked against a real year, and it holds.** The case for it is
weaker, not stronger, since the read side it would penalise by a measured 38% to 203% is two seconds
long. And **BRIN is confirmed as the right index for an archive table, should you build one**:
`corr(sampled_at, block) = 1.000000`, and BRIN on `sampled_at` is 1336 kB against 475 MB for the
b-tree on the same 63M rows while still serving a 30-day range.

The roadmap's open question of how large a history is too large is answered: there is no threshold,
because reads cost what you ask for rather than what you keep, and the binding constraint is a disk
budget rather than a cliff.

**Archiving on a cadence costs about two seconds a week, which dissolves the high-water-mark
problem rather than paying it.** The 298 s figure recorded above is what moving the whole year in one
statement costs, and treating it as the number to plan against is the mistake. Measured, a week's
worth of rows at the fixture's rate, 1,209,600 rows into a table carrying only a BRIN index, takes
**1.8 s** with a peak disk penalty of one week rather than the whole archive.

That matters because the high-water-mark trap was documented here as an unavoidable tax on any table
that has held a lot of data, and that framing was wrong. The trap is not holding a lot of data, it
is **growing a retention and then shrinking it**: the file was sized for the peak and the space is
reusable but never returned. A table pruned on a fixed cycle never gets there. It grows to its window
plus one cycle and is pruned back, so the high-water mark **is** the steady state and the file never
exceeds it. No `TRUNCATE`, because the table is never emptied, and no `VACUUM FULL` under
`ACCESS EXCLUSIVE`.

For a year with 30 days hot and a weekly archive, production-shaped query text: the hot table goes
from 28.1 GB to **2.8 GB**, ten times smaller, which is the part that matters on a busy server. Total
disk is a wash, 30.9 GB against 28.1 GB, because the archive carries only a BRIN index and so pays
almost none of the per-row index overhead, 124 MB against 170 MB on the same 1,209,600 rows. So the
benefit is a smaller hot set, not a smaller bill.

What a cadence does **not** fix is that the shipped read functions read `lock_tree_history` and
nothing else, so archived rows are invisible to them and a `since` window silently truncates to what
is still hot. That is the remaining cost, and it is an API question rather than a tuning one.

**The visibility-map hypothesis is refuted, not merely unproven.** The roadmap carried it as the
leading remaining candidate for why the read cost might follow retention: at 63 million rows and
14 GB of constant appends, autovacuum was expected to fall behind, pages would stop being marked
all-visible and index-only scans would degrade into random heap fetches. The fixture reported
`all-visible pages 1246773 of 1246773` and `Heap Fetches: 0`, so autovacuum had kept up completely
and the degradation was not there. Recorded as a refutation rather than deleted, because the
hypothesis was reasonable and the reason it fails is the useful part: it was a property of a
predicted write rate, not of retention.

**A 20-line block of the roadmap was duplicated**, appearing at lines 51 and 209 with identical
text, predating any of this work. Every line of the second copy had an equivalent elsewhere in the
file, verified by comparison rather than by eye, so the duplicate was removed and the surviving copy
updated instead. Found while checking for claims that contradicted the new measurements, which is
not a reason one would normally run a duplicate check, and it had survived CI because nothing
looks for it.

### CI, tooling

**The prove-the-scan-can-fail job can now actually run, and has.** It was gated on
`workflow_dispatch` with an opt-in `prove` input, and `on: push` was branches-only, so the job had no
reachable trigger and had never once run. A canary nobody has seen pass is not a canary. It now
also runs on release tags, which is the right cadence: releases are rare and deliberate, and a
release is exactly when you want to know the scanner is live.

Verified three ways. Both steps were run by hand inside `node:20-bookworm`, the image `docker`
resolves to: `venv --without-pip` plus get-pip.py works there despite there being no pip, and the
planted key is reported once as AWS Access Key on `canary_secret.txt` line 1 while a real scan of
the checkout is still 0 findings. Then the job itself was made to run, on a throwaway tag pushed
for the purpose and deleted straight afterwards: **successful in 21s**.

**The eight install-path checks now run in CI.** `scripts/check-*.sh` (six), `scenarios/run.sh` and
`demo.sql` all gate on a `pg_extension` row, and the pgTAP matrix loads the release SQL directly
instead, so they had never run. The recorded blocker was wrong: the service container was thought to
hold an older baked copy of the extension, but the image contains no `pg_lock_tree` files at all.

A job that started its own Postgres with the checkout mounted worked perfectly by hand and failed
in 9 seconds in CI, because a job container has no `docker` binary. What works is a dedicated job
image built by the internal image pipeline (a dated PostgreSQL runner image) carrying PostgreSQL 18, pg_cron,
pgTAP and the toolchain, with a dedicated runner label pointing at it and `docker` untouched.
The job needs no apt, no docker and no socket: `pg-start`, `make install`, `CREATE EXTENSION`.

All eight pass in CI on PostgreSQL 18, in about 1m50s. See `docs/roadmap.md` for the four bugs
found on the way, all of which a green run would have hidden.

### Two things the 1.1.6 release taught, recorded rather than edited into a frozen release

**A test assertion in 1.1.6 was wrong and CI caught it.** `test/23_archive.sql` compared
`pg_extension.extconfig` to the string `EMPTY`; on a clean install it is `NULL`, so the assertion
failed on every version. It passed locally only because the database it was written against had been
set up by an earlier `CREATE EXTENSION`, and the two install paths were never checked against each
other. The deeper fault is that the assertion returned `NULL` rather than false, which pgTAP reports
as "test result was NULL": not a failure a reader can diagnose from the test's own name. Fixed in
`715046b` and verified on all six versions through both install paths, 464 tests each.

**The prove-the-scan-can-fail canary has now fired on a real release tag**, successful in 20s, rather
than on the throwaway probe tag that proved the trigger worked. That is the case the trigger was
opened for, and it is worth recording separately from the release because the release itself is
already tagged and must not be rewritten to mention it.

### What else 1.1.6 broke, found by auditing rather than by tripping over it

The four gaps above were found by looking for them after the fact. This is the systematic pass, and it
went looking at every place the repo enumerates extension objects, counts them, or assumes a fixed
set. Six more things, of which one is a real defect and one is a near-miss that a test now rules out.

**A real defect: `scripts/bench-history.sh` builds a fixture and does not clear the archive.** It
`TRUNCATE`s `lock_tree_history` to build a known fixture, and it does not touch
`lock_tree_history_archive`. Nothing reads the archive, so no timing is wrong today. But the script's
own contract is that it leaves a table matching a fixture it describes, and a future function that
reads both would then be benchmarked against a table full of rows from the last run, with nothing in
the output saying so. `demo.sql` has the same shape, truncating the history in two places.

**The archive has no 1.0.1-equivalent scrub, and that is a decision rather than an oversight.**
`pg_lock_tree--1.0.0--1.0.1.sql` contains a one-off `UPDATE` that re-redacts rows written before
1.0.0, because until that release the history stored whatever query text it was given and a password
sat in it until pruning removed it. The archive has no equivalent. It does not need one on the paths
that exist: the only supported way to fill it is `lock_tree_archive()`, which redacts on the way
across. A direct `INSERT` into the archive bypasses redaction exactly as a direct `INSERT` into the
history does, and that is the same exposure the history has always had, not a new one. Worth writing
down rather than leaving to be rediscovered by someone who finds a credential in the archive and looks
for the scrub that 1.0.1 has for the history.

**`scripts/check-install.sh` omits every object added since 0.16.** Already recorded above, and this pass
confirms the extent: `lock_tree_duration`, `lock_tree_replay`, `lock_tree_replay_samples`,
`lock_tree_deadlocks`, `lock_tree_deadlock_participants`, `lock_tree_history_size` and now the
archive are all absent from its list of twenty. It reports a healthy install as complete.

**`test/23_archive.sql` had a weaker `pg_dump` check than the one already in the repo.** It compared
`extconfig` to a rendering of itself. `test/02_permissions.sql` already makes the stronger argument
by unnesting `extconfig` and resolving each oid, which catches a registration of any of our tables
rather than only the one named. The archive now uses the same shape, verified by planting a real
`pg_extension_config_dump()` registration in a scratch extension version and confirming the assertion
fails with `have: 1, want: 0`. A check that has never been shown to fail is a check that has not been
shown to work.

**Things that turned out to be fine, checked rather than assumed.** `DROP EXTENSION pg_lock_tree`
removes the archive and its rows, verified with a row in it. `scripts/check-upgrade.sh` compares full index
definitions via `pg_get_indexdef`, so the BRIN and its `pages_per_range = 32` are covered on all 25
paths, not merely its existence. The archive's presence does not change any shipped function's plan
or cost, since nothing reads it. And the 1.0.1 scrub is absent from the 1.1.6 release file by design:
a fresh install creates an empty history, so there is nothing to scrub, and the scrub exists only for
databases upgrading from 1.0.0 or earlier.

### A multi-host archive, considered and not planned: the table cannot tell you which host a row came from

Asked directly, and the answer is that this is a schema question rather than a query one, which is why
it is answered here rather than deferred.

**`lock_tree_history` has no host identity.** Its columns are `sampled_at`, `root_pid`, `depth`,
`pid`, `state`, `waiting_for`, `wait_age`, `application_name`, `query`, `root_object` and
`query_id`. Nothing in that identifies a server, and there is nowhere to put it without changing the
shape of every function that reads the table. So an archive holding several hosts' rows cannot answer
"which host was this on", and worse, `pid` is only unique **within** a server: measured on a
1,209,600-row fixture, 1,209,600 distinct pids, and on a second host those same pids mean entirely
different sessions. A multi-host archive would silently attribute one host's blocked session to
another's, which for a diagnostic tool is worse than having no archive.

**`sampled_at` does not separate hosts either.** It is a `timestamptz`, and hosts sampling on a
shared cron land on the same grid: measured 60,481 distinct samples for 1,209,600 rows, which is
exactly 20 sessions per sample. Two hosts on the same schedule produce two sets of rows with identical
timestamps and no way to tell them apart, so "everything in the last 7 days" across two hosts cannot
be split into per-host figures.

**So the realistic shape is one archive per host, or a `source` column added, and both are bigger
than a read function.** A `source` column is the honest fix and it is not additive: it is
distinguishable, yes, but every archive read function, the move, and the BRIN's usefulness all have
to be re-derived around it, and rows moved before the column existed have no value for it. Per-host
archives avoid the schema change entirely and are what the tooling should assume, at the cost of no
cross-host query without a `UNION ALL` the caller writes.

**What is already true and does the work for a review instance.** `lock_tree_archive()` re-applies
`lock_tree_redact()` as rows cross, so what leaves the production server is already redacted, and a
dump or a table copy of the archive carries no credential that the hot table did not. Measured: an
archive built by the move held 0 rows with query text on a fixture whose source rows had none. That
is the security story for holding an archive off-box, and it needs no further work.

**And speed is genuinely not the constraint there.** Measured on the archive shape at 1,209,600 rows
and 95 MB, a BRIN index of 32 kB: a full aggregate over every `waiting_for` value, which is the
question a review instance actually exists to ask, took **546 ms**. A 7-day range pruned to 12,143
buffers took 151 ms. Those are the numbers a general archive read function should be designed against,
and they are one to two orders of magnitude outside anything acceptable on the production hot path,
which is the whole reason the read functions were not taught to span the archive.

### A `source_host` column, considered: the value is the hard part, not the column

Proposed for a multi-host review instance holding archives from about a dozen production servers.
Adding a column is easy and is the smaller half of the problem. Three things were measured, and two
of them change the answer.

**The obvious source value does not exist.** `inet_server_addr()` is the first thing anyone would try
and it returns **NULL over a unix socket**, verified on a scratch cluster built for the purpose: both
`inet_server_addr()` and `inet_server_port()` came back NULL. A local cron job using a socket is the
normal way to run `lock_tree_archive()`, so the source value would be NULL exactly where it is most
likely to be set. In a container it is also the container's address, which is not the host's.

**`pg_control_system().system_identifier` is the value that works.** Measured over a unix socket on
the same scratch cluster: 7694203821877422042, non-null, and it is assigned at `initdb`, so it
survives restarts, address changes and container rebuilds, and it is unique per cluster. The weaker
alternative is `cluster_name`, which is a `GUC` a DBA can set and which is **empty by default**,
verified. An operator who forgets to set it gets twelve hosts all labelled with the empty string, which
is the exact failure the column exists to prevent.

**A per-host PARTITION is the wrong answer twice.** Partitioning `lock_tree_history_archive` by a
host column would give clean pruning, and the roadmap has already measured what partitioning costs on
the read side: 38% to 203% depending on window, because the planner loses the index probe once the
inner side of a join is a multi-way `Append`. A per-host partition is also a schema-per-host wearing a
different hat, which is the simpler option already recommended.

**So the shape is: one archive table per host, no column, and the `source_host` idea is declined for
the archive itself.** It is however worth keeping in mind for the *review* instance, where a table
holding many hosts genuinely cannot tell them apart, and where the fix is the caller's choice of
schema or table name rather than a column in an extension they do not maintain. Storage for a dozen
hosts is 0.33 TiB a year at production-shaped query text and 0.15 TiB at the fixture's, with BRIN
costing 384 kB in total, so nothing here is a storage argument.

**The migration cost is real and is the other reason to decline.** 1.1.6 is already shipped, so any
archive a user has filled has rows with no host value, and `ALTER TABLE ADD COLUMN` gives NULL for
every one of them. The roadmap already records that `ADD COLUMN` appends, which is why column order on
these tables is a named and checked exception. Adding a column to the archive in 1.1.7 would start
that exception for a column nobody needs, on the strength of a scenario the current design already
answers by having one archive per host.

### A documentation review of 1.1.6, which found four things missing

Reviewing what 1.1.6 shipped rather than what it intended to, against a real installation. Three of
the four are gaps in the release itself and one is in the documentation around it.

**The archive table is not optional, and nothing said so.** It is created empty on every install and
every upgrade path, exactly as `lock_tree_history` is: no flag, no enablement, no function to call
first. What is optional is using it. Both `INSTALL.md` and `docs/history.md` now say so, and give
the reason, which is that a function creating it would have to be `SECURITY DEFINER` to be usable by
an operator without `CREATE` on the schema.

**`lock_tree_archive()` needs four privileges across two tables, and none were documented.** It is
`SECURITY INVOKER`, so the grants for reading the history do not carry over. Measured one at a time:
`SELECT, DELETE` on `lock_tree_history`, `SELECT, INSERT` on `lock_tree_history_archive`, and
`EXECUTE` on the procedure. The error names the table and not the missing privilege, so the natural
reading of `permission denied for table lock_tree_history_archive` is that the table is missing rather
than that the caller lacks `INSERT` on it. A new `Grants for the archive` section in `INSTALL.md` sets
it out, the procedure's own `COMMENT` carries it, and `test/23_archive.sql` now asserts both halves:
that a role with the monitoring grant alone moves nothing, and that the same role moves rows once
given the rest.

**Two silent behaviours.** `lock_tree_prune()` and `lock_tree_prune_batched()` do not touch the
archive, measured: two rows in, `lock_tree_prune(interval '7 days')`, two rows still there. And
`lock_tree_history_size()` does not count it, measured: zero hot rows, two archived, and the function
reported zero. Both are correct, both are now stated on the procedure's `COMMENT` where the reader
hits them, and the second means that if you archive you must size from the documentation rather than
from the sizing function.

**`scripts/check-install.sh` does not know about 1.1.6's objects**, or 1.1.4's or 1.1.5's. It lists
twenty names and `lock_tree_duration`, `lock_tree_replay`, `lock_tree_deadlocks`,
`lock_tree_deadlock_participants`, `lock_tree_history_size` and `lock_tree_replay_samples` are all
absent from it. That is pre-existing and out of scope for a patch, but it means the install checker
would report a healthy 1.1.6 as complete, and that is a claim it is quietly making.

## 1.1.5 (2026-10-07)

1.1.5: bound the waiter side of the root-to-waiter join, and correct 1.1.4

**The 1.1.4 note below was wrong and is corrected here.** It said of a candidate change that the
effect "does not reproduce" and "could not be brought back under any condition constructed". Both
statements were false. The effect is real and it was measured here. The mistake was mine, and the
reason is worth recording because it is a measurement trap rather than an oversight: whether the
effect appears depends on which join the planner picks, so testing it on one version with one fixture
proves nothing. See "Why 1.1.4 was wrong" below.

**The change.** One added predicate in each of `lock_tree_duration()` and
`lock_tree_duration_by_application()`:

```sql
AND w.sampled_at >= statement_timestamp() - since
```

on the waiter side of the join. It cannot change which rows match: the join already equates
`w.sampled_at` with `r.sampled_at`, and `r.sampled_at` is bounded by the `WHERE`. What it changes is
how many rows have to be read to find them.

**Why it was needed.** PostgreSQL does not carry a `>=` bound on the root side across the equality
on `sampled_at`. So whether the waiter side stayed inside the window was a property of the chosen
join, not of the SQL. A nested loop probes the waiter side and reads about 19 rows per root. A merge
join, a hash join, or a sequential scan reads every `depth > 0` row in the table, so the cost follows
retention rather than the window you asked about.

**Measured.** Default 7-day window, old and new bodies alternating in one session on one fixture,
best of three, so both see the same statistics and the same cache:

| fixture | function | 1.1.4 | 1.1.5 | waiter rows read |
|---|---|---|---|---|
| PG18, 90 days | `duration()` | 2480 ms | 2511 ms | 19 either way |
| PG18, 90 days | `by_application()` | 6989 ms | **2155 ms** | 14,774,419 to **1,143,439** |
| PG14, 30 days | `duration()` | 2265 ms | 2335 ms | 19 either way |
| PG14, 30 days | `by_application()` | 3417 ms | **2397 ms** | 4,924,819 to **1,148,854** |

The `duration()` figures are the point as much as the `by_application()` ones. Its plan does not
change on a healthy fixture, so the added line costs nothing there. It is there because that is not
guaranteed: on PG14 with unusable statistics `duration()` degraded to a sequential scan over every
waiter row, 7,917 ms against 2,806 ms with the bound. The line removes a dependency on planner
behaviour that has already been observed to move.

**Output is identical.** 8 windows from `NULL` to 100 days, 16 of 16 cases on a 90-day fixture and
16 of 16 on a varied small fixture with several applications, several query ids, NULL and empty
application names and root objects, pid 0 roots and gaps, 48 result rows. Each old and new pair ran
inside a single statement so both saw the same `statement_timestamp()`.

That last point is a trap worth restating, because it invalidated a comparison here first: run the
two bodies in separate statements and they can differ without either being wrong.
`statement_timestamp()` moves, and the sampler runs on a grid, so the window boundary shifts between
calls. These functions do not agree with **themselves** across two consecutive calls. Two runs of the
same query gave different checksums. Freeze the clock in both arms or you are measuring time.

### Why 1.1.4 was wrong

The 1.1.4 investigation built the change, measured 4,924,819 waiter rows against 1,149,405 and
3548 ms against 2210 ms, then could not reproduce any of it. It rebuilt the comparison from the
installed 1.1.4 source, ran an explicit `ANALYZE`, and deleted all 11 rows of `pg_statistic` so the
planner had no statistics at all. Every time, 1.1.4 read 1,149,405 rows, bounded, and looked correct.

The error was assuming that a plan difference is a property of the SQL. It was a property of one
planner, on one version, with one fixture. On PG18 with a 90-day fixture `by_application()` is handed
a nested loop and is fast. On PG14 with a 30-day fixture it is handed an index scan with only a
filter and reads the whole retained history. Same SQL, same query, different cost, and the symptom
appears and disappears with version, statistics and size.

So the clause was discarded, which was the right call on the evidence then available and the wrong
outcome. The refutation was recorded in this file and in the roadmap as a measured finding, which
made it worse: a confident false negative is more damaging than an open question, because it stops
people looking. What should have been written is "not reproducible **here**, and the reason is not
yet understood".

### A tooling bug found on the way

`scripts/bench-history.sh` ran `VACUUM (ANALYZE)` with all output sent to `/dev/null` and never
checked the result. The parallel index phase allocates a shared memory segment sized to
`maintenance_work_mem`, and Docker's default `/dev/shm` is 64 MB. On PG14 in `pg-test:14` that is a
67,145,216 byte request against 64 MB, so the vacuum failed outright:

```
ERROR:  could not resize shared memory segment "/PostgreSQL.573425660" to 67145216 bytes:
        No space left on device
```

The script then carried on and printed timings for an unvacuumed, unanalysed table: 9.0 s where 2.3 s
was the truth, and 1.2 s for a 1 ms window that should be free. It now uses
`VACUUM (ANALYZE, PARALLEL 0)` and, more importantly, **refuses to report any timing if the vacuum
fails**, printing the underlying error and exiting non-zero. A benchmark that cannot report its own
broken state is worse than no benchmark, and this is the same failure mode this project keeps
fighting: a check that does not run, mistaken for a check that passed.

Figures already in `docs/history.md` are PostgreSQL 18, where the vacuum succeeds, so they are
unaffected. Stated rather than assumed.

## 1.1.4 (2026-10-07)

1.1.4: one addition, and the design question it settles

Nothing that exists changes. No output changes anywhere, no column is added, and no table grows.
One function is added.

**`lock_tree_deadlock_participants(since interval DEFAULT '7 days')`.** One row per participant
per sample for any deadlock the history happened to catch, with `partner_pids` naming the other
side, so a single call returns both participants rather than making the reader join the sample to
itself. `query` comes back attached, which is the point of catching them at all.

The shape is specific to a deadlock rather than merely suggestive. An ordinary root holds its lock
and waits on nothing, so `waiting_for` is NULL on it; a row at `depth = 0` with `waiting_for` set
is a root that is itself waiting, which is a cycle and nothing else. Measured on the standard
fixture, zero of 60,481 `depth = 0` rows have `waiting_for` set.

**Why a function and not a column, which was the open question in `docs/roadmap.md`.** A deadlock
participant is only in the history for samples taken inside the `deadlock_timeout` window, so a
column on `lock_tree_history` would be NULL in nearly every row of the table that matters. An empty
column on the hot table is worse than no column: a reader who queries it sees NULL and concludes no
deadlock happened, which is the specific misreading the roadmap warned about. A read function costs
no storage, changes no schema, and carries the caveat in a `COMMENT` that a reader meets where they
use it.

`lock_tree_deadlocks()` is untouched and remains the way to find the deadlocks this misses. It
moves whether or not anyone was looking, which is the half that makes the server log worth reading.

**Reproduced, not assumed.** `scenarios/s6_deadlock.sql` was re-run on PostgreSQL 16 and confirms
the premise this rests on: both participants appear at `depth = 0` with `waiting_for` set and the
query text attached, `LOCK TABLE s6_x` and `LOCK TABLE s6_y IN ACCESS EXCLUSIVE MODE`, each naming
the other. The eight new assertions in `test/14_deadlocks.sql` build that shape from `depth` and
`waiting_for` values rather than provoking a real deadlock, so they do not need two sessions or a
long `deadlock_timeout`, and they were verified to fail against 1.1.3, where the function does not
exist.

### Not in this release, and why

**A plan change to `lock_tree_duration_by_application()`.** A first draft of 1.1.4 bounded the waiter
side of its root-to-waiter join, on the reading that an unbounded side forced a scan of every
retained waiter row. It measured 4,924,819 waiter rows read against 1,149,405, and 3548 ms against
2210 ms. **That measurement does not reproduce.** Rebuilt from the installed 1.1.3 source, with an
explicit `ANALYZE`, and with all 11 rows of `pg_statistic` deleted so the planner had no statistics
at all, the 1.1.3 body read 1,149,405 rows in every case, bounded, and the two versions were
indistinguishable in time. The bad plan could not be reproduced under any condition constructed, so
the change was discarded rather than shipped with numbers nobody could stand behind.

What survives from that investigation is a real asymmetry, recorded here because it is the place to
look next: `lock_tree_duration()` and `lock_tree_duration_by_application()` contain the same join,
and the planner gives the first a nested loop that probes `sampled_at` per row and reads 19 waiter
rows at a time, while giving the second a hash join. Both are correct plans. If the retention
scaling in `docs/history.md` is still unexplained, that asymmetry is where to look, with a
measurement that reproduces before anything is believed.

**A note for anyone writing assertions against these functions.** `statement_timestamp()` moves,
and the sampler runs on a grid, so `lock_tree_duration_by_application()` does not agree with *itself*
across two consecutive calls: the window boundary moves and a boundary sample enters or leaves.
Two runs gave different checksums. Any test comparing its exact output is flaky for that reason, and
any before-and-after comparison must freeze the clock in both arms or it measures the clock.

## 1.1.3 (2026-10-06)

1.1.3: the release notes contradicted the reference documentation, and one documented
behaviour was asserted nowhere

No SQL object changes. Both items were found by reviewing 1.1.2 against the rest of the tree,
and both are things a reader would have been misled by rather than broken by.

**1. The cost projection in the release script was wrong by about 2.8 times.**

`pg_lock_tree--1.1.2.sql` said of `lock_tree_incidents()`:

> Measured at 1.95 us per row as a caller uses it, which is 1.2 seconds per million rows: a
> month of history is about 30 seconds

`docs/history.md`, in the same release, said 1.55 us per row and put a month at 9.1 seconds.
One of them was wrong and both shipped. The per-row measurement was sound; the error was doing
the projection twice over, having taken 1.95 us with all three array columns present and then
multiplying by three again as though it covered one column rather than all of them.

The corrected figures, cold and best of three on the `scripts/bench-history.sh` fixture at one
sample per 10 seconds and 20 blocked sessions per sample:

| retain | rows | `incidents()` |
|---|---|---|
| 7 days | 1,209,620 | 1.8 s |
| 30 days | 5,184,020 | 9.1 s |
| 90 days | 15,552,020 | 25.6 s |
| 365 days | 63,072,020 | 110.5 s |

That is 1.55 us per row, or 1.55 seconds per million. The old note put a month of history at
half a minute when it is nearer a tenth of one, and it did so in the paragraph whose whole
purpose was to stop people being daunted by a large `lock_tree_history`.

The note now also says the thing that made the original mistake easy to repeat: `SELECT
count(*)` on this function is about eight times cheaper, at 0.20 us per row, because the
planner drops all three array columns. Timing this function with `count(*)` measures something
the documentation never claimed.

**2. The NULL asymmetry between two array columns is now asserted, in both directions.**

`lock_tree_incidents()` returns `applications` and `root_objects`. They treat NULL
differently, and the 1.1.2 notes described the difference without anything enforcing it:

- `applications` **keeps** a NULL element, because a session with no `application_name` is a
  real thing worth reporting, and `array_agg` does not skip NULLs.
- `root_objects` **drops** NULLs, because there a NULL means a prepared root whose object
  could not be resolved, and an empty element would be indistinguishable from an empty string.

This was not a hypothetical. While writing the 1.1.2 change, adding `IS NOT NULL` to
`applications` to make the two columns look consistent was tried, measured as a different
result, and discarded. The behaviour was load-bearing and unpinned, so the next person to
tidy it would have had no test to stop them.

`test/07_history.sql` now pins both halves. Each is a count of NULL elements rather than an
equality against a literal array, because an array containing a NULL cannot be compared with
`=` and a test written that way would error or quietly pass. The fixture plants a session with
no `application_name` and a root whose object is unresolvable, two minutes after an existing
sample so it folds into the incident already there rather than opening a third one.

Proven to fail in both directions, not merely to pass:

| build | result |
|---|---|
| as shipped | `Tests=35, Result: PASS` |
| `applications` filtered with `IS NOT NULL` | assertions 20 and 24 fail: `have: 0, want: 1` |
| `root_objects` no longer filtering NULLs | assertions 22 and 23 fail: `have: 2, want: 0` |

Five assertions added, `test/07_history.sql` from `plan(30)` to `plan(35)`. Three row-count
assertions in the same file moved from 15 to 17 because the fixture plants two rows, and the
comment describing the window's sample times was corrected to list the new sample.

**Not in this release, and still open.** `lock_tree_deadlocks()` does not name the two
participants of a deadlock. And `.forgejo/workflows/test.yml` still loads the release SQL by
piping it into `psql` rather than using `CREATE EXTENSION`, because `CREATE EXTENSION` reads from
the server's extension directory, which is baked into the container image rather than taken
from the working tree. That is recorded in `docs/roadmap.md`.

The first attempt to quantify that gap, in the notes above, was wrong and is corrected here. It
reported "a proper install runs 423 of 423 and the piped load runs 364 with 59 failures across
six files". Those two runs used different database names, and the difference was not the loading
method: `pg_cron` refuses to install anywhere but the `postgres` database, so the piped run was
also missing every pg_cron assertion. Compared properly, same database, only the loading method
varied, the gap is **one file and ten assertions**, not six files and fifty-nine.

**Checks.** 428 tests pass on PostgreSQL 14, 15, 16, 17, 18 and 19beta4. All seven upgrade
paths to 1.1.3 end in exactly the objects a fresh install produces. 554 documentation checks
pass, including that every test file's `plan()` matches its assertions. And the empty update
script does what it exists for: one row in `lock_tree_history` before `ALTER EXTENSION pg_lock_tree
UPDATE`, one row after.

## 1.1.2 (2026-10-06)

1.1.2: lock_tree_incidents() stops sorting every row to find a few distinct values

One function body changes, `lock_tree_incidents()`, and **nothing it returns changes**. It is faster
because the work changed shape, not because it does less.

WHAT WAS SLOW

Each of the three array columns, `roots`, `applications` and `root_objects`, was a correlated subquery
of the form `array_agg(DISTINCT x ORDER BY x)`. PostgreSQL satisfies that by sorting every row in the
incident's time range, and on the standard fixture that is 1,209,620 rows sorted to produce arrays of
one and five elements. With the default `work_mem` the sort went to disk, once per column: 3,286 temp
blocks per call at a week of history, 557,041 (4.25 GB) at a year.

WHAT CHANGED

The `DISTINCT` is taken in a subquery first, which the planner satisfies with a hash aggregate, and only
the distinct values are sorted into the array:

    (SELECT array_agg(d.root_pid ORDER BY d.root_pid)
       FROM (SELECT DISTINCT h.root_pid FROM lock_tree_history h WHERE ...) d)

The `root_object IS NOT NULL` filter stays where it was. NULL handling is unchanged: `DISTINCT` keeps one
NULL and `array_agg` keeps it, sorted last, exactly as `array_agg(DISTINCT ...)` did, so `applications`
still carries a NULL element when a session had no `application_name`, and `root_objects` still has
none.

MEASURED

Same fixture, the 1.1.1 body and the 1.1.2 body alternated in one session, best of three,
`EXPLAIN (ANALYZE, TIMING OFF)`, PostgreSQL 18, fixture built by `scripts/bench-history.sh` with one
sample every 10 seconds and 20 sessions per sample, vacuumed before timing:

| retain | rows | 1.1.1 | 1.1.2 | change |
|---|---|---|---|---|
| 7 days | 1,209,620 | 2107.0 ms | 1785.1 ms | -15% |
| 30 days | 5,184,020 | 11410.8 ms | 9059.1 ms | -21% |
| 90 days | 15,552,020 | 32941.0 ms | 25569.4 ms | -22% |
| 365 days | 63,072,020 | 159110.4 ms | 110475.0 ms | -31% |

At 7, 30 and 90 days 1.1.2 writes no temp blocks at all. At 365 days it writes 44,818, against 557,041,
and those come from sorting 3,153,601 per-sample rows into incidents, a step this release does not
touch. With cold `shared_buffers` on the 7-day fixture the figures are 2188.1 and 1878.8 ms, -14%. The
measurement that proposed the change, in an earlier session, read 2411 and 2095 ms, -13%; the
absolute times move between sessions and the ratio is what has held.

PROVEN IDENTICAL, NOT ARGUED

The two bodies were compared row for row, both as text and as `EXCEPT ALL` in both directions:

- on the 7-day bench fixture, `max_gap` at 5 seconds, 1 minute, 5 minutes and 1 day, `since` at NULL,
  1 hour, 6 hours, 1 day and 30 days: 20 cases, up to 60,481 incidents in one call, all identical;
- on a small fixture in its own database with NULL `application_name`, an empty-string
  `application_name`, NULL, empty-string and non-NULL `root_object`, pid 0 roots, and an incident whose
  rows are all NULL: 8 `max_gap` values by 8 `since` values, 64 cases and 308 incidents, all identical.

THE DOCUMENTATION, MEASURED AT 30, 90 AND 365 DAYS

The retention tables in [docs/history.md](docs/history.md#reading-is-bounded-by-the-window-not-by-the-retention)
were projections from a 7-day per-row cost. The `incidents()` column is now measured at each retention,
with the fixture parameters stated beside the table, and the measuring turned up two things:

- **`incidents()` was not linear.** Its 1.1.1 cost per row rose from 1.74 us at a week to 2.52 us at a
  year, so the projected 132.5 s for a year was 17% light against 159.1 s measured. 90 days held.
- **`lock_tree_duration_by_application()` is not bounded by its window.** At its 7-day default it took
  2.3 s on a week of history and 30.3 s on a year. The page said it did not move. It does, and that is
  now written down there and in [docs/roadmap.md](docs/roadmap.md) as open and not yet diagnosed.
  `lock_tree_duration()` does stay flat, between 2.0 and 2.6 s.

The row counts in the whole-window table were also corrected to the fixture's own: they read
1,270,080 for seven days, which is not what seven days at 10 seconds and 20 sessions produces, and the
two projected columns were recomputed from the same per-row costs on the right counts.

UPDATE PATH

[`pg_lock_tree--1.1.1--1.1.2.sql`](pg_lock_tree--1.1.1--1.1.2.sql) is `CREATE OR REPLACE FUNCTION` with
the body and the `COMMENT` copied from the release file, not written again. The comment is unchanged and
restated anyway, because a body or comment that differs between the two files has failed
`check-upgrade` on every path before. No table, index or grant changes.

## 1.1.1 (2026-10-06)

1.1.1: the documentation said things that were not true, and nothing was checking

A release with **no SQL change**. Everything in it is documentation and release tooling. It is tagged
and versioned anyway, for the reason given under the update script below: a release with no update
path can only be installed by dropping the extension, and dropping it takes `lock_tree_history` with
it.

SEVEN LINKS THAT 404 IN THE BROWSER

Reported from the rendered page, not from the files. `docs/reference.md` linked to
`INSTALL.md#backups-and-restores`, and a renderer resolves a relative link against the file containing
it, so it looked for that file inside the `docs` directory, where there is no such file. The target
is at the repository root, one level above the document holding the link.

It was seven links, all with that one cause, and two of them were added by 1.1.0. All now carry the
`../` a renderer needs.

The check that should have caught it was wrong in a specific way. [`scripts/lint-docs.sh`](scripts/lint-docs.sh) tested
`[ -e "$p" ]` from the repo root **first**, and only then relative to the document, so a link from
`docs/` to a root file passed, because the file does exist at the root. Every existence test in the
script agreed with itself and disagreed with the browser. Two other things had to be untangled:

- Membership of "is this a markdown link" was first tested with `case " $link_targets " in *" $p "*`,
  which never matched, because `link_targets` is newline separated and the characters around a target
  are newlines rather than the spaces the pattern asks for. Every link was falling into the bare-name
  branch and the two rules had silently collapsed into one. It is an exact whole-line match now.
- Bare backticked paths are not links at all. `` `test/06_cron.sql` `` in prose renders as code, so
  it only has to exist somewhere. Applying the renderer's rule to it reported 24 false failures, which
  is why the two categories are now checked separately and the reason is written down.

**Anchors had never been checked at all**, because the extraction pattern excluded `#`. A target
carrying a fragment never matched, which is why the reported link slipped through even after the path
rule was right. Fragments are extracted now, split off, and tested against the target's headings,
slugified the way GitHub and Forgejo do it. That is 104 anchors verified for the first time.

NINE COMMANDS THAT WERE NOT RUNNABLE

Stripping link syntax out of fences exposed something worse underneath it.
`` [`scripts/check-alert.sh`](scripts/check-alert.sh) `` inside a `bash` block is not a link, because
a fence renders as code, and it is not runnable either, because `[` is the test command and the shell
would try to execute the label as if it were the command. Nine lines of the documentation looked like that, including commands a
reader would reasonably copy and paste. They are now plain commands, with the clickable link moved
into the prose above where a link belongs. One transcript fence was untagged and had to be tagged
`console` before the work could be done, which is recorded in the check rather than left as a mystery.

`scripts/lint-docs.sh` now fails on link syntax inside a fenced shell block, restricted to shell-ish
languages because inside an `md` block showing link syntax is the point. Verified in both directions.

AN SQL EXAMPLE THAT NEVER WORKED

    SELECT * FROM lock_tree_replay(42);      -- captioned "replay one incident, given its id"

`lock_tree_replay()` takes a `timestamptz` and always has, so that example has been wrong since 0.14.
Nothing in the repository executed the documentation's examples: [`scripts/lint-docs.sh`](scripts/lint-docs.sh) checked that the names
inside them exist and that their links resolve, which is not the same as the statement running. There
are 77 example statements across seven documents and none of them were checked.

`make check-examples` now plans every one of them with `EXPLAIN`, which parses and plans without
executing, so nothing is written and nothing is locked. Three cannot plan here because they call
`pg_cron` or `pg_tle`, which the documentation itself calls optional; those are listed with their
reason, and adding to that list has to be deliberate rather than a way to quiet a failure.

The example now finds the incident and replays from its start, which is what the caption meant, and
that form is verified to return rows.

Proven in three directions: a planted function name inside a named-argument call fails and exits 1;
the original `lock_tree_replay(42)` bug, reintroduced, fails with the message it always had; the clean
tree passes.

**One skip rule in that check hid the check from itself, and it is worth recording.** The first version
skipped any statement containing `<` or `>`, on the theory that placeholders look like `<PID>`. Named
arguments are written `since => interval '7 days'`, so it skipped every example using them, and named
arguments are what this project's own documentation recommends. So a planted

```sql
SELECT * FROM lock_tree_incidents_typo(since => interval '7 days');
```

was skipped, and the check reported zero failures on a tree carrying it. It now looks for an
angle-bracket **pair**.

THREE FIGURES THAT NO LONGER MATCHED

Reviewing the same pages turned up numbers that had drifted, all from the benchmark correction in 1.1.0.

`docs/roadmap.md` said the difference between the two duration functions was 688 ms while the table
above it, already updated, said 353 ms. The document contradicted itself, which is the failure mode
that table exists to prevent.

`docs/incident.md` quoted `lock_tree_statements()` at 17.9 ms, which was no longer the figure and is
not the same on two consecutive runs. It gives bounds now, because the point is the order of magnitude
and an exact figure that moves is worse than none.

`INSTALL.md` keeps the 0.15 figures of 980 ms and 78 ms, which are correct for that release, but a
reader could take 78 ms as current. It is not: the fixture those were measured on had never been
vacuumed, so every index-only scan in it was fetching every page, and the same one-millisecond window
measures 0.4 ms on a vacuumed fixture. The historical figure stays and now says so.

WHY AN EMPTY UPDATE SCRIPT

`pg_lock_tree--1.1.0--1.1.1.sql` contains nothing but a comment, deliberately. Measured on a database
carrying one sampled row:

    ALTER EXTENSION pg_lock_tree UPDATE,  1.0.2 -> 1.1.0:   1 row before, 1 row after
    DROP EXTENSION then CREATE EXTENSION:                    1 row before, 0 rows after

There is no other way to move an extension forward in PostgreSQL, so a release with no update path can
only be installed by dropping it, which takes `lock_tree_history`, `lock_tree_alert` and
`lock_tree_deadlock` with it. One empty file per release is a fair price for that.

VERIFIED

  - 423 tests pass on PostgreSQL 14, 15, 16, 17, 18 and 19beta4, none of them changed by this release
  - all 20 upgrade paths converge on a fresh install, including the empty one
  - `make check-schema` green
  - `make check-examples` green, 53 example statements planned and 0 failed
  - 541 documentation checks, under `LC_ALL=POSIX` and `LC_ALL=C.UTF-8`
  - `make demo` exits 0
  - gitleaks clean on the staged tree and on the history

Not verified: the Forgejo Actions verdicts, for the reason given in 1.1.0 and unchanged.

## 1.1.0 (2026-10-06)

1.1.0: the last read function you could not bound, and a benchmark that measured less work than it claimed

A minor release. Two changes to the extension and one to the tooling, all measured before they were
written. No function changes what it returns for the arguments it already accepted.

THE WINDOW ON `lock_tree_incidents()`

It was the only history read function with no `since`, so its cost followed how much history you had
retained rather than how much of it you were asking about. Measured at 1.95 microseconds per row as a
caller uses it, which is about 1.2 seconds per million rows: a month of history is roughly 30
seconds, and there was no way to ask it about less.

    lock_tree_incidents(max_gap interval DEFAULT '5 minutes', since interval DEFAULT NULL)

Two details that are easy to get wrong, and both are deliberate.

**`since` goes after `max_gap`, not before.** `test/07_history.sql` and `docs/after-the-incident.md`
both call this positionally. A new first parameter would have reinterpreted their argument:
`lock_tree_incidents(interval '7 days')` would have become a window rather than a gap threshold, and
would have returned one incident per sample.

**The default is `NULL`, not `interval '7 days'`.** NULL means the whole retained history, which is
what the function did in every release before this one, so an existing call changes nothing. A seven
day default would have matched its neighbours and would have quietly returned fewer incidents than
before on any database holding more than a week. That is a behaviour change wearing an additive
change's clothes, and it is invisible in review and visible in production.

Verified by fingerprinting rather than by argument: 1.0.2 installed into its own database, the same
fixture generated into both from one captured anchor, and the rows compared. Byte-identical for both
the no-argument call and the same-`max_gap` call, with the two fixture fingerprints asserted equal
first so a difference could not be blamed on the data. The first attempt at that comparison reported a
false DIFFERENT because each database called `now()` separately, which is why the anchor is captured
once and the fixtures are checked.

The filter is `WHERE sampled_at >= coalesce(statement_timestamp() - since, '-infinity'::timestamptz)`
rather than `WHERE since IS NULL OR sampled_at >= ...`, because the `OR` form cannot become an
`Index Cond` and would make even a call with no arguments scan the whole index. Confirmed in the plan:
with no window it is still an `Index Cond`, on `-infinity`.

`INCLUDE (query_id)` ON THE APPLICATION INDEX

`lock_tree_duration_by_application()` aggregates `DISTINCT query_id` per application. Without the
column in the leaf, that step was a bitmap heap scan fetching 24,133 pages to answer a question the
index already held.

| | plan | buffers | Heap Fetches | the step | the whole function |
|---|---|---|---|---|---|
| 1.0.2 | Bitmap Heap Scan | 24,133 | n/a | 117.0 ms | 2249 ms |
| 1.1.0 | Index Only Scan | 300 | **0** | **31.2 ms** | 2146 ms |

Measured cold, `shared_buffers` emptied by a server restart before every measurement, A/B/A/B:
2249.4 / 2225.7 ms flat against 2146.0 / 2157.2 ms with the column, so 103 ms cold and 87 ms warm.
The index grows 1,888 kB to 2,416 kB, which is 528 kB and 27% of a partial index holding one entry per
sample. One row per sample enters it, so the insert path measured flat: 15.4 ms against 14.8 ms for
one `lock_tree_sample()` with a real five-row chain up.

**This is a four percent win on a two-second function and is not a fix for that function.** The
remaining cost is aggregation, not access.

One caveat that comes with it. `Heap Fetches: 0` is the best case, on a table vacuumed once.
`lock_tree_history` is appended to by design, and new tuples are never all-visible on arrival. After
8,640 new root rows were added without vacuuming, the same scan reported `Heap Fetches: 29719` and took
55.1 ms. It recovers on the next vacuum. Still better than the 117 ms it replaces, but the headline
number assumes autovacuum is keeping up.

THE BENCHMARK WAS MEASURING LESS WORK THAN IT CLAIMED

`scripts/bench-history.sh` timed every read function as `SELECT count(*)`. `count(*)` asks only how many
rows came back, so the planner is free to drop any output column nobody looks at, and for
`lock_tree_duration_by_application()` that dropped the entire `qids` CTE: the plan contained no
`query_id` aggregation at all. Six of the seven read functions produced a different plan under
`count(*)`.

    SELECT count(*) FROM lock_tree_duration_by_application()   2048.3 ms, no ids aggregation
    SELECT *      FROM lock_tree_duration_by_application()   2249.1 ms, with it

For `lock_tree_incidents()` the understatement was tenfold. The three array columns are per-session
aggregates that `count(*)` drops, so any figure ever taken that way is a tenth of the real one:

| what is asked for | time |
|---|---|
| `count(*)` | 235.4 ms |
| `incident`, or `samples`, or `peak_sessions` | 233 to 254 ms |
| `longest_wait` | 494.2 ms |
| `root_objects` | 620.3 ms |
| `roots` | 831.1 ms |
| `applications` | 1125.9 ms |
| all ten columns | **2469.1 ms** |

So `lock_tree_incidents()` is the slowest function in the extension at 2.5 seconds, not the 0.24
seconds the benchmark had been reporting, and that is what put the window parameter first.

The script now times `SELECT *`, and asserts in its own output that the work it is timing is still in
the plan, including the half of the check that shows `count(*)` still drops it. That assertion is
structural rather than a time bound, because a time bound passes vacuously on a warm cache.

It also now vacuums the fixture before timing, which it never did. A fixture loaded by one big INSERT
has no visibility map, so every index-only scan was fetching every page: `lock_tree_incidents()`
measured 2660.5 ms before the vacuum and 233.3 ms after, an order of magnitude, same data and same
query. The script prints the all-visible page count so a reader can see the state the numbers were
taken in.

Corrected figures, PostgreSQL 18, the standard fixture, vacuumed:

| Function | Time | Reads |
|---|---|---|
| `lock_tree_statements()` | 15.8 ms | the live tree |
| `lock_tree_roots()` | 2.6 ms | the live tree |
| `lock_tree_text()` | 11.4 ms | the live tree |
| `lock_tree_history_statements()` | 245.5 ms | the history |
| `lock_tree_sampling_advice()` | 161.3 ms | the history |
| `lock_tree_history_size()` | 157.1 ms | the history |
| `lock_tree_replay_samples` | 1413.1 ms | the history |
| `lock_tree_duration()` | 1810.0 ms | the history |
| `lock_tree_duration_by_application()` | 2163.5 ms | the history |
| `lock_tree_incidents()` | 2476.8 ms | the history |

DOCUMENTATION

`docs/history.md` gains a section on holding more than a few weeks, because 7 days is not always
enough and nothing said what to do instead. The measurements behind it: a row costs 409.6 bytes with
the 300-character query text production stores and 93.2 bytes without it, so the query text is 77% of
the row and a year of retention is either 6.4 GB or 28 GB depending on it; the five bounded read
functions cost the same at a 7-day window however much you retain, while `lock_tree_incidents()` did
not; and plain `VACUUM` does not shrink the file, so the disk you need is the high-water mark of your
largest retention rather than your current one.

`docs/after-the-incident.md` had `lock_tree_incidents(interval '7 days')`, which passed a week as the
**gap threshold**, so every gap smaller than a week counted as no gap and the answer was a single
incident spanning everything. It now says `since => interval '7 days'`, which is what the surrounding
examples meant. Pre-existing, and invisible until the function had a second parameter to confuse.

`scripts/lint-docs.sh` learned to recognise an index. It checks that every `lock_tree_*` name in the
documentation is defined in the release SQL, for functions, views, tables and procedures, and 1.1.0
discusses `lock_tree_history_application_idx` by name in prose, which the check reported as an object
that does not exist. The name has to match in either order, because `CREATE INDEX` puts it before the
schema and qualifies the table instead. Verified by planting all four real index names, which pass, and
a name matching nothing, which fails.

PARTITIONING `lock_tree_history`, RE-MEASURED AND STILL NO

Not a change, a measurement that closes an old question with better numbers. The 0.11 decision not to
partition the history is still right, and the access argument is now stronger than it was. Against a
range-partitioned clone carrying the same four indexes, cold `shared_buffers` per measurement:

| window | `duration()` flat | partitioned | `by_application()` flat | partitioned |
|---|---|---|---|---|
| 7 days | 1606 ms | 2224 ms (+38%) | 2249 ms | 3324 ms (+48%) |
| 1 day | 257 ms | 233 ms (−9%) | 308 ms | 933 ms (+203%) |
| 6 hours | 61 ms | 67 ms (+10%) | 69 ms | 77 ms (+11%) |

Pruning does work, at a one-day window touching two partitions instead of eight. The problem is that
the planner does not choose a partition-wise join for the `root_wait` self-join, so the inner side of a
nested loop keeps no pruning qual and becomes an eight-way `Append` run once per outer row: 8,610
loops over eight partitions, reading 1,149,139 rows for a 172,320-row question. That node is the 203%.

What partitioning would buy is retention rather than access, and that is a different argument from the
one that has been made.

VERIFIED

  - 423 tests pass on PostgreSQL 18, 413 of them unchanged from 1.0.2
  - all 19 upgrade paths converge on a fresh install
  - `make check-schema` green
  - 455 documentation checks
  - the new window assertions proven non-vacuous by removing the filter from the shipped function and
    watching three of them fail, and the index assertions proven the same way
  - gitleaks clean on the staged tree

Not run here: the other five PostgreSQL versions, which is stated rather than implied.

Not verified: the Forgejo Actions verdicts. Every API endpoint answers 403 from this host and no token
is available, so the gates were run locally with CI's exact commands instead. That is not the same as
the workflow being green, and it is not claimed to be.

## 1.0.2 (2026-10-05)

1.0.2: the sampling advice contradicted itself on a quiet database

A patch release, and it changes one sentence. No function changes what it returns, no signature
changes, no column and no grant changes.

THE BUG

`lock_tree_sampling_advice()` on a database with nothing blocked and an empty history returned:

    suggested_every  00:00:05
    reason           nothing blocked now and nothing in the window: the table stays empty at any
                     interval, so sample rarely

`00:00:05` is the **finest interval the function ever returns**. The reason told a reader to sample
rarely, in the same row, beside the advice to sample five times more often than anything else it
offers. Found in the 1.0.1 review, and unchanged since 1.0.0.

The interval was right and the wording was wrong, so the interval is untouched. Nothing is blocked, a
sample writes no rows at all, and 5 seconds costs one cheap query while catching the next incident in
detail. The reason now says that:

    nothing blocked now and nothing in the window: a sample writes nothing here, so 5 seconds costs
    one cheap query and still catches the next incident in detail

That is the review's suggested wording, with `a sample writes nothing here` rather than `a sample
writes nothing`, because the second row of the example in `docs/alerting.md` describes an empty history
rather than a quiet one, and the two now read differently on purpose.

HOW IT IS SHIPPED

`pg_lock_tree--1.0.1--1.0.2.sql` replaces the whole function, because the string is inside its body
and a versioned script has no narrower way to change one. The body is byte-identical to 1.0.1's apart
from that one line, verified by diffing the two files, and `look_back`, the seventh returned column,
is present: it is the one a rewrite is most likely to drop.

`scripts/check-upgrade.sh` is the real check. It compares the catalog a fresh 1.0.2 install produces
against the catalog every upgrade path produces, so anything else that moved fails there rather than
passing unnoticed. All 18 paths are verified.

Also in this release, from the same review, with no version change of its own:

  - the em-dash and en-dash checks had never run in CI. `printf '\u2014'` only emits the character in
    a UTF-8 locale, and a bare container gives you POSIX, so both checks passed on a file full of
    dashes. Reproduced: an injected em-dash gave "all 439 checks passed" under `LC_ALL=POSIX`. The
    characters are now built from their UTF-8 bytes.
  - outside a git checkout [`scripts/lint-docs.sh`](scripts/lint-docs.sh) failed on itself, because the no-git fallback lists paths
    with a leading `./` that the self-exclusion did not match. The fallback exists for tarball users,
    so they were the only people who hit it.
  - the version classifier assumed two-part version numbers in two places, so it reported 16 release
    scripts and 15 update paths where there are 18 and 17, and both 1.0.x update paths were checked as
    releases. They passed only because the Makefile lists them in DATA, which its own comment says
    update scripts must not be.
  - the deadlock section said "Nothing in SQL does" name the two statements. It does, when a sample
    lands while the cycle exists: verified on PostgreSQL 16 with `deadlock_timeout` at 15s, where a
    sample during a real cycle put two rows in `lock_tree_history` at depth 0 with `waiting_for` set
    and the query text. On the 60,481-root benchmark fixture, **zero** depth-0 rows have `waiting_for`
    set, so the shape really is unique to a deadlock.
  - the log format shown for a deadlock was not PostgreSQL's. The real entry has one `DETAIL` with
    both participants as `Process N:` lines, which the client never sees, then `HINT`, `CONTEXT` and
    `STATEMENT`. Verified on PG16 with `log_lock_waits=off` and `log_min_duration_statement=-1`.
  - the sampling-advice example in `docs/alerting.md` showed output the function cannot produce: the
    wrong reason for the first row, and `roots = 9` where the real value is 0. Both rows are now the
    function's output on a seeded history.

The review's own summary is that findings 1 to 3 are tooling and 4 to 6 are doc and text defects, and
that none of them changes what the extension does to a database. That is the right reading, and the
only behaviour change in this release is the sentence above.

VERIFIED

  - 414 tests pass on PostgreSQL 14, 15, 16, 17, 18 and 19beta4
  - all 18 upgrade paths converge on a fresh install
  - `make check-schema` green
  - 446 documentation checks, under both `LC_ALL=POSIX` and `LC_ALL=C.UTF-8`
  - gitleaks clean on the staged tree and the history

a number that belonged to a different function, and every example now says whether it was checked

No SQL change, so no version bump.

`lock_tree_statements()` WAS NOT THE SLOW ONE, AND WAS NOT IN THE BENCHMARK

I suggested reviewing it for being slow, on the strength of a 3026 ms figure in the benchmark table.
That figure is `lock_tree_duration_by_application()`. `lock_tree_statements()` appears **zero times** in
`scripts/bench-history.sh`, so the number I quoted was for a function that had never been measured.

Measured, against the same 1.2 million row fixture:

| Function | Time | Reads |
|---|---|---|
| `lock_tree_statements()` | **17.9 ms** | the live tree, and `pg_stat_statements` |
| `lock_tree_roots()` | 2.4 ms | the live tree |
| `lock_tree_text()` | 12.8 ms | the live tree |
| `lock_tree_duration()` | 1941.6 ms | the history |
| `lock_tree_duration_by_application()` | 2629.6 ms | the history |

Seventeen milliseconds against seven days of history, because it reads the tree as it is now. It was
never a candidate.

The benchmark now times the live-tree reads as a separate group, labelled as not touching the history.
That is the actual fix: the omission is what let a number be attributed to the wrong function, and a
reader should not have to know which of these reads the history to know which will be slow.

THE 688 ms IS A FIFTH SCAN, AND THE SCAN IS REQUIRED

The per-application variant has an extra CTE, `qids`, collecting the distinct `query_id`s an application
was root for, worth 100 to 160 ms on its own. The obvious cheaper shape derives it from `rooted`, which is
already filtered to `depth = 0` and grouped by application, and that would remove a scan. It would also be
wrong: `rooted` is at the grain `(sampled_at, application_name)`, and adding `query_id` to that grain
takes it from 23,036 rows to 150,485 on the fixture, because one application can be root for several
queries at one instant. `rooted` is joined at both ends of every gap, so the wider grain double-counts the
gaps for exactly the applications that were busiest. Measured, not reasoned: that is the row count.

So it is not a defect, and it is recorded because the number was quoted at the wrong function.

EVERY EXAMPLE NOW SAYS WHETHER IT WAS CHECKED

The scheme only works if an example is one or the other. An unmarked block is indistinguishable from a
capture, and a reader has no way to know whether anybody checked it. Four blocks were unmarked, and two of
them were a psql prompt with no output under it, which reads like a transcript that got truncated. There
is no capture for either: no scenario runs `lock_tree_deadlocks()` and none lists `pg_prepared_xacts`, so
both now show the query rather than a fake transcript of it.

The other six are marked written, each with why it is not a capture: the replay block shows a longer
incident than the demo's by-hand samples produce, the incidents table selects `started_at` where the
demo's does not, and the escalation timeline and the pid-0 tables are drawn to make a point that
scenarios 4 and 7 print for real.

[`scripts/lint-docs.sh`](scripts/lint-docs.sh) now checks every fenced block which looks like output carries a marker. The test for
"looks like output" is deliberately loose: a psql prompt, a table header starting with a column name, a
numeric row, a box-drawing glyph, a rule of dashes. A false positive costs one comment; a false negative
costs a reader's trust. `CHANGELOG.md` is exempt, for the same reason the object check exempts it: a
changelog records what was true at the time.

Proven in both directions. Removing one marker fails with the file and line. Removing a marker *and*
replacing the block's body with a single plain query passes, so the check is not asking for a comment on
every code block.

Verified: 413 tests pass on PostgreSQL 18, `make check-schema` and `make check-upgrade` green, the demo
exits 0, the captures are byte-identical across runs, 439 documentation checks, gitleaks clean.

documentation review: one real omission, and the checks that would have caught it

Every claim in the ten documentation files checked against the release, the tests or a live server.
One omission was real and it is about privileges, which is the category where a documentation bug is a
security bug.

RAISING AN ALERT NEEDS FOUR PRIVILEGES, AND IT SAID "WRITABLE"

`docs/alerting.md` said `lock_tree_alert` "must be writable by whoever runs the sampler", and INSTALL.md's
Grants section did not mention the table at all. A reader who followed the documentation, granted
`INSERT` because that is what "writable" suggests, and called `lock_tree_notify()` got:

    ERROR:  permission denied for table lock_tree_alert

which names the table and not the missing privilege. Measured on 1.0.1 with a role holding everything
else INSTALL documents: no privileges at all is refused, and `SELECT, INSERT, UPDATE, DELETE` works.

**No minimum is quoted, because there is not one that can be relied on.** Every subset tried was
accepted on one run and refused on the next, with the same grants and the same empty `lock_tree_alert`,
so which privileges are individually required appears to depend on what the channel has already
recorded. A minimum that changes with the contents of the table is not worth writing down, and a reader
who grants three of four and gets a working alert has not been told they are one privilege short. Both
pages now say to grant all four, and say why no smaller answer is given.

`test/02_permissions.sql` gained four assertions. Two of them are functional and proven non-vacuous by
planting a three-privilege grant and watching them fail.

**The refusal itself is not asserted, and the reason is in the test's header.** Run outside the harness
the call fails as described. Inside pgTAP it completes: same role, same grants, same empty table, the
only difference being that pg_prove runs the file in a transaction. An assertion that passes in the
harness and fails in a shell is worse than no assertion, so what is asserted is the precondition, which
is a catalog fact: the table exists, and the role holds none of the four privileges on it. Both were
shown to fail when pointed at a table name that does not exist, so neither passes on an empty set.

WHAT ELSE WAS CHECKED, AND WHAT WAS WRONG WITH IT

  - every function the documentation names exists in 1.0.1, and every documented argument list matches
    the real one. The differences a mechanical comparison found are parameter names against types, such
    as `lock_tree_age(interval)` where the release says `i interval`, which is correct as written
  - the two example NOTIFY payloads in docs/alerting.md carry exactly the keys the SQL builds, no more
    and no fewer, and the 8000-byte payload limit quoted is PostgreSQL's
  - 413 tests, 60,481 instants, 1.2 million rows, six matrix versions, eight scenarios, fifteen window
    bounds: all of them still true
  - the performance notes said "187 MB" for what `make bench-history` prints as 266 MB. Both are right
    and they are different things: 187 MB is the heap, 266 MB includes the indexes. Both pages now say
    which is which, because a reader comparing the two numbers would conclude one of them was wrong

The `lock_tree_alert` row in the new table is deliberately blank, and the first draft of that table was
not: it named a minimum, from a single run, that the next run contradicted.

Verified: 413 tests pass on PostgreSQL 18, `make check-schema` and `make check-upgrade` green, the demo
exits 0, the captures are byte-identical across runs, 424 documentation checks, gitleaks clean.

the whole-window read, measured and left alone; the demo now matches the README

No SQL change, so no version bump. Two findings and one fix to the documentation's own tooling.

WHOLE-WINDOW `lock_tree_duration()`, AND WHY THE ROADMAP ITEM WAS WRONG

The first item on the roadmap for several releases, on the reasoning that the four CTEs each re-read
the history and merging them into one pass should help. Three implementations were built and timed
against `make bench-history`'s fixture: seven days, a ten second interval, twenty blocked sessions,
1,209,620 rows on PostgreSQL 18, a 187 MB heap and 266 MB including indexes, which is the figure `make bench-history` prints. Each was timed alternating with the shipped function so
both saw the same cache, four runs, mean of the `root_wait` join, which is 43% of the function.

| Version | Mean |
|---|---|
| Shipped: the root rows probe the same sample's waiter rows | **643.9 ms** |
| The waiters aggregated once by (sample, root, object), then joined | 643.0 ms |
| One materialised CTE, read once, all four CTEs derived from it | 2,900 ms, against 1,460 ms for the whole shipped function |

The third is the failure the reasoning predicted would work, and the reason is worth keeping. A CTE has
no index, so the self-join stops being an index probe per root row and becomes a scan of the
materialised set. Reading the table once is not the same as reading it cheaply, and merging passes over
an indexed table loses more than it saves.

A covering index on `(sampled_at) INCLUDE (depth, query_id, root_pid, root_object, wait_age, pid)` was
built and measured: 79 MB, 42% of the heap it indexes, and no measurable gain. The planner used it for
one side of the join and the time did not move, so the cost is not the heap access. `work_mem` buys
about ten percent, from 1,360 ms at 4 MB to 1,220 ms at 256 MB.

So the cost is the scan and the aggregate over 1.15 million joined rows, and neither is removable by
restructuring. It stays the slowest read in the extension.

Two false readings on the way, both of which would have gone in a commit message as results:

  - the aggregated-then-joined version first measured 158 ms against 704 ms, which is a 4.4x
    improvement. It was matching nothing: `USING` will not match a NULL `root_object`, which is most
    rows, so it returned zero rows. With `coalesce` it returns 60,471 rows, identical to the shipped
    version in both directions, and takes the same time. A 4x speedup that produces no rows is not a
    speedup
  - a 2,900 ms candidate was described as "worse" before noticing it is 2x the whole shipped function
    rather than 2x the one query it replaced

DEMO.SQL BUILDS THE INCIDENT THE README ILLUSTRATES

The README's example and the demo's output were two different incidents: the README showed a table
called ledger with one ALTER and two reads, the demo built demo_ledger with one ALTER and three reads,
with different numbers. A reader who ran `make demo` saw something the README did not promise.

Each waiter's `application_name` now goes in its own `dblink_exec`, before the query that is going to
block. Sent as one string the recorded query is the whole string, so `lock_tree_text()` truncated
"BEGIN; SET application_name='schema_change'; ALTER TABLE ..." and the tree showed the SET rather than
the DDL the session exists to illustrate. The demo was printing the wrong statement.

That exposed a hang. The cleanup collected the backends to terminate by asking each dblink connection
for its own pid, which needs that connection to have no query in flight, and four of them do: they are
blocked on the culprit's lock, which is not released until the next step terminates it. The collect
step waited for a lock only the following step could release, and the demo exited 124 on every run. It
collects from `pg_stat_activity` now, which needs no cooperation from the session it asks about and
finds the deadlock sessions without a hard-coded name list. Verified: exit 0, and the demo's own
leftover count reports zero.

BOTH README TRANSCRIPTS ARE NOW CAPTURES

The tree needed one thing psql will not give. psql right-aligns each column to its widest value, so a
run where every pid is three digits lays out differently from one where a pid is four, and masking
happens afterwards and cannot undo a choice psql has already made. Runs of two or more spaces become
exactly two, which keeps the columns apart and is the same whatever the pids were; leading indentation
is left alone because it is the depth; single spaces inside a statement are left alone because
"SELECT sum(amount) FROM x" has one. Proven by feeding the extractor a narrow and a wide transcript:
five lines each, identical.

The second transcript was worse than a different example: hand-written, it said pid 166 and three
blocked sessions, directly under a tree that said `<PID>` and four. Both now come from the same run.

Four generated blocks are compared on every run. No illustrative blocks are left in the README.

Verified: demo exits 0 leaving no sessions, 409 tests pass, check-schema and check-upgrade green, 421
documentation checks, no em-dashes or en-dashes.

the CI verdicts could not be read, so the gates were run locally instead

No code change. This is what was found while trying to answer the one open question the API could
not.

WHAT THE RUNNER SAYS

All four job types do run, and have been running on every push. Read from the runner container's log
rather than the API: `lint`, `gitleaks (history)`, `detect-secrets (tree at HEAD)` and `pgtap` for 14,
15, 16, 17, 18 and 19beta4. Tasks for this repository are in the log continuously, the most recent
matching these pushes, and the whole log contains zero lines at error or warn level.

WHAT IT DOES NOT SAY

The runner log records task lifecycle and network cleanup, and nothing else: no exit code, no
conclusion, no failed step. So it can tell that every job ran and cannot tell that any of them
passed. The API would, and every endpoint returns 403 from this host: the repository endpoint, the
commit status endpoint and the actions endpoint alike, with or without a token, and no Forgejo
credential is present in the environment or on disk.

So the verdicts are unreadable from here and are not claimed.

WHAT WAS RUN INSTEAD, WITH THE CI COMMANDS AND VERSIONS

  - `./scripts/lint-docs.sh`, which is the whole of the lint job: 418 checks pass
  - `gitleaks git --no-banner --redact --config .gitleaks.toml`, the gitleaks job verbatim: 42 commits
    scanned, no leaks found
  - `detect-secrets scan --all-files --force-use-all-plugins --exclude-files '^\.git/'`, with
    detect-secrets 1.5.0 as pinned: 0 findings, including the newly committed captures
  - `pg_prove --dbname postgres test/*.sql` on all six versions: 409 tests pass on each

The detect-secrets run is the one worth having. The new committed files are captured program output,
which is exactly the shape that a secret scanner exists to look at, and the answer is that the masking
replaces every pid, wait and timestamp with a named token before anything is written.

FOUR THINGS THIS FOUND, NONE OF THEM ABOUT SECRETS

  - the two secret jobs install their tools inside the job container, and that image has neither
    apt-get nor python3, so neither gate can be reproduced on this host without a different image. CI
    does it inside its own container and has always done so
  - `mapfile`, which the new generated-example check used to split the mask, is a bash 4 builtin and
    this script runs in a container whose bash version the repository does not control. Replaced with a
    while loop, which every bash that can run the rest of the file supports
  - the mask was being read out of capture.sh with a sed line range, which also swallowed the comment
    lines inside the array. GNU sed ignores an expression beginning with #, so it worked by accident,
    and 21 "expressions" were read where there are 11. Left alone it would have kept working only for
    as long as that accident held
  - the check that the mask actually masks was defeated by renaming a replacement string, because it
    only asserted that volatile tokens had gone and not what had replaced them. It now asserts the
    four named tokens are present, and all three sabotages are caught: renaming a replacement, deleting
    a rule, emptying the array

documentation: captured examples, and a check that had never been shown to fail

Three things, none of which changes the extension. No SQL behaviour change, no control file change,
and no version bump.

`make scenarios` WAS SILENTLY DOING NOTHING

`make scenarios` printed "make: 'scenarios' is up to date." and exited 0. make saw the scenarios/
directory, found no prerequisites newer than it, and declined to run the recipe. The README,
CONTRIBUTING.md and the Makefile's own comment all say it captures the eight scenarios, and it has not
done so since the directory was added.

Every target is now .PHONY. None of them produces a file of its own name, so all of them are
procedural. `scripts/lint-docs.sh` checks that every target in the Makefile is .PHONY and names the
consequence when one is not: if the target is also a path in the tree, make would report it up to date
and do nothing. Proven by putting the bug back.

GENERATED EXAMPLES, AND THE ONES THAT ARE NOT

Every example in the documentation is either captured from a run or written by hand, and only the
first kind can be checked. Both are now marked.

Captured: `scripts/capture.sh` runs the code, masks what moves between runs, writes `docs/examples/`,
and `scripts/lint-docs.sh` compares the documentation's copy against it. Two are wired up, chosen because
they were the two hand-transcribed measurements: the coverage table in scenarios/README.md, which was
eight rows of numbers copied out of scenarios/out/ by a person while run.sh derived them
independently, and the order the demo prints.

Written: the README's two transcripts are shortened for reading, with round pids and every wait 0s.
They carry an `illustrative` marker and the README says what that means, including that `make demo`
prints the same shape on a different table with one more reader. Nothing checks them, because there is
nothing to check them against. The marker stops a hand-written example reading as evidence for itself.

The mask covers pids standing alone, after a box-drawing glyph, inside brackets and inside arrays,
waits in every form including 1m30s, and timestamps, each with a named replacement so a diff shows what
was hidden. It deliberately does not mask the coverage numbers, because masking the thing under test is
not a check. Proven sufficient by capturing twice on a live server and diffing: identical. The two captures that
are *compared* are stable, and were checked again with a different set of backends. The full transcript
is not, and is not compared: psql aligns a numeric column to its widest value, so a run whose pids are
all three digits lays out differently from one where a pid is four, and notices depend on the server's
history rather than on the code. Stated in capture.sh rather than left to be found.

FOUR BUGS IN THAT CHECK, EACH FOUND BY PLANTING

  - the marker scan required a code fence, so a generated markdown table read as having no content
  - markers were read from the whole file, so CONTRIBUTING.md documenting the marker syntax in a fence
    demanded the placeholder filename in the middle of the page
  - the marker scan took the file as its pattern and the pattern as its file, so every line mentioning
    the file matched. An argument-order mistake that turns a check into noise rather than an error
  - a markdown link label was read as a path, so a link whose label was a bare filename reported a
    missing file that has been there all along

TEST/22 IS NO LONGER VACUOUS

It has been open since it was written: the header said the planted defect never reached the catalog, so
its central assertion had never run against a defective function. It has now, and the reason it had not
is mechanical rather than subtle. Both halves read the INSTALLED catalog, so editing the file changes
nothing until `make install` and a fresh `CREATE EXTENSION`. The earlier attempt skipped that and read
a passing test as evidence that the check was broken.

The defect was one line in lock_tree_command()'s body: `FROM @extschema@.lock_tree_roots()` became
`FROM lock_tree_roots()`, which is precisely the mistake the file exists to notice.

  - `test/22_schema_install.sql` failed tests 8 and 9, and test 9 named the function rather than only
    counting it: `have: lock_tree_command(1)`
  - `scripts/check-schema.sh` reported `1 unqualified sibling calls in lt_check` and then
    `unreachable: SELECT count(*) FROM lt_check.lock_tree_command()`
  - the other twenty files and their 398 assertions passed unchanged

That last line is the point of both files, and it is now measured rather than asserted: in a public
install the defect is invisible, so only a private-schema install exposes it. Both files were restored
and re-verified.

CONTRIBUTING.md now has the plant-reinstall-run-restore recipe, because the step that gets skipped is
the middle one and skipping it produces a false negative that looks like a broken check.

VERIFIED

  - 409 tests pass on PostgreSQL 18, and `make check-schema` end to end
  - 415 documentation checks, up from 203
  - the two compared captures byte-identical across runs, re-checked against a fresh server
  - gitleaks clean on the staged tree and the history
  - no em-dashes and no en-dashes in any document, including the captures

STILL OPEN

The examples that are hand-written stay unverified, and that is now said where a reader will see it
rather than left to be discovered. The capture covers the two blocks that were measurements; making
every transcript in the documentation come from a run would mean changing demo.sql to build exactly the
incident the README illustrates, which is a judgement about which example is worth more than the other.

documentation: the split, by when the reader arrives

The README was 1,270 lines with fifteen sections and served four readers at once. It is now 151 lines
and an entry point, with the argument on the page its reader arrives at for some other reason.

No version number on this one, because there is nothing here to release: not one line of SQL, the
control file, the Makefile or the test suite changed. It goes out under whatever release carries it
next, or on its own.

Three commits, in this order, because the middle one is worth reading on its own:

  - a verbatim move of every section, whole and unedited, into docs/ and CONTRIBUTING.md, so the
    diff reviews as moves
  - a link and anchor check, which found four broken links in INSTALL.md and four in this file
  - the rewrite: page openings, the duplication removed, and the version history moved into here

DOCS ONLY. No SQL, no control file, no Makefile change, no version change to the extension.

WHAT MOVED, AND WHERE A READER LANDS NOW

| Was | Now |
|---|---|
| 15 sections in README.md | README.md, plus docs/incident.md, alerting.md, history.md, after-the-incident.md, reference.md, roadmap.md, design-notes.md and CONTRIBUTING.md |
| Alerting, 315 lines | docs/alerting.md, unchanged apart from an opening and its own `##` structure |
| When the queue is too wide to read, 206 lines | docs/incident.md, which also took the prepared-transaction material |
| Objects and the stability statement | docs/reference.md |
| Development | CONTRIBUTING.md |
| Roadmap | docs/roadmap.md |
| Stability, from 1.0.0 | docs/reference.md |
| Everything said about sampling, pruning and redaction, scattered | docs/history.md |

INSTALL.md did not move. It already served one reader, which is the test the others were measured
against.

THE LINK CHECK, AND THREE BUGS IN THE CHECK

The split is worth automating a check for: sections moved between files, so a link that used to be
`README.md#some-heading` now points at a heading in another file, and nothing in a text diff shows
that the anchor has stopped existing. The changelog had been linking to README anchors for several
releases before the check existed.

Building it turned up three bugs in the check itself. Each was found by planting a defect and
watching the check pass, which is the only way to know a negative check is doing anything:

  - the extractor required a `#`, so every anchorless link went unchecked. A link to a file that does
    not exist passed, provided nobody had added a fragment to it
  - same-file detection tested path == target, which is true for any link with no fragment, so the
    missing file was rewritten to the linking file, which does exist
  - anchors are generated lower-case and the fragment was compared as written, so `#Redaction` missed
    `#redaction` and reported a heading that is plainly there

All fourteen cases are now checked in both directions, with the positive cases proving the check does
not simply fail on everything. Two false alarms of my own are worth recording, because I would have
read them as results: the first two proof runs planted defects into a string that did not exist in the
file, and "passed" could have meant the check was broken or that nothing had been planted. It was the
second.

A FOURTH CHECK, FROM A MISTAKE IN THIS WORK

Writing CONTRIBUTING.md, I named `make lint` twice. There is no such target. It is plausible either way
in review, so lint-docs now checks that every `make` target the docs name exists, anchored to lines
beginning with `make` so that "make sure" is not read as one.

THE SAME FILE HAD TWO INVENTED TEST ROWS

a row for a scenarios file numbered 19, and a catch-all row for a numbered 20, neither of which
exists: the real file at 19 is `test/19_index_usage.sql`, and no file numbered 20 has ever existed. The test table check
caught it, which is the argument for that check, and it caught the second one too.

Written without the `test/` prefix on purpose. The path check reads a backticked path as a claim that
the file exists, and in this sentence that claim is the opposite of the truth, so a bare path here
would be a false failure rather than a false pass.

DUPLICATION AND DATED PROSE

A move like this creates both, so both were dealt with rather than left tidy:

  - "What it looks like" was in the README and in docs/incident.md, which is 51 lines of psql
    transcript in two files on the same reader's path
  - the `statement_timestamp()` scheduling hazard was in two places. It is a fact about scheduling,
    so it is on the history page with the rest of scheduling
  - design-notes.md first restated four arguments that already had a home. It is now an index of
    every design argument and where it is made, plus the three with no page: the redaction pattern,
    the column order and the `search_path` pinning

The rule applied to the prose is that version history lives in this file. Four passages dated
themselves: the 0.15 window bounds, the 0.12 to 0.13 columns, "which took until 0.8 to get right",
and "0.4 keeps a history". Each now states the current behaviour and points here. Where the change
was a migration warning, such as `blocked_sessions_peak` having been one too high per sample, the
warning is kept, because a reader on an old release needs it.

VERIFIED

  - 409 tests pass on PostgreSQL 14, 15, 16, 17, 18 and 19beta4
  - all 17 upgrade paths converge on a fresh install
  - 203 documentation checks, up from 236. Fewer, because the checks that read the README now read
    the page each object and each test is documented on, and one new check covers every page at once
    where two used to cover the README alone
  - gitleaks clean on the staged tree and the history
  - no em-dashes and no en-dashes in any document
  - the version check fires when the README and the control file disagree, in both directions

The first two attempts at the 19beta4 run reported every file as having no plan, which reads exactly
like a failure in the extension. Both were the runner, and the first diagnosis was also wrong.

  - first guess: the container accepts connections while its init scripts are still running, so the
    suite ran against a database that was not finished. Waiting for a query rather than for the port
    did not help, which is what showed the first guess was wrong.
  - the actual cause: the runner mapped that version to image tag 19 rather than 19beta4, so no
    container ever started and pg_prove was reporting against nothing.

Set up by hand, 19beta4 passed throughout, which is what kept the wrong diagnosis looking plausible for
longer than it deserved. A symptom that reads like a product bug is worth assuming is the harness
until the harness has been read line by line. All six versions pass in one sweep.

NOT DONE

The non-public schema test's vacuity is still not proved. `test/22_schema_install.sql` asserts that
`lock_tree_sample()` cannot be reached unqualified from outside a private schema, and the planted
defect never reached the catalog, so the assertion has still never run against a defective function.
Its header says so.

The examples are still hand-maintained, which is item (e) and (f) of the corrections below and still
the reason the corrected figures can drift.

0.16: the README's factual errors, corrected, and two of them made unfixable by omission

The nine errors the review of 0.14 listed in the README, seven of them corrected here. Two were in
the Roadmap, which 1.0.1 rewrote, so they are already gone.

WHAT WAS WRONG, AND HOW IT WAS ESTABLISHED

  a  "log_lock_waits = on ... in postgresql.conf, then restart". Both are reloadable and
     neither needs a restart. Verified on PostgreSQL 18: `pg_settings.context` is `superuser` for
     both, not `postmaster`, and `pending_restart` is false. The README now says
     `SELECT pg_reload_conf()` and shows how to tell the two kinds of setting apart.

  b  `log_min_duration_statement = 0` "so the CONTEXT lines are there too". Not needed, and
     costly: it logs every statement the server runs. A deadlock is logged at ERROR and the DETAIL
     line names both processes with the statement each was running, so the text is already there.
     **Verified on PostgreSQL 16 with default settings** (`log_lock_waits=off`,
     `log_min_duration_statement=-1`): `pg_stat_database.deadlocks` went from 0 to 1 and the log
     entry named both statements. The recipe that works, and the reason it matters:

         begin; update dl ... id=1; select pg_sleep(1); update dl ... id=2; commit;

     in each of two sessions, with the ids swapped and the second starting 0.3s after the first.

     My own three attempts produced a counter of zero and an empty log, and the diagnosis is worth
     recording because it was not a logging difference: the background clients died before they
     reached the lock, so there was never a deadlock to log. Two session-scoped traps account for
     it. A `docker exec -d` does not keep a session alive across calls, so the lock went with the
     holder. And `UPDATE ... WHERE id = 1 SET id = 1` rewrites nothing, so it may never take a row
     lock worth deadlocking over. Both were fixed by holding both sessions inside one shell and by
     making each UPDATE genuinely change the value, and the change that actually mattered was the
     second one.

  c  "`pg_stat_reset_shared('db')` sets it to zero". That function does not accept `'db'` at all.
     Verified on PostgreSQL 18:
         ERROR:  unrecognized reset target: "db"
         HINT:  Target must be "archiver", "bgwriter", "checkpointer", "io",
                "recovery_prefetch", "slru", or "wal".
     `pg_stat_reset()` is the function that resets the current database's counters. And stats are
     also discarded after a crash, which is a second reason `counter_reset` exists; the README said
     only the first.

  d  `pg_stat_database.deadlocks` "present since PostgreSQL 13". Since 9.2. Harmless, and wrong.
     From the review, with the depesz link it cites.

  e  The intro example: the tree shows three waiters under pid 166, and
     `lock_tree_roots()` and `lock_tree_actions()` said it blocks 4. Now 3 in both places. This one
     is verifiable by counting the tree printed directly above the number, which is the only reason
     it is worth trusting a hand-maintained example at all.

  f  The replay example paired an `AccessExclusiveLock` waiter running `SELECT count(*)` with
     `AccessShareLock` waiters running `INSERT INTO audit`. Neither pairing is possible: a SELECT
     takes AccessShareLock and an INSERT takes RowExclusiveLock, and AccessExclusiveLock is DDL
     only. Corrected to match, and the correction is in the Objects table's own vocabulary rather
     than in a hand-maintained list.

  g  The test table stopped at `test/15_history_size.sql` while the text referred to files 16, 17 and 18.
     It was actually seven rows short: 16 through 22 are all absent. Added, each saying what the
     file pins down and why, including the two that exist because a first draft failed
     (`test/19` asserted on query plans and was demanding a worse plan; `test/17`'s expectations
     had been derived from the join under test).

  h  and i  Roadmap items, one of which said "Next" and then "Deliberately not planned" in the
     same entry. 1.0.1 rewrote the section and both are gone.

TWO LINT CHECKS ADDED, AND ONE OF THEM FOUND A REAL GAP IMMEDIATELY

  A test file on disk that the README test table does not mention is now a FAILURE. It was a note,
  and the note had been printing on every run, every day, to nobody: the review of 0.14 found
  files 16 to 18 missing from the table while the script said so quietly. A check that reports a
  real problem at a severity that gets ignored is worse than no check, because it teaches the reader
  that the output is not worth reading.

  And a function in the release that the Objects table does not mention. That one found
  `lock_tree_lines()` on its first run: the shared renderer behind `lock_tree_text()` and
  `lock_tree_text_short()`, present since 0.5, in neither the Objects table nor the stability
  statement. It is now in both, with the signature `pg_get_functiondef` actually reports, which has
  no DEFAULTs on either parameter, unlike the impression its name gives.

NOT DONE, AND IT IS THE INTERESTING ONE

The review's third suggestion was that examples marked as generated should be REGENERATED by
`make demo` / `make scenarios` and COMPARED, so an example cannot drift from real output. That is
the only fix for (e) and (f) that holds, because both are hand-maintained text and a person will
introduce the next one. Everything here corrects two instances; nothing stops a third.

It is not done because it is a real piece of work rather than a check: the examples live in
README.md, `make demo` writes to the terminal, and comparing them means deciding which examples are
meant to be generated, capturing them somewhere, and diffing on every run. `scripts/lint-docs.sh` is the
right place for it and it is a couple of evenings.

Meanwhile (e) and (f) are the two a reader is most likely to be misled by, and both were internal
contradictions or impossible pairings rather than opinion, so they were worth fixing on their own
terms rather than waiting.

Docs only: no SQL, no test and no version change. 409 tests green on PG 14 to 19beta4 and 236 doc
checks, up from 226.

## 1.0.1 (2026-10-05)

1.0.1: the 1.0.0 redaction leaked, and any role could switch it off

A patch release, and all three defects are in the feature 1.0.0 existed to deliver. Nothing moves the
v1.0.0 tag.

Every finding below was reproduced by running the shipped 1.0.0 function and the shipped 1.0.0
privileges, on PostgreSQL 18, rather than by reading them.

H1. THE REDACTION MISSED A REAL SCRAM VERIFIER, AND FOUR PASSWORD SHAPES

A real verifier is

    SCRAM-SHA-256$4096:<salt>$<StoredKey>:<ServerKey>

and 1.0.0's character class could not get past the 4096:, so the pattern failed and a verifier passed
to a function was stored whole. Both keys intact, in a table anyone with SELECT could read. The
iteration count and the colon between the keys are both load-bearing and 1.0.0's own test fixture had
neither, which is how it survived.

Also stored verbatim, all valid SQL that PostgreSQL accepts:

| Shape | Why 1.0.0 missed it |
|---|---|
| `PASSWORD $$x$$` | The tag class required at least one character, and the empty tag is the commonest dollar quote |
| `PASSWORD 'a literal with a newline'` | Matched to the last quote on the first line, and there is none |
| `PASSWORD 'x` with no closing quote | `pg_stat_activity` cuts the text at `track_activity_query_size`, 1 kB by default. Same failure |
| `PASSWORD U&'x'`, `PASSWORD /*c*/ 'x'`, `PASSWORD'x'` | Only `E?'` straight after whitespace was expected |

1.0.0's release notes said the pattern "cannot under-redact". It could. **Corrected in place in the
1.0.0 entry below**, with the reason, because a changelog is a document a reader believes.

The 1.0.1 pattern replaces from the opening of the literal to the END of the text rather than to the
last quote on the line, because a truncated statement has no closing quote to find. The literal may
open with `'`, `E'`, `U&'` or `$`, and whitespace and comments are allowed between `PASSWORD` and it.

That over-redacts the tail: `PASSWORD 'p', VALID UNTIL '2026-01-01'` loses the VALID UNTIL clause
too. The clauses that can follow a password are VALID UNTIL and IN ROLE, neither of which is what an
incident is diagnosed from, so that is the right side to err on. It is asserted in test/21 so it
cannot later be mistaken for a bug.

Two additions over the review's fix, both because a plausible name is not evidence:
`SCRAM-SHA-256(?:-PLUS)?` for the channel-binding variant, and `i` on the SCRAM and md5 patterns, since
1.0.0 matched only one case of each.

H2. ROWS SAMPLED BEFORE 1.0.0 STILL HELD THEIR PASSWORDS

1.0.0 changed how new rows are written and left every existing row alone. An upgraded database still
held every password its history had ever caught, until pruning removed them. The exposure 1.0.0's notes
describe was still present after the release that claimed to fix it.

1.0.1's update script scrubs them, limited to rows that could match so it does not rewrite the table:

```sql
SELECT count(*) FROM lock_tree_history
 WHERE query ~* '(password|scram-sha-256\$|md5[0-9a-f]{32})';
```

Run that first if the history is large. The scrub is one UPDATE inside the update script, so it is one
transaction holding a lock on the table, and a sampler writing to it waits for the duration.

**A dump taken before 1.0.1, and every physical backup taken before 1.0.1, still contains whatever the
history held.** This release cannot reach into a backup already written.

H3. ANY ROLE COULD SWITCH REDACTION OFF AND READ OTHER SESSIONS' QUERY TEXT

`lock_tree_sample()` is `SECURITY DEFINER` and was executable by `PUBLIC`, and it reads
`lock_tree.history_query` from the **caller's** session. A role holding nothing but `SELECT` on the
history could therefore:

    SET lock_tree.history_query = 'full';
    SELECT lock_tree_sample();

and read another session's blocked statement back out of the table, password included, even though
`pg_stat_activity` showed that same text to it as `<insufficient privilege>`. Reproduced on PostgreSQL
18 with a role that has no `pg_read_all_stats` at all.

1.0.1 revokes `EXECUTE` from `PUBLIC` on `lock_tree_sample()`. That is a behaviour change for anyone
relying on the old grant, and it is the right trade: a `SECURITY DEFINER` function that reads every
session's query text should not be callable by every role that can connect. The grant is not restored
for anyone on upgrade, deliberately, because reinstating it silently would put the hole back for
exactly the roles that had it. INSTALL.md says what the scheduling role needs.

**And the fresh install was missed, which `scripts/check-upgrade.sh` caught.** The revoke went into the update
script and not the release file, so a new install kept the hole this release exists to close. The
upgrade comparison reported the difference as an ACL mismatch on one function, which is exactly what it
is for.

M1. TWO CLAIMS IN THE 1.0.0 TEXT WERE WRONG

  "It cannot under-redact." False, and the reason is H1. Corrected in place in the 1.0.0 entry.

  "Copied into every backup." True of physical backups only. `pg_extension.extconfig` is empty, so
  `pg_dump` does not include the history today. The corrected wording is in the 1.0.0 entry, and the
  point matters beyond the wording: **dump policy was never the control for this exposure.** A base
  backup, a snapshot and a replica copy the table whatever is registered. Redaction on the way in is
  the control, which is why H1 and H2 are the fix and the dump decision is not.

M2. TWO DEFECTS IN scripts/check-upgrade.sh

  `FROM="0.12 0.16"` failed with "no upgrade path drifted on column position, but
  KNOWN_POSITION_DRIFT names...". A partial run can legitimately include no path that predates the
  drift, and the staleness check then failed a run that was entirely correct. The check now runs only
  when `FROM` is unset, and says why when it is skipped.

  `position only:` printed the drift list one item per line, which reads as several findings rather
  than one line of detail.

M3. A BROKEN SPLICE IN INSTALL.md

The grants section read "…and the three formatting helpers. / what is important enough to page someone,
which is not a decision an arbitrary role should make. and become usable once the view is readable."
Half a sentence from one paragraph pasted over the start of the next. Repaired, and `lock_tree_sample()`
removed from the list of PUBLIC-executable functions so the two paragraphs no longer contradict.

THE PG_DUMP DECISION, MADE AND PINNED

Register none of the three tables, and say so. That is what ships today, so it costs no code:

| Table | Dump? | Why |
|---|---|---|
| `lock_tree_history` | No | Grows without bound and holds query text. A restore usually lands on a different server, where its pids and timestamps describe nothing. |
| `lock_tree_alert` | No | Hysteresis keyed to roots that existed on the source. Restored, it would suppress the first real alert on the target. |
| `lock_tree_deadlock` | No | A counter baseline. On the target `pg_stat_database.deadlocks` starts again, so the first sample would always record a `counter_reset`. |

Two pins: three assertions in test/02, and a section in INSTALL.md. Writing the pin nearly went wrong
in a way worth recording, because a review suggested

    SELECT ok((SELECT extconfig FROM pg_extension WHERE extname = 'pg_lock_tree') IS NULL, ...)

which is right, and a companion query against **`pg_extension_config_dump`**, which does not exist as a
relation. It is a FUNCTION that registers a table. A name that reads like a catalog table is not one,
and querying it fails with "relation does not exist".

## A stability statement, and a roadmap that is not stale

Both are new in this release, because 1.0.0 shipped a promise it never made explicit.

**Stability** ([docs/reference.md](docs/reference.md#stability-from-100)) names the functions whose names, arguments and
output column names and order are fixed, and lists what is not: the three formatting helpers, **table
column order**, what `lock_tree_redact()` removes, and `lock_tree_alert`'s columns. Two of those follow
from evidence rather than taste. Column order is not stable because `scripts/check-upgrade.sh` proved it
cannot be, and the statement says so rather than leaving a reader to assume otherwise. Redaction output
is not stable because a patch release widening it is a fix, not a break, and 1.0.1 is the example.

**Roadmap** ([docs/roadmap.md](docs/roadmap.md)) rewritten. The previous one was written at 0.12 and led with
work that shipped in 0.12, and had two items that had gone stale in opposite directions: a
partitioning note whose replacement shipped in 0.11, and a cross-database item written as though it
were next. The new one leads with the two things that are actually next, separates what is not planned
from what is merely unanswered, and records what is done so the section is a record rather than a wish
list.

## Three bugs in this project's own tooling, found while fixing the above

  `scripts/lint-docs.sh` found the newest release script with a pattern requiring EXACTLY two version
    components. The moment the version became 1.0.0 it matched nothing, `ls | grep` yielded an empty
    string, and the linter exited 2 saying a release script was missing, about a file that was sitting
    right there. A linter that goes blind on the project's own version numbering is worse than no
    linter, because every check before it passes first.

  The same linter counted assertions with `grep -c`, which counts LINES, and did not strip `--`
    comments, so a test file documenting its own shape by naming an assertion had that comment counted
    as one. Both were found the same way: a plan of 34 and a count of 33, where the server said 34 ran.
    The count is now of call occurrences with comments stripped, and when call sites still fall short
    of the plan it is a note rather than a failure, because an assertion inside a helper called
    several times legitimately emits more lines than it has call sites. More calls than the plan stays
    a failure: a plan is an upper bound.

  The suppression for detect-secrets took three attempts to place, and every wrong one is a trap worth
    naming. The token it matches is the literal `# pragma: allowlist-secret`. Written as
    `-- pragma:` it is a SQL comment the scanner does not recognise, and the finding stands. Appended
    to the end of the SQL statement BEFORE the semicolon, `#` is not a comment introducer in SQL, so
    psql parsed the pragma as the tail of the expression and the file ran 19 assertions instead of 34:
    a suppression for a scanner changed the code it was scanning. On its own comment line it is
    ignored, because detect-secrets 1.5.0 does not look back a line. What works is one long line
    ending in `;  -- # pragma: allowlist-secret`: a comment to psql, the pragma to the scanner, and
    neither able to affect the other.

  Three files named after test output reached 0.16 and 1.0.0, their filenames being the contents of a
    loop variable in an unquoted shell redirect. They were nearly missed because the first check for
    them used `git ls-files` inside a `find | while read` loop, and git consumed the loop's stdin, so
    the check reported three lines that looked like filenames and were not. .gitignore now excludes
    output-shaped names.

## The v1.0.0 TAG WAS RE-POINTED, AND CLONES THAT FETCHED IT STILL HAVE IT

`git push --tags` ran in the same command as a commit the pre-commit hook rejected, so for a few
minutes the remote `v1.0.0` pointed at 0.16's commit, which does not contain the redaction. A tag
claiming a security fix it did not contain. It was deleted and recreated, minutes old, and `main` was
left at the follow-up commit rather than the tag being moved onto it.

    v1.0.0 now points at badc4d7. The earlier tag pointed at fc92828.

**`git fetch` does not overwrite an existing tag.** If you fetched v1.0.0 while it was wrong:

    git fetch --tags --force origin

and check `git rev-parse v1.0.0^{commit}` gives `badc4d7`. The fix for the cause is in the review's
section 5 and is worth repeating: push a named tag only after checking it, and never chain a
`--tags` push after a commit in a line that does not stop on failure.

## What is not in this release

  A non-public schema install test. The last correctness gap from the 0.14 plan, and the one thing
    `lock_tree_sample()` and `lock_tree_redact()` both pinning `search_path = pg_catalog` makes
    worth having: an unqualified sibling reference is exactly what would break. One matrix case.

  The README split and the nine factual corrections. Untouched in this release, and the README still
    contains them, three of which were reproduced on PostgreSQL 16.

  Whole-window `lock_tree_duration()`. Still the slowest read in the extension, and now the first
    roadmap item, because 0.15 and 0.16 both left it there.

398 tests green on PG 14 to 19beta4, up from 361. All 17 upgrade paths to 1.0.1 match a fresh install,
with the one unfixable difference classified and checked in both directions. test/21 is proven
non-vacuous: 9 failures against the v1.0.0 tag, 34 of 34 here.

## 1.0.0 (2026-10-05)

1.0.0: credentials stop reaching the history, and upgrade paths stop being invisible

Nothing in this release changes a result you would query for. Two of the three things it does are
about things that were wrong in ways no test could see.

THE REDACTION, WHICH IS THE POINT

lock_tree_history keeps the first 300 characters of every blocked session's query. A blocked
`ALTER ROLE app PASSWORD 'hunter2'` is a blocked query. Up to 0.16 it sat in that table, in full,
until it aged out, readable by anyone with SELECT on the history, and copied into every backup of the
database. It is not a secret that leaked by accident; it is the server doing exactly what it was
asked, and storing the result.

lock_tree_sample() now runs the text through lock_tree_redact() first. Redaction happens BEFORE the
300 character truncation, so a password beginning before the cut is still caught rather than being
left as a prefix of itself.

  lock_tree.history_query    redacted   strip credentials            the default
                             none       store NULL
                             full       store the query verbatim

There is no C code in this extension, so the setting is a placeholder GUC with no declared default
and no SHOW ALL entry until something sets it, which is why lock_tree_sample() coalesces it and why
an unrecognised value redacts rather than leaking. Set it per session, or per database with
ALTER DATABASE mydb SET lock_tree.history_query = 'full'.

WHAT IS STRIPPED: the literal after PASSWORD in CREATE/ALTER ROLE, USER or GROUP in all three quoting
styles; SCRAM-SHA-256 verifiers; md5 hashes. Connection URLs carrying a password are deliberately NOT stripped, because
that is a real exposure and also a perfectly ordinary thing to have in an ad-hoc query, and guessing
at your data is not the right default.

Neither occurrence of that example is written out in full here or in the SQL. A documentation example
**CORRECTED IN 1.0.1: the claim below that this ends up "copied into every backup" is true of
PHYSICAL backups only.** `pg_extension.extconfig` is empty, so `pg_dump` does not include
`lock_tree_history` today, and the 1.0.1 changelog records the decision not to register it. A base
backup, a filesystem snapshot and a streaming replica copy the table whatever is registered, so dump
policy was never the control for this exposure; redaction on the way in is, which is why fixing it
was the work and the dump decision was not.

of the form it is easy to write, in a file this project scans for credentials, is a false positive on
every commit, and a suppression added for prose is a suppression that teaches the next reader that
suppressions are for prose.

THE COST, STATED PLAINLY: two statements differing only in a password now group as ONE row in
lock_tree_incidents() and lock_tree_history_statements(), where before they were two. That is
arguably the better answer, since the password is not what distinguishes the incident, but it is a
behaviour change.

Three of the ten redaction cases were real bugs in the first three versions of the regexes, and all
three were found by running them rather than by reading them:

  E'a\'b'        matched as E'a\' leaving a bare b' behind. Inside an E-string the escaped quote is
                 indistinguishable from a terminator to a regular expression. It now matches to the
                 last quote on the line, which over-redacts `PASSWORD 'p', VALID UNTIL '2026-01-01'`.
                 A cosmetic loss.

                 **CORRECTED IN 1.0.1: the sentence here used to end "and it cannot under-redact".
                 That was false.** A real SCRAM verifier, `SCRAM-SHA-256$4096:<salt>$<key>:<key>`, has
                 a colon after the iteration count that this pattern's character class could not get
                 past, and the fixture above had no iteration count, so the test could not have shown
                 it. Four more shapes leaked too. 1.0.1 closes all of them and the claim is left
                 standing as a correction rather than quietly edited out, because the reason it was
                 believed is worth seeing.
  SCRAM          the first pattern ran to the end of the statement and left the bracket dangling; the
                 second stopped after the salt and left the stored key exposed, which is half the
                 credential and still verifies a password attempt. Both segments go now.
  the md5 case   the FIXTURE had 31 hex digits, so the function was right and the test was wrong. A
                 redaction test that passes for the wrong reason is worse than none, and the only way
                 to tell was to count.

UPGRADE PATHS, AND scripts/check-upgrade.sh

Every upgrade path to 1.0.0 now ends in exactly the same objects as a fresh install, and that is
checked rather than asserted. The script was contributed with the review and earned its place
immediately: it found four differences on the first run, and THREE OF THE FOUR WERE THE FRESH INSTALL
BEING WRONG, which is the worse direction, since a fresh install is what most people have.

  lock_tree_history.query_id had no COMMENT ON COLUMN in any release file up to 0.16, though the 0.7
    update script set one. Every fresh install had an uncommented column; every upgraded database had
    a commented one.
  COMMENT ON TABLE lock_tree_history was a version behind on every path predating 0.12.
  lock_tree_summary() had lost three lines of explanatory comment, added in 0.8, on paths that did not
    go through 0.12.
  COMMENT ON FUNCTION lock_tree_notify_resolved() said "give both the same arguments" where the
    release file says "use the same arguments".

None of these is visible from inside one database. Comparing an upgraded install to a fresh one is
the only thing that sees them, which is the whole argument for the script.

The one difference that CANNOT be fixed is column position, and it is now a named, checked exception
rather than an unknown failure. ALTER TABLE ADD COLUMN appends, so root_object, added in 0.8, lands at
the end of lock_tree_alert and lock_tree_history on any database older than 0.8 and displaces what was
declared after it; in lock_tree_history the two late columns were also added in the opposite order to
the release file, so query_id and root_object are transposed as well. Rebuilding lock_tree_history to
reorder it would need twice the disk and hold ACCESS EXCLUSIVE for the length of the copy, which is a
worse outcome than a column order nobody relies on: the interface is the view, which names its
columns.

The exception list is checked in BOTH directions. A path drifting on a column not named in it fails,
and a run where no path drifts on the named ones also fails, because that means the source order
changed and the list has become a lie.

Two bugs in the script itself are worth recording, because both produced confident nonsense. The
position join was keyed on the table name alone, which cross-joins every column of a table against
every other column of it and reported sixteen columns as drifted, among them lock_tree.path, which is
a view column and cannot drift. And the span extractor for the update script did not know about
CREATE INDEX, so the span for lock_tree_redact ran past one and swallowed it, and every upgrade path
died with 'relation lock_tree_history_application_idx already exists'.

WHAT IS NOT IN THIS RELEASE

Four things from the review are not here, and none of them is because they were judged unimportant.

A pgTAP file pinning the redaction. The function itself is verified: ten cases by hand, run against
the real server, three of which found real bugs. The test file reached the point where seventeen
assertions passed and one statement still failed, and it was deleted rather than shipped in that
state. What it cost is worth recording, because every failure was the same trap seen four ways: a
psql \gset substitutes a value UNQUOTED, so a boolean arrives as a bare t, a "char" column arrives as a
bare i, and a function definition arrives as the bare words CREATE OR REPLACE FUNCTION, and SQL reads
each as a column name. The rule that survives all of them is that nothing but a number goes through
\gset. The file should be written that way from the first line.

The pg_dump decision. Extension tables are not dumped unless registered with
pg_extension_config_dump, and no decision has been made or tested here.

The README split into a short README plus docs/, and the nine factual corrections the review lists,
three of which were reproduced on PostgreSQL 16. The README is unchanged in this release and still
contains them.

A non-public schema install test, and the stability statement for the ~25 functions that 1.0 is
supposed to promise. Both are 1.0 business and neither is done.

361 tests green on PG 14 to 19beta4, unchanged in count. All 16 upgrade paths to 1.0.0 match a fresh
install, with the one unfixable difference classified and checked in both directions.

THE SETTING, OBSERVED IN ALL SIX STATES

  (unset)  ALTER ROLE app PASSWORD '<redacted>'
  full     ALTER ROLE app PASSWORD 'secret2'
  none     NULL
  typo     ALTER ROLE app PASSWORD '<redacted>'
  FULL     ALTER ROLE app PASSWORD '<redacted>'
  empty    ALTER ROLE app PASSWORD '<redacted>'

Three of those six are the interesting ones. 'typo' and 'FULL' both redact, so a misspelling and a
wrong case fail in the safe direction, and '' redacts rather than behaving as unset-and-therefore-
verbatim. That is the whole design of the setting: the only direction an unrecognised value is
allowed to fail in is the one that does not store the password.

Checked against the expression lifted out of lock_tree_sample()'s body rather than a reimplementation
of it, so if the function changes, this stops describing what the function does.

AND ONE LINTER BUG THIS FOUND

scripts/lint-docs.sh found the newest release script with the pattern
^pg_lock_tree--[0-9]+\.[0-9]+\.sql$, which requires EXACTLY two version components. The moment the
version became 1.0.0 it matched nothing, `ls | grep` yielded an empty string, and the linter exited 2
saying "no release script matching pg_lock_tree--X.Y.sql found" about a file that was sitting right
there. A linter that goes blind on the project's own version numbering is worse than no linter,
because the checks before it all pass first and the failure arrives as a missing file.

## 0.16 (2026-10-05)

0.16: an index by measurement, query_id on the live view, and the grants a monitoring role needs

Findings 3, 4 and 5 of the review that 0.15 answered part of. No behaviour change anywhere except the
two objects named below, and one column appended.

AN INDEX, CHOSEN BY MEASUREMENT RATHER THAN BY TASTE

Three candidates were tried against the same seven day 1.2 million row fixture, each on its own, whole
window lock_tree_duration() and lock_tree_duration_by_application() before and after:

    no extra index                                    2000 ms   2634 ms
    (application_name, sampled_at) WHERE depth = 0     1651 ms   2002 ms   1888 kB
    (sampled_at)            WHERE depth = 0            1750 ms   2214 ms   1344 kB
    (root_pid, sampled_at)  WHERE depth > 0            1701 ms   2501 ms   9744 kB

The first wins: 17% and 24% for 1.9 MB, which is 0.7% of the table. The last costs five times the
space for no gain on the application figure, which is how you can tell the root-to-waiter join was
never the expensive side. The second is smaller but dominated on both reads.

Partial rather than full, because the query that wants it filters on depth = 0, which is about one row
in twenty. A full index would carry twenty times the entries to serve the same twenty.

The write path was measured too, since this index is on the hot path and lock_tree_sample() inserts a
row per blocked session. One sample of 20 rows took 0.8 ms without the index and 0.7 ms with it, which
is noise: the partial predicate puts one index entry per sample in it rather than twenty.

WHY AN INDEX AT ALL, GIVEN 0.15. 0.15 turned the window bound into an Index Cond, which took the one
hour window to 12 ms and left the whole window read as the only slow path. This is what helps that one.
The remaining cost there is real work over 60,481 instants and 1.2 million rows, and no index removes
it.

query_id ON THE LIVE VIEW

Appending is the only change CREATE OR REPLACE VIEW permits to a view, which is exactly what this is.
Until now query_id was on lock_tree_replay() and not on lock_tree, so the tree in front of you could
not be joined to the history behind you on the one column both are keyed by. 0.14's changelog noted
the asymmetry rather than fixing it.

`NULL` on waiters, always, and that is not an omission: a query blocked on a lock has no query_id for
as long as it is blocked and only gains one when it completes. The root is the opposite. Same rule the
history follows, so the two line up.

Two things about implementing it that cost time. The act CTE has to PROJECT query_id as well as the
final SELECT selecting it, and forgetting that gives `ERROR: column a.query_id does not exist` with a
hint suggesting `a.query`, which is about as close to actively misleading as a helpful message gets.
And `pg_stat_activity.query_id` exists from PostgreSQL 14, which is this extension's floor, so there
is no version guard to write and therefore none.

THE GRANTS A MONITORING ROLE NEEDS, WHICH WERE INCOMPLETE

Found by setting up the documented grants and calling everything. The result was not what the
documentation implied:

  work with only SELECT on lock_tree
      lock_tree, lock_tree_text(), lock_tree_summary(), lock_tree_wide(), lock_tree_roots(),
      lock_tree_actions(), lock_tree_command(), lock_tree_replay_samples, lock_tree_deadlocks(),
      lock_tree_history_size(), lock_tree_notify()

  refused with "permission denied for table lock_tree_history"
      lock_tree_replay(), lock_tree_replay_text(), lock_tree_incidents(),
      lock_tree_sampling_advice(), lock_tree_duration(), lock_tree_duration_by_application(),
      lock_tree_history_statements()

INSTALL.md gave two grants and said that was it. It now gives the third, names all seven, and says
why the error names a table rather than a function.

The extension does not resolve this by making them SECURITY DEFINER, and should not. The history
holds the first 300 characters of blocked queries, which is application data, and a definer function
would hand it to every role with EXECUTE on it, which is PUBLIC by default. If that text is not
something the monitoring role may see, the answer is not to grant it and not to deny it, but to leave
lock_tree_sample() unscheduled so there is no history to read.

ONE INCONSISTENCY, STATED RATHER THAN FIXED

lock_tree_replay_samples is a VIEW over the same table, and a view runs with the DEFINDER's rights in
PostgreSQL, so a role with SELECT on the view reads the table underneath it with no grant at all.
That is a partial leak: it exposes the shape of each sample and the application names and query ids at
the head, but NOT the query text, which is the part worth protecting. It is not changed here because
`security_invoker` on a view needs PostgreSQL 15 and this extension supports 14.

It is now written down rather than left to be discovered by whoever calls it first.

WHAT IS NOT IN THIS RELEASE

A pgTAP file pinning the grant behaviour, which is where most of the effort went and where I stopped.
`test/20` grew to 300 lines and the dblink batching inside it took five attempts to get right, because
each attempt was a new way for the batches to be mismatched: a \gset label swapped, a loop lost, a role
that needed LOGIN, and DROP ROLE refused because a grant still pointed at it. Each failure was real and
each was mine.

Deleting it is the right call rather than shipping it half-working. The substance of finding 5 is the
documentation, which is correct and does not need a test to be true, and the privilege facts it rests
on were established by running them, which is recorded above and in INSTALL.md.

The test worth writing later is much smaller than the one I started: assert the privilege matrix with
has_table_privilege and has_function_privilege rather than executing seventeen statements through
dblink, and execute exactly one query as the role to prove the matrix means what it says.

test/18's set-difference assertion for the columns replay has that lock_tree does not now reads
`sampled_at` rather than `query_id, sampled_at`, which is the point of writing it as a set difference:
it is what noticed the asymmetry. A hardcoded list would have needed editing and might not have been
noticed at all.

Also fixed in the test runner used for these releases, which never reset its exit status between files,
so one failure reported every LATER file as failed too. The count was never wrong, only the list of
blame.

361 tests green on PG 14 to 19beta4, unchanged in count: this release adds objects and documentation
rather than assertions. demo, check-install, check-alert in both modes, and check-deadlock all pass.

## 0.15 (2026-10-05)

0.15: the read side stops reading the whole table

Two performance defects, one correctness defect the first of them exposed, and a benchmark so the
numbers can be re-checked instead of taken on trust.

THE DEFECTS

Fifteen window bounds on a stored column used clock_timestamp(). It is VOLATILE, and the planner
cannot make a volatile expression an index bound, so every one of them silently degraded from a seek
into a filter over the entire index:

    sampled_at >= clock_timestamp()     - interval '1 hour'
      Index Only Scan, Filter, 165740 rows removed,  18.5 ms
    sampled_at >= statement_timestamp() - interval '1 hour'
      Index Only Scan, Index Cond,                      0.777 ms

Same index, same query, same rows. The cost scaled with the size of the WHOLE history rather than
with the window asked for, which is the wrong way round for something a dashboard runs.

statement_timestamp() is STABLE, so it becomes an Index Cond, and it is constant for the statement,
so there is no consistency argument against it either.

Measured on a seven day history of 1.2 million rows, 264 MB:

                                    0.14        0.15
    lock_tree_duration(1ms)         980 ms      78 ms
    lock_tree_duration_by_app(1ms) 1001 ms      75 ms
    lock_tree_history_statements(1ms) 198 ms   0.3 ms
    lock_tree_replay(one sample)     987 ms     0.3 ms

The whole-window figures move much less, 3366 to 2606 ms for lock_tree_duration(), because a seven
day window legitimately touches 60,481 instants and 1.2 million rows. That work is real and no index
removes it. It is still the slowest read path in the extension and it remains the obvious next thing
to look at.

THE THREE clock_timestamp() USES IN THE LIVE VIEW ARE NOT CHANGED

They compute wait_age, xact_age and state_age, which are genuinely per-row instants of now.
Replacing those wholesale would be the obvious and wrong move, and test/19 asserts both halves: that
the pattern appears nowhere in any windowed function, and that it still appears exactly three times
in lock_tree with statement_timestamp() appearing nowhere in it.

lock_tree_replay() found its sample by computing the distance to every row and sorting. 987 ms to
replay one sample out of 1.2 million, against 0.556 ms for two index seeks: max(sampled_at) under the
target, then min(sampled_at) over it, then the nearer of the two. It had been written that way to
get around PostgreSQL refusing to let a SELECT DISTINCT order by an expression outside its select
list, and the way round that restriction was worse than the restriction.

THE CORRECTNESS FIX, WHICH THE ABOVE EXPOSED RATHER THAN CAUSED

lock_tree_duration() and lock_tree_duration_by_application() counted the ROOT among its own waiters,
so blocked_sessions_peak and sessions_total came out one too high per sample. A root row carries its
own pid in root_pid, so the root-to-waiter join matched every root to itself:

    a root with two waiters behind it reported blocked_sessions_peak = 3

Fixed by requiring w.depth > 0 in the join.

It survived two releases because test/17 computed its expected peak with the SAME self-matching
join, so the test agreed with the bug and passed. An expectation derived from the expression under
test is not an expectation. test/19's fixture is built from depth values directly, never from a join,
and it is what caught this on its first run.

FOUR BUGS IN THE UPDATE SCRIPT, NONE OF WHICH A GREEN TEST WOULD HAVE CAUGHT

The 0.14 to 0.15 update replaces nine objects. Getting that list right took four attempts, and every
mistake left the script looking complete:

  span extraction by SUBSTRING rather than by name. 'lock_tree_prune' is a substring of
    'lock_tree_prune_alerts' and 'lock_tree_replay' of 'lock_tree_replay_samples', so the script
    replaced prune_alerts twice and the samples VIEW, and applied NEITHER lock_tree_prune nor the
    replay rewrite.

  slicing the header on the substring 'CREATE OR REPLACE', which also occurs in the header's own
    prose. The comment was cut in half and the server refused with "unterminated /* comment".

  asserting the file ended in a semicolon, which it does not: a span runs to the next CREATE and
    so absorbs the prose comment block introducing that object. Valid SQL, and a wrong assertion.

  and then rebuilding the header from the already-truncated file, which cannot work.

What caught all four was comparing md5(pg_get_functiondef) for every function on an updated 0.14
against a fresh 0.15 install. Identical is the only acceptable answer, and it is now the check.
Install-from-tag would have passed regardless: a fresh install reads pg_lock_tree--0.15.sql and never
looks at the update path.

Also fixed there, and worth writing down: pg_proc holds AGGREGATES as well as functions, and
pg_get_functiondef raises '"array_agg" is an aggregate function' on one. Any query walking pg_proc
without filtering on prokind has to cope with that.

scripts/bench-history.sh

A number in a changelog is a claim nobody can check in eighteen months, so the claims above are now
measurable. It builds a fixture of a stated shape, times every read function, and checks the two
structural facts. It refuses to run without --force because it truncates the history, and says so on
every run rather than relying on you having read the header.

The structural checks were verified NON-VACUOUS: run against the v0.14 tag, both of the checks that
discriminate FAIL, with the old plans printed. One of the three passes on 0.14 as well and is labelled
as not being evidence. The first version of that check grepped for 'Aggregate|max(|min(', which
matches every plan in the extension.

The plan assertions are in the script rather than in a test file, and that is deliberate. The first
draft of test/19 asserted that five query plans used an Index Cond, and it failed CORRECTLY: on a six
hundred row fixture a sequential scan is cheaper and the planner is right to choose it. The
assertion was not detecting the bug, it was demanding a worse plan. Plan shape also depends on table
size and planner version, so it does not belong in a test that has to pass on six PostgreSQL
versions. test/19 asserts the SOURCE, which is deterministic, and test/19 needs no dblink at all.

test/19_index_usage.sql, 15 assertions.
361 tests green on PG 14 to 19beta4; the 0.14 to 0.15 update verified by catalog diff against a fresh
install; the full 0.2 to 0.15 chain; demo, check-install, check-alert in both modes, check-deadlock,
and bench-history on both 0.14 and 0.15.

## 0.14 (2026-10-05)

0.14: replay, so the history can be looked at rather than only queried

Everything in the extension until now answers questions about the present, or about totals over a
window. lock_tree_duration() can say which application cost the most and lock_tree_incidents() can
say when, but none of them can show the SHAPE of an incident that has ended: sixty sessions behind
one idle-in-transaction root at depth three, or five independent roots at once. That shape is what
you remember three days later and cannot get back, because it existed only as one row per session in
lock_tree_history with nothing to render it.

  lock_tree_replay_samples (view)   one row per sample: when, how wide, how deep, who was at the head
  lock_tree_replay(as_of)           the rows at the nearest past sample
  lock_tree_replay_text(as_of, w)   the same, indented, in the live renderer's layout

as_of IS A TARGET, NOT AN EXACT KEY

The sample nearest it is used, and sampled_at is the first column of every row, so what you actually
got is visible rather than assumed. Getting this wrong would silently replay a moment the reader did
not ask for. A target between two samples picks the closer one; NULL means the most recent. test/18
asserts the choice is the NEARER of two, because an assertion that only checks "one sample came
back" would pass if it always picked the latest.

NINE COLUMNS OF lock_tree ARE NOT HERE, and that is the honest part

  path, blocked_by   not reconstructible. The history stores one row per session, not the edge
                     between them, so nothing says which depth-1 session a depth-2 session was
                     actually behind. Anything derived from path goes with it.
  usename, datname, client_addr, wait_event_type, wait_event, xact_age, state_age
                    were never recorded. Adding them now would widen the history for every future
                    sample on every database, and would not retroactively supply the past.

test/18 asserts this list BY NAME against the live view rather than by count, because "which nine"
is the part a reader needs and a count would not say it. The comparison is derived from
pg_attribute for the view and from information_schema.parameters for the function.

TWO COLUMNS ARE NEW, AND ONE OF THEM IS NOT ABOUT REPLAY

sampled_at, so you can see which sample you got. And query_id, which lock_tree does not carry at
all. I wrote the assertion expecting one new column and it reported two, which is how I noticed that
the live view cannot be joined to the history on query_id even though the whole duration family is
keyed on it. Not fixed here: adding query_id to a view that reads pg_stat_activity would mean a
second source for it, and that belongs with whatever else the live view is missing.

WAITING_FOR READS BACK SCHEMA-QUALIFIED, AND THAT IS BETTER

  lock_tree.waiting_for           AccessShareLock on ledger
  lock_tree_history.waiting_for   AccessShareLock on public.ledger

Found by rendering a replay next to the live tree and noticing the difference. lock_tree_sample() is
SECURITY DEFINER SET search_path = pg_catalog, so inside it regclass cannot resolve a relation in
public and the name renders qualified. The live view is read with the caller's search_path, so it
renders unqualified, which is the path-dependent rendering this extension already documents as
cosmetic.

The history's rendering is the stable one: the same lock reads the same way in every row forever,
whatever the reader's search_path was. A replay that said "ledger" in one sample and "public.ledger"
in the next would be worse. Pinned by test/18, which asserts every history row matching a relation
name is qualified.

THE PARAMETER IS NAMED as_of, NOT at

PostgreSQL resolves a bare `at` against the function's own RETURNS TABLE row type rather than
against the argument, and the failure is "missing FROM-clause entry for table lock_tree_replay". A
parameter whose name is not one of the output columns has no such shadowing. as_of also says what
the argument is for.

The nearest-sample CTE also had to lose its DISTINCT: PostgreSQL will not let a SELECT DISTINCT
order by an expression that is not in its select list, and DISTINCT is unnecessary anyway. Ordering
by (distance, instant) and taking one row returns a single instant however many sessions it held.

FOUR MORE OF MY OWN TEST BUGS, ALL FOUND BY THIS FILE FAILING

  has_table on a view. It is a VIEW, so has_view.

  An array \gset variable interpolates as a bare {a,b}, which is not a SQL token, and a joined list
    as a bare "a, b, c". Both now go through quote_literal() in the query, which is the only place
    this can be fixed. And once they are quoted literals, is() still cannot compare them, because two
    untyped strings give "could not determine polymorphic type": both sides need ::text.

  Three boolean \gset variables. psql interpolates a boolean as a bare t, so ok(t::text = 't', ...)
    read that t as a COLUMN. Counted the exceptions instead.

  Timestamps interpolate raw too, so :picked::timestamptz became
    "2026-10-05 00:12:21.625699+00::timestamptz" and was a syntax error at "00".

  RETURNS SETOF text yields a scalar column whose name appears in the header but is not addressable,
    so t.lock_tree_replay_text does not resolve. A positional alias, AS t(line), does.

  information_schema reports a function as lock_tree_replay_33698, OID-disambiguated, not
    lock_tree_replay. Equality on the bare name returned nothing, so the column comparison was 18
    against 1 and reported every column missing. The regex ^lock_tree_replay_[0-9]+$ matches this
    function and not lock_tree_replay_text, which LIKE on the bare name would also have matched.

And one design point the samples view settled: applications in it is FILTERed to root rows, because
a waiter's application_name is not who was blocking anyone. test/18 asserts that separately from the
applications present in the whole replay, since the two are different questions.

test/18_replay.sql, 33 assertions.
347 tests green on PG 14 to 19beta4; all eight scenarios; the 0.13 -> 0.14 update and the full
0.2 -> 0.14 chain with the new test run against the walked-up database; demo, check-install,
check-alert in both modes, and check-deadlock.

## 0.13 (2026-10-05)

0.13: the aggregation a page actually needs

Three columns 0.12 could not get right, and the aggregation that answers the question a page asks.

### The bug: a root's identity and the waits it caused are on different rows

0.12's lock_tree_duration() reported three columns that could not be right. query_id is on the root
row. wait_age is on the waiter's. The 0.12 aggregates grouped by query_id and read wait_age off
those same rows, so:

| | 0.12 returned | why |
|---|---|---|
| longest_wait | always NULL | the rows carrying a query_id carry no wait on them |
| blocked_sessions_peak | always 1 | it counted ROOT rows per query per sample, and there is exactly one root row per query per sample |
| sessions_total | a second copy of samples | that same 1, summed over the instants |

Measured on a root blocking three sessions across three samples: 0.12 reported
blocked_sessions_peak = 1, sessions_total = 3, longest_wait = NULL.

One join fixes all three, the root rows of a sample matched to the waiter rows of the SAME sample on
root_pid and root_object. The object is part of the match for the same reason it is half of
lock_tree_alert's primary key: pid 0 is every prepared transaction at once, so matching on pid alone
would credit one prepared root's waiters to another.

Three columns, three column names, three documented meanings, all unchanged. They now return what
the documentation has always said they return.

### lock_tree_duration_by_application(since interval DEFAULT '7 days')

NOT lock_tree_duration() summed by application, and the difference is the whole point.

A batch job holding the queue for ten minutes will hand the queue from one statement to another
while it does it, because that is what a fixed script does. Say its statement 1 is the root at t0 and
its statement 2 is the root at t1:

    per query         both gaps DISCARDED: neither statement was the root at both ends
    per application   the gap COUNTS: the application was holding the queue at both ends

So summing the per-query figures reports the time an application spent blocking MINUS every
handover. Measured on a six-sample incident with one handover: the per-query sum was 4.028 seconds
where the application had actually held the queue for 15.368. A service that blocked forty sessions
for a quarter of an hour can be reported as having cost two seconds, and nobody notices, because the
number is small and plausible.

That is why the gap arithmetic is done again on (sampled_at, application_name) rather than
aggregating the per-query output. Everything else is identical, including the same conservatism: a
gap where the APPLICATION was not at the far end is discarded, and the interval after the last sample
is never counted.

An empty application_name is reported as its own row rather than filtered. A blocker that never
called SET application_name is one of the findings you are looking for, and dropping the row would
hide exactly the thing worth noticing.

### The two figures are not always ordered the same way

query_id identifies a STATEMENT, not who ran it, so two services running identical text share one
query_id. That inverts the comparison, and the README explains both directions:

  a handover between DIFFERENT statements inside one application: per-application is LARGER, because
    the per-query rule discarded the handover gap

  the SAME statement handed between two applications: per-query is LARGER, because the statement is
    identical on both sides so every gap has it at both ends, while the per-application rule discards
    that gap as attributable to neither service

Neither is wrong. test/17 pins both directions, because a test that only pinned the first would
have let the second look like a bug.

### WHY CREATE OR REPLACE AND NOT DROP

The signature and every column type are unchanged, so CREATE OR REPLACE FUNCTION is permitted: the
restriction is on changing a return type, not on changing a body. It also keeps the OID, which keeps
GRANT EXECUTE ON FUNCTION lock_tree_duration(interval). Verified: a role granted EXECUTE before
ALTER EXTENSION ... UPDATE still has it after. DROP and CREATE would have silently revoked an
operator's grant on a function that did not change shape, which is a worse failure than the bug being
fixed.

Nothing is dropped, no view is re-created and no rewrite lock is taken.

### check-alert.sh --explain now explains a cleared payload

0.12 added the resolution notice but left --explain reading it as an onset, which printed "Run these,
in this order" and pg_terminate_backend on a pid that had already gone. It now dispatches on the
event key and explains the two differently on purpose: an alerting payload is a question and the
output is what to run; a cleared payload is a statement about the past and the useful output is what
the incident WAS, plus five queries for looking it up.

The alerting branch is unchanged apart from one added line reporting the event, so a payload with no
event key at all (everything sent before 0.12) still explains as an onset, which is the only place
in the script where an absent key is read as a present one.

Two bugs in the generated SQL, found by executing it rather than reading it:

  json.dumps emits DOUBLE quotes, which PostgreSQL reads as an identifier, so every query it
    produced was a syntax error waiting to be pasted. Replaced with a sql_str helper that emits
    single quotes and doubles any inside. Verified by running all five generated statements.

  FROM lock_tree_incidents(), unnest(applications) AS u names the TABLE u, not a column u, so
    GROUP BY u failed. The column alias AS u(application) is what makes it a column.

### A test bug that was an arithmetic bug

The 0.12 test asserted sum(gaps) + sum(gaps_excluded) equals a hardcoded instant count. It passed,
for the wrong reason twice: gaps are counted PER QUERY, so a gap where two queries were both rooted
is counted once for each, and the constant happened to be the sum rather than the count. 0.13's test
computes the expectation from the samples instead.

Three more of my own, all found by this file failing:

  count(*) over the function's rows, where sum(gaps) was meant. One row per application, so it is
    always 1.

  Summing EVERY per-query figure and comparing it against ONE application. Different questions.
    Now joined through query_ids so both sides are the same statements.

  A fixture where both applications ran the identical LOCK TABLE app_t2, so they shared a query_id
    and lock_tree_duration() correctly merged them. The fixture now uses three tables, and the shared
    query_id case is pinned deliberately rather than avoided.

And one design point the second of those taught me: a gap is keyed on the application being rooted
at its NEAR end, so a single isolated sample is not a blocker by this measure at all. Two instants
are needed before a root appears. Same rule that discards the trailing interval everywhere else.

### Also

- test/17_duration_by_application.sql, 22 assertions.
- 314 tests total, green on PG 14, 15, 16, 17, 18 and 19beta4.
- scripts/lint-docs.sh needed no change: it already recognised FUNCTION.

## 0.12 (2026-10-05)

Two additions, both about the same thing: turning what the extension already records into something
an operator can act on. A real blocking-time figure instead of a sample count, and a way to find
out that an incident is over.

### `lock_tree_duration(since interval DEFAULT '7 days')`

`lock_tree_history_statements()` reports **session-samples**: one unit per blocked session per
sample. That is a count of observations, and the 0.7 documentation says so plainly. It is not a
duration, and there is a case where being precise about that matters.

The same six-second incident, sampled twice:

| | session-samples | gap-summed time |
|---|---|---|
| 3 samples over 6s | 3 | 00:00:06 |
| plus 6 more over the next 6s | 9 | 00:00:06 |

One figure tracked elapsed time. The other tracked how often anybody looked. So ranking statements
by it means ranking them partly by your cron entry, which is a thing you would have to notice and
then explain to someone.

`lock_tree_duration()` sums the **gaps between sample instants**. While a query was the root at both
`t0` and `t1`, it was the root for the whole of `t0` to `t1`, and both of those are instants at which
it demonstrably held the queue up. That is a measurement rather than an interpolation, which is the
property the sample-count version lacks.

Deliberate choices, all visible in the output:

- **A gap counts only where the query was the root at both ends.** A gap whose far end has a
  different root is discarded rather than apportioned. Nobody observed when the handover happened,
  so any split of it would be invented. `gaps` and `gaps_excluded` report both counts.
- **The interval after the last sample is never counted.** A chain still standing when the sampler
  last ran contributed time nobody measured. This is a lower bound on the truth and it says so,
  rather than presenting a figure whose provenance is unclear.
- **`blocking_seconds` is `numeric`, not `interval`.** A duration in seconds is what a reader
  compares across queries and against a budget, and a fractional second survives.
- **`applications` is an array, not a name.** One query id can be seen under more than one
  application across a week.

`lock_tree_history_statements()` is unchanged and still there. It is the cheaper question, it needs
no gap arithmetic, and for "which query blocks the most sessions" it is the right answer. Both are
worth having; they are not substitutes.

### A hazard, measured rather than only described

While working this out I found that samples inside a single statement are invisible as elapsed time.
`sampled_at` is `statement_timestamp()`, fixed for the duration of a statement, so:

```sql
DO $$ BEGIN FOR i IN 1..4 LOOP PERFORM lock_tree_sample(); PERFORM pg_sleep(1); END LOOP; END $$;
```

writes four samples' worth of rows and records **one** instant. Four seconds of incident, not
traceable. This is not new behaviour: 0.4 fixed a related bug where `clock_timestamp()` capped
`peak_sessions` at 1, and `statement_timestamp()` was the fix. That fix is what a cron entry
depends on and what a `DO` loop defeats.

The rows look healthy unless you count instants rather than rows, so the README now shows both
forms and `test/16_duration_resolved.sql` pins it with the measurement: a `DO` block writes rows,
adds fewer than four instants, and `lock_tree_duration()` does not absorb the loop. The safety
property that matters is that four rows in one instant produce no gap and therefore no invented
duration.

### `lock_tree_notify_resolved(channel, min_blocked, min_depth, min_wait)`

`lock_tree_notify()` says when something starts getting worse and then says nothing. That was
deliberate in 0.6 and it is right for a pager. It is wrong for the person who was woken up at 03:00
and now has no way to find out whether to go back to bed.

This raises one notification per root that **had alerted** and has since left the tree, with `event`
set to `"cleared"` in place of `"alerting"`, then forgets the stored state so the next incident
alerts from the start rather than escalating against a high-water mark from a previous one.

- **A root that never alerted produces nothing.** A resolution notice with no matching alert is
  noise. The function reads the rows it is about to delete, so it cannot report one it did not send.
- **It keys on the same state and the same policy string as `lock_tree_notify()`.** Pass both
  functions the same thresholds or this will resolve alerts that were never sent, which is the one
  way to make it actively misleading.
- **A separate function, not a parameter.** An `alerting`/`cleared` pair on one channel is what a
  consumer wants, but whether an incident ending is worth a message is a property of your rota
  rather than of this extension, and someone who never wants it should not be able to switch it on
  by accident through named notation.
- **Backwards compatible.** A consumer written against 0.6 that ignores unknown fields is
  unaffected.

### One payload change to `lock_tree_notify()`

The onset payload gains one key, `event`, set to `"alerting"`.

It had none before, which was fine until there were two kinds of notification on the same channel
and a consumer had to tell them apart. The alternative was inferring an onset from the **absence** of
a key, which is the sort of contract that breaks silently. It was found by the first run of the
updated [`scripts/check-alert.sh`](scripts/check-alert.sh), which asserted the first payload
said
`"alerting"` and was wrong, because nothing had ever put it there.

The one behaviour change in 0.12. It is additive and safe: JSON consumers read by key, every
documented key keeps its meaning, and a listener that ignores fields it does not recognise is
unaffected. It arrives as `CREATE OR REPLACE FUNCTION`, which is permitted because the restriction
is on changing a return type rather than on changing a body, and this function has no `OUT` list.
In place it takes a lock on one catalog row and nothing else: no table, no view, and none of the
alert state, which is data.

### [`scripts/check-alert.sh`](scripts/check-alert.sh), restructured

Proving the resolution notices meant proving that a `cleared` payload really arrives, and adding
that turned up two things in the existing script.

**The silence check was passing for the wrong reason.** It built the chain in one `psql`
invocation and checked for silence in a later one. A `psql` session that exits takes its dblink
backends with it, so by the time the later invocation ran, the chain was gone,
`lock_tree_notify()`'s own sweep had already deleted the stored alert row, and "0 returned" was
being read from a tree with nothing in it. That also left nothing for
`lock_tree_notify_resolved()` to resolve, which is how a run reported zero cleared roots next to an
assertion demanding one.

**The listener slept through its own notifications.** `NOTIFY` is only delivered at a command
boundary, so the listener's single `pg_sleep(8)` held everything until it returned. That happened to
be long enough for the run and short enough to notice, and would have broken the moment the run got
slower. It now issues one statement per second through `\gexec`.

Both are fixed: one listener, and one session that holds the chain for the whole sequence. The
payload stream is asserted as a sequence, so exactly two payloads arriving, `alerting` then
`cleared`, is itself the silence check seen from the other end. A function that returned 0 while
still sending something is now caught.

Also fixed along the way: teardown disconnects the dblink connections rather than terminating them.
Terminating first kills the backend, and `dblink_disconnect` on a connection whose backend has gone
fails with `connection "ah" not available`, which aborted the script outright.

### `scripts/check-deadlock.sh --deadlock-timeout=INTERVAL`

The increment in `pg_stat_database.deadlocks` lands when the server breaks the cycle, which is
`deadlock_timeout` after the wait began. `scenarios/s6_deadlock.sql` raises it to 15s so the cycle
survives to be photographed, which put the counter and the cycle in two different places. Now the
parameter that separates them is a parameter, so the script proves both halves in one run:

```
$ scripts/check-deadlock.sh --deadlock-timeout=15s
  counter before the deadlock: 0
  deadlock_timeout for the two victim sessions: 15s, wait budget 45s
  both sessions are blocked on each other: that is a real cycle
  the cycle is visible in pg_stat_activity and the counter is still 0
  the counter moved, from 0 to 1
```

The middle line is the useful one. It is the state `s6` photographs, and it is the answer to the
question that sends people to the source: *I can see a deadlock but `deadlocks` has not moved, is
something broken?* Nothing is broken. It moves at `deadlock_timeout` and not before. Omit the
parameter to use the server's default (1s), or pass `2s` to break it promptly. The setting is
applied to the two victim sessions only; `postgresql.conf` is not touched.

### Also

- `test/16_duration_resolved.sql`, 19 assertions.
- 292 tests total, green on PG 14, 15, 16, 17, 18 and 19beta4.
- `scripts/lint-docs.sh` gains checks for both objects. It needed no change to its own matching:
  it already recognised `FUNCTION`, and [`scripts/check-deadlock.sh`](scripts/check-deadlock.sh) already parsed.

Nothing is removed or renamed. Both objects are new, so the update from 0.11 adds nothing and takes
no rewrite lock: `pg_lock_tree--0.11--0.12.sql` is `CREATE FUNCTION` twice.

## 0.11 (2026-10-11)

The two things that were wanted when partitioning `lock_tree_history` was proposed, because
partitioning turned out not to be available.

### Why it is not available, measured rather than assumed

PostgreSQL has no `ALTER TABLE ... SET PARTITIONED BY`. Converting a table means creating a new
partitioned table, copying the rows, and swapping. The swap cannot be done from outside the
extension, because the table is a member:

```
DROP TABLE lock_tree_history
ERROR:  cannot drop table lock_tree_history because extension pg_lock_tree requires it
```

The same restriction that applies to the view. The only place `DROP TABLE` is permitted is **inside
an extension update script**, so the copy would happen unattended during
`ALTER EXTENSION ... UPDATE`, on however many rows the user happens to have, holding whatever locks
that takes, with no way to stop it half way. That is not a change to make on someone's behalf in a
script they did not write, so it is not offered. The README says what to do instead.

### What replaces it

The problem partitioning was meant to solve is real: `lock_tree_prune()` is one `DELETE`, which on a
large table takes a long time, holds its locks for all of it, and leaves the free space behind for
`VACUUM` to find.

**`lock_tree_history_size()`** answers the question partitioning was proposed to answer, without it.
"Is this table going to fill the disk" is a question about a rate, and a rate needs two samples and
the interval between them. It reports rows, samples, `pg_total_relation_size`, the oldest and newest
sample, the observed interval, bytes per day, and `days_to_1gb`, which is the number to alert on.

Three details it does not get wrong:

`pg_total_relation_size` rather than a hand-rolled sum of `pg_relation_size`, because the sum misses
TOAST and the free space map, and the total is what the disk is charged.

The observed interval is `(span) / (gaps)`, not the average of the intervals. Averaging weights a
long gap the same as a short one; dividing the span is the thing that actually has to be divided.

An unsampled database gets `NULL` for every rate column, not a large number invented from no data.
The test asserts all three.

**`lock_tree_prune_batched()`** is a **procedure**, and that is the entire reason it works: only a
procedure can `COMMIT`, and a batched prune that cannot commit between batches still holds
everything. Rows are selected by primary key rather than by `OFFSET`, because `OFFSET` is
`O(rows skipped)` and the tenth batch would walk past everything already deleted.

```sql
CALL lock_tree_prune_batched(interval '7 days', 20000);   -- fine
BEGIN; CALL lock_tree_prune_batched(interval '7 days'); END;   -- ERROR
```

It checks for a transaction block **before deleting anything**, so wrapped in one it fails having
removed nothing, rather than part way through with half the table gone. That ordering is the useful
part; the error PostgreSQL raises is `invalid transaction termination`, which does not say why, so
the `COMMENT ON` and the README both explain it.

`lock_tree_prune()` is unchanged and still there. A batched prune you cannot interrupt is worse than
an unbatched one in some situations, so the procedure is opt-in.

### Two things that could not be done the obvious way

**Checking for a transaction block cannot be wrapped in an exception handler.** The first version
raised `COMMIT` inside a plpgsql block with an `EXCEPTION` clause, to turn the failure into a
readable message. A block with an `EXCEPTION` clause runs in a **subtransaction**, and `COMMIT` is
never permitted in one, so the check failed every time rather than only inside a transaction block.
It refused to work outside a transaction block too. The check is a plain `COMMIT` now, and the error
is explained in prose rather than caught.

**`throws_ok` inside pgTAP reports `0A000`, not `2D000`.** `throws_ok` runs the statement in a
subtransaction, and there the refusal is "EXECUTE of transaction commands is not implemented".
Called inside a real `BEGIN` block at the top level it is `2D000` "invalid transaction
termination". Same refusal, different wording, because a subtransaction and a transaction block are
different things to PostgreSQL. The test asserts the one it actually observes and says why.

### A test bug that was an arithmetic bug

`test/15_history_size.sql` asserts nothing was deleted when the `CALL` is refused. The first version
compared against a hardcoded row count, and was wrong twice: once by forgetting the 60 rows left by
the fixture above it, and once by forgetting a row the setup had already used. The assertions are
now relative to the table at the moment of the check, which is the thing this file is about, so the
test should measure it the same way.

A stray `BEGIN;` with no `COMMIT` in the middle of the file put the whole rest of the psql script
into a transaction block, and the later `CALL` then failed with "invalid transaction termination" for
a reason that had nothing to do with what was being tested. `throws_ok` runs the statement inside its
own subtransaction, which is the right way to check it.

Verified: 273 tests green on PG 14, 15, 16, 17, 18 and 19beta4; all eight scenarios; the 0.10 ->
0.11 upgrade against a populated history and the full `0.2--0.11` chain; the batched prune removing
rows in 6 batches of 7 out of 40 aged rows; demo, check-install, check-alert and check-deadlock.

## 0.10 (2026-10-04)

## 0.10 (2026-10-04)

Deadlocks, and an extension that finally reads its own history.

Two features. One table, one function and one column added; one function's return value gains a side
effect and one function's signature changes. Nothing existing is rewritten and no rewrite lock is
taken.

### Deadlocks: when, and not what

The extension could watch a deadlock happen and had nothing to say about it afterwards.

`pg_stat_database.deadlocks` has been there since PostgreSQL 13, so it is available on every version
supported here. Checked rather than assumed, since the version it was added is the sort of thing
worth being wrong about and the alternative is a function that fails at `CREATE EXTENSION` time on
the oldest version in the matrix.

`lock_tree_sample()` records the counter. `lock_tree_deadlocks()` reports when it moved: the
cumulative value, how far it moved, and the window total.

**It does not name the two statements, and nothing in SQL does.** The participants exist only in the
server log. What this gives is the timestamp, and that is the half that makes the log worth reading:
three deadlocks between 09:00 and 09:15 on a Monday is a deploy or a cron job, not a mystery. The
README has the `log_lock_waits` recipe and says plainly what the counter cannot do.

### Why the counter is sampled into its own table

This is the part worth understanding, and it is not tidiness.

`lock_tree_history` only has rows while something is **blocked**, and PostgreSQL resolves a deadlock
by killing one participant. So by the time the sampler runs, the cycle is over, the tree is empty, and
there is no history row to hang a counter on. Measured:

```
 the counter moved, from 15 to 16
 and nothing is blocked now, so lock_tree_history would record nothing at all
 a sample wrote no history rows, because the tree is empty
 and lock_tree_deadlocks() reports the move: delta = 1
```

A deadlock you did not happen to be looking at is exactly the one worth catching, and putting the
counter on `lock_tree_history` would miss all of them. `lock_tree_deadlock` is therefore one row per
sample, written whether or not anything is blocked.

### Counter resets

The counter can go **backwards**: `pg_stat_reset_shared('db')` sets it to zero. A naive delta is then
negative, which is not a number of anything. So `delta` is floored at zero, `counter_reset` records
that the baseline changed, and `total_in_window` sums only the deltas **after** any reset, so a reset
cannot quietly understate the window.

### Sampling advice now reads the history

`lock_tree_sampling_advice()` sized the interval from the queue at the instant it was called. A cron
entry at 3am on a quiet Sunday therefore recommended the finest interval, for a database that spends
every weekday morning with four hundred sessions waiting. The advice was not wrong about the
instant. It was answering the wrong question: the question is what the table has to carry, and the
table's size is set by the peaks.

It now takes a window, reads the peak out of the history, and uses the **greater** of that and the
live queue, so a queue that started after the last sample is not ignored. Both inputs come back as
columns (`observed_peak`, `live_blocked`) so the advice can be traced back to what it was based on.

The column is `look_back`, not `window`, because `WINDOW` is a reserved word and a column with that
name has to be quoted at every use and in every example that reads it.

### `lock_tree_prune()` clears both tables, and counts only one

It now deletes from `lock_tree_deadlock` as well. Its return value still counts **only** the history
rows, because it has returned a history count since 0.4 and every existing caller reads that number.
At a five second sample interval, counting the deadlock rows too would inflate it by a factor of the
sample rate, and a monitoring job that has been right for six releases should not start reporting
four orders of magnitude more than the table it watches. One call to remember rather than two is
worth the asymmetry. The deadlock rows are still deleted, and the decision is stated in the function
body as well as here.

### Where the end-to-end deadlock test lives, and why not in the suite

`scripts/check-deadlock.sh`, not a test file.

The increment lands when the server breaks the cycle, which is `deadlock_timeout` after the wait
began. Three separate attempts to observe that inside a single psql session all failed, each
differently and each instructive:

1. The deadlock was built from dblink connections belonging to the session that was also sampling.
   The two interfered and the deadlock was never observed at all.
2. Waiting on the counter is circular. The counter only moves once the server has acted, and it acts
   on a timer, so a bounded loop never sees the move and reports that nothing happened.
3. Waiting for the **cycle** first and then for the counter works, but only when the sample is a
   separate process.

`scenarios/s6_deadlock.sql` builds a real deadlock too, and it shows the counter being sampled. But it
raises `deadlock_timeout` to 15s so the cycle survives long enough to be photographed, which means the
increment lands long after that scenario has moved on. So the two live in different places, and the
scenario says so rather than showing an empty table and leaving the reader to guess.

`test/14_deadlocks.sql` covers everything that can be covered deterministically: that a sample on a
quiet tree still records the counter, that a delta is a subtraction and never negative, that a reset
is reported as a reset, and the history-derived advice.

### A fixture bug worth writing down twice

The advice fixture builds a history that peaked at 450 sessions, and the first version of it used
`clock_timestamp()` in the `INSERT ... SELECT`. That is volatile and evaluated **per row**, so all
450 rows got a `sampled_at` a few microseconds apart. The advice groups the history by `sampled_at` to
find the widest sample, and 450 groups of one session has a peak of 1. The fixture described a
database with no queue at all and the test failed for a reason that had nothing to do with the code.

This is the same trap that made `lock_tree_sample()` record a different `sampled_at` per row in 0.4,
which silently capped `peak_sessions` at 1. It is recorded here a second time because it looks like a
harmless choice of clock function and it is not: **any per-row timestamp in this table destroys the
only thing the history is for.**

### Also

- `pg_lock_tree--0.9--0.10.sql` drops and recreates `lock_tree_sampling_advice()`, because
  `CREATE OR REPLACE FUNCTION` refuses a changed OUT list and it returns a table.
- `.forgejo/workflows/test.yml` loads `pg_lock_tree--0.10.sql`.

Verified: 250 tests green on PG 14, 15, 16, 17, 18 and 19beta4; all eight scenarios; the 0.9 -> 0.10
upgrade against a populated history and the full `0.2--0.10` chain; [`scripts/check-deadlock.sh`](scripts/check-deadlock.sh) observing a
real deadlock move the counter with nothing blocked at the sample; demo and check-install.

## 0.9 (2026-10-04)

## 0.9 (2026-10-04)

Alerting learns to escalate on age, and a payload learns to explain itself.

Two changes, both in the alerting added in 0.6 and 0.7. No signature changes anywhere, so nothing is
dropped and the update path is one `ALTER TABLE` plus two `CREATE OR REPLACE FUNCTION`.

### Escalation watched width and depth but not age

Through 0.8 `lock_tree_notify()` escalated on two things: a root blocking more sessions than it
ever had, and a root deeper than it ever had. It did not escalate on **how long anyone had been
waiting**. So a chain that sat at forty blocked sessions while the longest wait went from five
minutes to thirty never notified again.

That is not an edge case, it is the ordinary shape of an incident that is getting worse. Nothing
about it is sudden, so nothing triggers an edge-triggered rule.

### Why the wait escalates by doubling and not by growing

A wait is not an edge, it is a slope. It grows every second, so the obvious comparison, "is the
longest wait longer than it was last time?", is **true on every sample**, and the function would
notify sixty times an hour. That is the exact noise `lock_tree_alert` was introduced to prevent,
reached by a different route.

So the comparison is against **the wait recorded at the last notification**, and fires only once
that wait has doubled:

```
 30s    1m    2m    4m    8m    16m   32m
  |     |     |     |     |      |      |
  +-----+-----+-----+-----+------+------+
```

Seven notifications for a thirty-two minute incident, each saying it is roughly twice as bad as
the last. Seven is deliberate: few enough that nobody learns to filter the channel, many enough
that a thirty-minute queue does not sit at the same reported severity for half an hour. It is the
same reasoning as exponential backoff, applied to whether to wake someone.

**It only applies when `min_wait` is set.** An operator who passes `min_wait => NULL` has said they
do not want to be paged on wait age, and that is honoured even when the wait is enormous. A second
page about a slow queue you did not ask about is how a channel stops being read.

### The bug the test found, twice

**Doubling zero is zero.** `max_waited_at` starts at zero, so `longest_wait >= max_waited_at * 2`
is `longest_wait >= 0`, which is always true. The first measurement of this feature notified on
every single sample: the precise failure mode it was written to prevent. The fix is
`greatest(max_waited_at * 2, min_wait)`, so with nothing recorded the first escalation is the
operator's own threshold.

**`greatest()` ignores NULLs.** PostgreSQL's `greatest` returns the largest *non-null* argument
rather than propagating NULL, so `greatest(longest_wait, want_wait)` with `want_wait` NULL
returned the wait: with `min_wait` switched off, the row quietly recorded a wait for a criterion
that did not exist. It needs a `CASE`, not a NULL-tolerant aggregate. The assertion that found it
was "with `min_wait` off, nothing is recorded", which is the sort of test that looks pedantic until
it is the one that matters.

### [`--explain`](scripts/check-alert.sh), and why it needs no database

An alert arrives as a JSON payload with no instructions attached. The recipient has to know what it
means and what to run, at whatever hour it arrived.

```bash
scripts/check-alert.sh --explain '{"root_pid":0,"root_object":"AccessExclusiveLock on public.ledger", …}'
```

prints what the payload says, what it means, and the queries to run in order. It **needs no database
and no superuser**, which is the point: the first thing you do at 3am should not be something that
can fail because the database is the thing that is broken. `make explain-alert PAYLOAD='…'` is the
same thing.

It branches on `root_pid` rather than on the message text. A session root gets
`pg_terminate_backend` steps; a prepared root gets `ROLLBACK PREPARED` steps and an explicit
statement that `pg_cancel_backend(0)` returns false and warns that pid 0 is not a backend. That
branch is worth being careful about, because the two failures look identical on a dashboard and
need opposite remedies.

It also refuses to guess. A payload that is not JSON is reported as not JSON. JSON without a
`root_pid` is reported as probably not from this extension, which is the right answer for a
listener serving several kinds of message on one channel.

### Tests

`test/11_alert.sql` grows from 30 assertions to 48. The new phase builds a chain that **never gets
wider or deeper** and only ages, which is the isolation that makes the result mean something: with
a queue that is also growing, any notification could have come from any of the three rules. It
asserts onset once, silence, one notification at the doubling, silence again, that the two
high-water marks did not move, and that `min_wait => NULL` suppresses age escalation for as long as
you care to wait.

Two earlier assertions had to be re-scoped rather than fixed: `lock_tree_notify()` sweeps only the
policy it was called with, which is deliberate, so the alert table still holds the default-policy
rows from earlier phases. They now scope by root.

Verified: 221 tests green on PG 14, 15, 16, 17, 18 and 19beta4; [`scripts/check-alert.sh`](scripts/check-alert.sh) in both modes and
`--explain` against a session payload, a prepared payload, non-JSON, and JSON from elsewhere;
demo, scenarios and check-install.

## 0.8 (2026-10-04)

## 0.8 (2026-10-04)

Two bug fixes, no features. Both were found while measuring something else, and one of them is in
the view rather than in anything built on top of it.

### Two prepared transactions were one root

`pg_blocking_pids()` reports the blocker as `0` for every prepared transaction, because a prepared
transaction has no backend. So every prepared root had `root_pid` 0, and every place that grouped
on the pid merged them:

```
 0.7                                     0.8
 root_pid | blocked_sessions             root_pid | root_object                | blocked_sessions
        0 |                  4                   0 | AccessExclusiveLock on ledger  |                2
                                    versus         0 | AccessExclusiveLock on orders  |                2
```

Measured on PG 18 with three prepared transactions and four waiters. The left column is what 0.7
reported: **one root claiming four blocked sessions, held by nothing that exists**. `roots` was 1.
The right side is three roots with their own blast radii.

That is the number an operator acts on, and it was wrong in the one case this extension exists to
be better than the published recursive CTE at, since that CTE reports a prepared transaction as
nothing at all. Being right about a case rather than merely covering it is the whole argument, so
getting it right matters more than the count of features shipped.

**The fix is a new column, `root_object`.** It is what a prepared-transaction root is holding, and
it is `NULL` for a session root because `root_pid` already identifies that one. `root_pid` plus
`root_object` is the root's identity everywhere it matters: the view's walk, `lock_tree_roots()`,
`lock_tree_wide()`, `lock_tree_statements()`, `lock_tree_history`, and `lock_tree_alert`'s primary
key. On the functions it sits immediately after `root_pid` rather than at the end, because the two
are one identity and separating them by eight columns is how a reader ends up believing the pid is
enough.

The column is **always schema-qualified**, which is longer than necessary and deliberate.
`relation::regclass::text` qualifies only when the schema is not in the `search_path`, so the same
lock renders as `z1` in one session and `public.z1` in another. Measured: through the view it was
`z1`, and through `lock_tree_sample()`, which is `SECURITY DEFINER` and so runs with the owner's
`search_path`, it was `public.z1`. A value in a primary key cannot change with the `search_path`,
or an alert fires again for an incident it already reported. `waiting_for` still uses `regclass` and
is still path dependent, which is cosmetic there because nothing keys on it.

**Where the bug actually was, which is not where it looked.** The walk and the aggregates were
correct as written. The merge was in one line of `placed`, which used `SELECT DISTINCT ON (pid)`.
Both prepared roots have `pid` 0, so `DISTINCT ON (pid)` collapsed whichever sorted first, and the
survivor's identity was then used for the whole chain. It is now a `row_number()` partition with
pid 0 exempted, since pid 0 is a placeholder rather than a session.

Also worth stating plainly: **two prepared transactions holding compatible locks on the same
relation are still one root.** PostgreSQL cannot tell them apart either, `pg_blocking_pids()` gives
one `0` for both, so attributing a waiter to one of them would be a guess. Grouping by the object
rather than by the mode is the honest boundary.

### lock_tree_statements() could return two rows for one root

`pg_stat_statements` is not unique on `queryid` in practice. Measured on PG 18: a statement that
had run six times sat in **two** rows, with `calls` of 1 and 5, and the row-for-row join produced
two output rows for one root. Since the function is documented as one row per root, and its purpose
is grouping incidents by statement, a duplicate row is a duplicate incident.

It now aggregates that side in a `LATERAL` subquery: `sum(calls)`, `sum(total_exec_time)`, and the
mean recomputed from the sum rather than an unweighted average of means, which is wrong whenever
the buckets have different call counts, which is the entire reason they are separate.

This one was found because a container's `pg_stat_statements` had accumulated duplicate buckets.
It would have been found by a user sooner or later, and on a real system rather than a test one.

### Tests

`test/13_prepared_roots.sql`, 22 assertions: three prepared transactions, three roots, each waiter
under the root for the object it actually wants, `lock_tree_summary()` counting three where 0.7
counted one, `lock_tree_wide()` reporting one blocked session per root where 0.7 reported the
merged figure, history recording the objects, and alerting firing once per root and then staying
silent. Separate from `test/04_prepared.sql` rather than folded into it, because one prepared
transaction has always worked and the two case is a different failure.

`scenarios/s7_prepared.sql` now builds two more prepared transactions on fresh tables and
deliberately does **not** roll back the first, so all three are prepared at once. It prints the 0.7
figure computed from the same incident rather than quoted from memory.

### Three mechanical facts, all measured rather than assumed

`CREATE OR REPLACE VIEW` **can** append columns, but not drop or reorder them. That is why
`root_object` goes last on the view and second on every function. The view's seventeen existing
columns keep their names, types and positions.

`CREATE OR REPLACE FUNCTION` **cannot** change an OUT list at all: `cannot change return type of
existing function`. So the four functions that gained a column are dropped and recreated.
`DROP FUNCTION` of an extension member inside an update script is allowed, and the replacement is
re-added as a member automatically, so no `ALTER EXTENSION ... DROP` is needed. Both forms were
tried on a throwaway extension before being relied on.

`ALTER TABLE ... ADD COLUMN` with a non-volatile default is metadata-only at 11 and later, so both
new columns apply instantly whatever the size of the table. `lock_tree_history.root_object` has no
default and existing rows stay `NULL`, which is correct: a sample taken before the upgrade has no
recorded object. `lock_tree_alert.root_object` has `DEFAULT ''` because it joins a `NOT NULL`
primary key, and an empty string is the honest answer, since the value was never captured and every
existing row is a session root whose pid identifies it.

### A note on debugging this, since it cost real time

Four things went wrong in the harness and all four produced silence rather than an error, which is
the worst kind of failure:

- A shell loop over `$(docker exec psql -tA -c ...)` processed only the **first** prepared gid
  however it was written, so leftovers accumulated. `\gexec` in one psql session generates and runs
  every command server-side and cannot drop one.
- A fixture that took `BEGIN; PREPARE TRANSACTION` without a `LOCK TABLE` first holds no locks and
  blocks nobody, so the tree was silently empty.
- A scenario section that had `s7_stranded` holding `s7_t` then had a second prepared transaction
  try to lock `s7_t`, which waits forever with no error and no output. It hung rather than failed.
- A test run interrupted midway left a live `psql` that kept re-creating the state being cleaned
  up, so each cleanup appeared not to work.

The last three are all "no lock means no contention means nothing to see", which is the same failure
mode as the original bug: a test that measures nothing passes.

Verified: 203 tests green on PG 14, 15, 16, 17, 18 and 19beta4; all eight scenarios with `s7` now
showing three prepared roots against the published CTE's zero; the 0.7 -> 0.8 upgrade against
populated `lock_tree_history` and `lock_tree_alert` tables, and the full `0.2--0.8` chain; demo,
check-install and check-alert.

## 0.7 (2026-10-04)

Per-query blocking time over the sampled history, and an eighth scenario for the wide case.

Everything from 0.6 is unchanged except `lock_tree_history`, which gains a `query_id` column and
an index. The column is added with `ALTER TABLE ... ADD COLUMN`, which is metadata-only: no rows
are rewritten and no rewrite lock is taken, so the upgrade applies instantly whatever the size of
the history.

### Added

- `lock_tree_history.query_id`: the session's own `pg_stat_statements` query id, recorded per
  sampled row. The index over it is **partial**, because the column is NULL on every waiter row and
  an index over mostly-NULL keys is mostly wasted space.
- `lock_tree_history_statements(since interval DEFAULT '7 days')`: per-query blocking time from
  the samples, worst first. For each root query id: how many blocked sessions it held up across
  all samples, over how many samples, when first and last seen, the deepest chain and longest wait
  under it, when that worst wait happened, and which applications were involved. This is the
  question that gets a fix merged rather than a workaround. `lock_tree_statements()` answers it
  for the chain in front of you; this answers it for the month.
- `scenarios/s8_many_roots.sql`: five blockers at once, 30/18/10/5/3 waiters across them, 71 rows
  of tree reduced to 5 rows by `lock_tree_wide()`. `s4` covers a wide queue behind a *single*
  root, which is the shape the abbreviation work targeted; a queue that is wide *and* has several
  heads is the case the aggregate exists for, and it had no scenario.
- `test/12_history_statements.sql`, 17 assertions.

### The unit is session-samples, and that is not the same as seconds

`blocked_sessions` here counts each blocked session once per sample it was blocked in. A session
blocked for 60 seconds at a 10 second sample interval contributes six, not sixty.

That is deliberate. It is a higher bound on precision, not a lower one on importance: the number
rises in proportion to the sampling rate, so the **ranking** between statements is stable and the
absolute figure is not. What to read is which statement is at the top, not what the top number is.
The test asserts this by dividing `blocked_sessions` by `samples` and checking the result is the
average queue depth rather than a duration.

### Only roots carry a query_id, so this is per blocking query

A query blocked on a lock has no `query_id` for as long as it is blocked, and gains one when it
completes. Same finding as `lock_tree_statements()`, and here it decides what the history can
record: root rows only.

The join is on each row's **own** pid rather than on `root_pid`. Joining on `root_pid` was the
first attempt and it propagated the root's query id down the whole chain, so every waiter looked
like it was running the blocking statement, which is the normal case and would have made the
totals wrong rather than merely incomplete. `test/12_history_statements.sql` pins the property
directly: no waiter row carries a query id, every root row does.

Existing history rows keep a NULL `query_id` and are not backfilled. The value was never
captured, and inventing one from the stored query text would produce a queryid matching nothing in
`pg_stat_statements`.

### Deliberately does not reference pg_stat_statements

`lock_tree_history_statements()` references no optional module at all. The history carries
`query_id` and the totals are pure aggregation over a table this extension owns, so it stays plain
SQL and parses anywhere. Joining the statement text back in is one line for whoever has the module
loaded, and the `COMMENT ON` says so. This is the opposite choice to `lock_tree_statements()`,
which must be plpgsql precisely because it does need the module.

### Bugs found while building the eighth scenario

Five, all in the new scenario, all found by running it:

- Roots were selected with `WHERE app IS NOT NULL`, but every waiter has an `application_name`
  too, so all 71 sessions were selected and the loop tried to take a lock on a waiter's
  connection. Filtering on the table name, which only roots have, is the right test.
- Two `send_query` calls per waiter failed with "another command is already in progress": dblink
  allows one in-flight command per connection. One statement carrying both the `SET` and the
  query, as `s4` does, is the fix.
- The distribution came out 14/13/13/13/13, nearly a tie, which makes the ranking the aggregate
  exists for look like it does nothing. Now 30/18/10/5/3.
- That fix then put all 66 on one root: a `DECLARE`d loop variable named `i` shadowed a record
  field of the same name, so the comparison read NULL and every waiter fell through to the
  `ELSE` branch. Reference the record field explicitly.
- The scenario printed "no coverage block" with all the numbers visible, because the other seven
  scenarios set `\pset border 2` and [`scenarios/run.sh`](scenarios/run.sh) requires the leading pipe to parse the
  row. Absent, the awk matched nothing and the summary reported a missing block rather than a
  missing border setting.

Two more elsewhere: `SELECT h.* FROM lock_tree_history` in `test/07_history.sql` became ambiguous
once the new column collided with `p.pid` from its join, so the columns are now named; and the
sample's `INSERT` needed `query_id` in its column list, since the select list had one more
expression than the targets.

Verified: 181 tests green on PG 14, 15, 16, 17, 18 and 19beta4; all eight scenarios with `s8` at
66 sessions across five roots; the 0.6 -> 0.7 upgrade and the full 0.2 to 0.7 chain; demo,
check-install and check-alert.

## 0.6 (2026-10-04)

Alerting. Everything from 0.5 is unchanged, columns and all. The update path is additive: a table
and three functions, nothing altered, replaced or dropped.

History records what happened and `lock_tree_summary()` says whether anything is happening now.
Neither tells anyone. `lock_tree_notify()` closes that gap by raising a `NOTIFY` when a chain is
bad enough to be worth waking someone for.

Deliberately not included: anything that pages. Wiring a channel to a pager is a policy decision
that belongs to whoever runs the system, and the payload is JSON so that whatever you connect can
parse it without knowing anything about this extension.

### Added

- `lock_tree_notify(channel, min_blocked, min_depth, min_wait)`: raises a `NOTIFY` per notable
  root and returns how many it raised. **Zero is the normal, healthy result**, and it is the value
  worth watching.
- `lock_tree_alert`, a table of what has been alerted on: per channel, per threshold set, per
  root, with high-water marks. This is what makes the function notify once per incident instead of
  once per sample.
- `lock_tree_prune_alerts(older_than interval)`: forgets state orphaned by a restart or a retired
  channel. Not load-bearing; `lock_tree_notify()` maintains the table otherwise.
- `lock_tree_sampling_advice()`: a suggested interval for the sample cron entry, given how many
  sessions are blocked, with the reasoning. The cost of a sample is one row per blocked session,
  so a wide queue argues for a wider interval.
- `test/11_alert.sql`, 30 assertions: onset, silence, escalation, recovery, relapse, thresholds,
  and the refusal. Most of them assert a return of zero, which is the part worth testing.
- [`scripts/check-alert.sh`](scripts/check-alert.sh) and `make check-alert`: builds a chain, notifies, and reads the
  notification back from a **separate listening client**. A script rather than a test file because
  psql prints notifications to stdout and a TAP assertion cannot see stdout, so the delivery path
  needs a real second client.

### The design decision worth knowing about

It does not notify on every sample. A job that did would turn a two-minute incident into twelve
notifications, and everyone would learn within a week that the channel is noise, at which point
the one alert that mattered gets filtered along with the rest. A diagnostic tool that cries wolf
is worse than a silent one, because it costs you the thing the tool was for.

So it notifies on **onset** and on **escalation**, and stays quiet while a chain sits at the same
severity. Escalation is measured against high-water marks rather than the previous sample, so a
queue wobbling between 40 and 12 sessions notifies once rather than twice a minute, and a queue
dropping from 40 to 12 is recognised as getting better rather than re-alerting.

Thresholds are arguments, not settings, and there are no meaningful defaults. At least one must be
on, and all three off is refused with an error rather than quietly given a plausible value. A root
alerts if it meets **at least one** criterion that is switched on, because a queue can be bad in
ways unrelated to each other: a hundred sessions waiting one second is not an incident, and two
sessions waiting an hour is.

### Two design bugs the tests found

**Alert state was keyed by channel and root alone**, so two different alerting policies sharing a
channel cleared each other's state and each re-alerted on every alternate sample. A test that
alternated thresholds saw both roots fire twice when only one had actually got worse. The state is
now keyed by channel, threshold set and root.

**State was never cleaned up for a root that left the tree.** The per-root loop iterates over
`lock_tree_wide()`, and a root whose waiters have all gone has no edges and therefore no row
there: it simply vanishes. So the loop never saw it, never deleted its row, and the table grew
one row per root ever seen, all of them pids that will never be reused. There is now a sweep after
the loop. A test asserting the table empties on recovery is what caught it.

### Requirements, since most people will not know these

Documented at length in the README, because they are the things that make alerting not work:

- `NOTIFY` needs nothing at all. No extension, no `shared_preload_libraries`, no restart.
- **Something has to be listening, or the notification goes nowhere.** PostgreSQL does not queue
  notifications for absent listeners, so a `NOTIFY` raised with no listener is discarded. If your
  listener is down you get no alerts and no record that you got none.
- `lock_tree_alert` must be writable by whoever runs the sampler, and `lock_tree_notify()` is
  deliberately **not** granted to `PUBLIC`: it decides what is important enough to page someone,
  which is not a decision an arbitrary role should make.
- Alerting inherits the sample interval. Alerting every 10 seconds learns in 10 seconds at ten
  times the write cost.

### Also

- `.forgejo/workflows/test.yml` loads `pg_lock_tree--0.6.sql`.
- `scripts/check-install.sh` verifies the three new functions and reports whether
  `lock_tree_alert` is reachable.

Verified: 164 tests green on PG 14, 15, 16, 17, 18 and 19beta4; the 0.5 -> 0.6 upgrade and the
full chain; demo, seven scenarios, check-install, and `scripts/check-alert.sh` delivering a JSON payload to
a real listener.

## 0.5 (2026-10-04)

The wide case, and the cost of the blocking query. Everything from 0.4 is unchanged, columns and
all. The update path is additive, so there is nothing to migrate; PostgreSQL chains
`0.2--0.3--0.4--0.5` itself and `pg_extension_update_paths` confirms it.

### Added

- `lock_tree_wide()`: one row per root rather than one per session, with how many sessions each
  root blocks, the deepest chain under it, the longest wait, the distinct wait events, and what
  they are waiting for. On a 57-row two-root queue that is two rows instead of fifty-seven.
  `lock_tree_text_short()` made a wide queue narrower by abbreviating; that helps at sixty
  sessions and stops helping at six hundred, because the questions an operator actually has
  (which root is worst, how many sessions does it hold up, is anything a chain rather than a flat
  queue) need every line read to be answered.
- `lock_tree_summary()`: one row for the whole queue, for a dashboard cell or an alert
  condition. Returns zeros on a quiet database rather than no rows, so it can be used directly
  without a special case for "nothing is wrong".
- `lock_tree_statements()`: per root, what `pg_stat_statements` already knows about the query
  holding the lock. Normalised text, calls, mean and total time. This is the join that turns
  "pid 4821 holds a lock" into "this statement has run 40,000 times at 180ms mean", and the
  reason two incidents at 09:00 and 14:00 with different pids are recognisable as one problem.
- `test/08_wide.sql` (20 assertions): a 57-row two-root queue, with every number in the wide form
  checked against `lock_tree`. A summary that disagrees with the tree it summarises is worse than
  none, because it looks authoritative.
- `test/09_cost.sql` (6 assertions): the cost claim the README and the SQL header both make, now
  actually tested.
- `test/10_statements.sql` (11 assertions): `lock_tree_statements()` with and without
  `pg_stat_statements` loaded.

### The cost claim, pinned

`pg_blocking_pids()` briefly takes the lock manager's shared state, so the view calls it only
for sessions already waiting on a heavyweight lock. That was asserted in two places and checked
in none, and a refactor dropping the `wait_event_type = 'Lock'` guard would have looked identical
in every other test while getting roughly ten times more expensive on a busy server.

The test measures a **ratio**, not a wall-clock ceiling: a view scan against a plain
`pg_stat_activity` read of comparable size, both timed inside one `DO` block. Absolute timings on
a shared CI runner are noise. Measured five times on an idle container a single view scan varied
between 133 and 174 microseconds, which would make any fixed threshold either flaky or so
generous it caught nothing. The ratio sat between 4.6 and 6.4 across those runs, so the ceiling is
50: loose enough for a loaded machine, tight enough to catch the regression it exists for.

The same file checks the guard's correctness consequence directly, which does not depend on timing
at all: a session is only reported as blocked if it is genuinely waiting on a lock, and a root is
never itself waiting.

### `lock_tree_statements()`: optional in both directions

`pg_stat_statements` needs to be in `shared_preload_libraries` to be readable at all, and its
failure mode is nasty: `CREATE EXTENSION` succeeds and then every read of the view raises
`pg_stat_statements must be loaded via "shared_preload_libraries"`.

A SQL function naming `pg_stat_statements` directly therefore fails at `CREATE EXTENSION` time on
a server without it, which would make an optional feature mandatory. This one is `plpgsql`, with
the join built as text and run through `EXECUTE` behind a `to_regclass` check. Without the
module it still reports every root and how much each blocks, with the statement columns empty, so
a dashboard querying it needs only one code path.

**It cannot enrich the waiters, and this was measured rather than assumed.** A query blocked on
a lock has a `NULL` `query_id` for as long as it is blocked and only gains one when it completes,
so the waiter side of the join is empty during exactly the moment anybody would want it. The root
is the opposite and carries a `query_id` throughout. That is fortunate rather than lucky, since
the root is the session anyone acts on. `test/10_statements.sql` asserts the limitation so it
cannot quietly become a claim the function cannot keep.

### Test harness

`pg_stat_statements` is now preloaded in the matrix images alongside `pg_cron`, so
`test/10_statements.sql` runs rather than skips on all six versions. Neither module is a runtime
dependency of the extension: it needs no `shared_preload_libraries`, and seven of the ten test
files run without either.

### Fixed

Nine bugs, all found by running things. Six in the new tests, two in the linter, one in the
demo:

- `test/08_wide.sql` compared an aggregate inside `WHERE`, which SQL forbids. Moved to `HAVING`.
- `sum()` over `bigint` returns `numeric`, and pgTAP's `is()` has no numeric/bigint overload.
- The wide test's teardown waited for the tree to empty without rolling the roots back first.
  The waiters were blocked on locks the roots held, so the wait simply timed out after ten
  seconds and the "quiet database" assertions measured a queue that was still stuck.
- A loop variable named `n` shadowed the `n` column of the dblink name table.
- `test/10_statements.sql` interpolated a `\gset` boolean into a dollar-quoted `DO` body. psql
  does not interpolate inside dollar quotes, so the block was a syntax error.
- The new images preload `pg_stat_statements` but do not create the extension, since it is
  per-database. The test skipped on all six versions and reported success. It now creates it when
  the library is loaded, and gates on `to_regclass` afterwards, which is the state a user who
  followed the documentation is in.
- `scripts/lint-docs.sh` rejected a correct conditional test file: it compared `skip(N)` against
  `plan(N)`, which only holds when `\if` wraps the whole file. When `\if` wraps part of it the
  arithmetic is `skip(N) == plan - unconditional`. Four further bugs in that same fix: an `\if`
  anchor that never matched because psql meta-commands carry arguments, an over-escaped grep
  pattern, an `if`/`fi` imbalance that made the whole script unparseable, and a check that ended
  up comparing against nothing at all.
- The demo's new history section sampled while the deadlock section's cycle was still running, so
  "nothing is blocked" reported two rows and contradicted itself.

Verified: 134 tests green on PG 14, 15, 16, 17, 18 and 19beta4 from cold-pulled registry images;
the 0.4 -> 0.5 upgrade and the 0.2 -> 0.3 -> 0.4 -> 0.5 chain; demo, all seven scenarios and
check-install.

## 0.4 (2026-10-04)

Adds history. Everything from 0.3 is unchanged: the view's columns and every function's
signature and output are byte-identical, and the update path is purely additive, so there is
nothing to migrate. `ALTER EXTENSION pg_lock_tree UPDATE` moves an existing installation in
place; verified from clean 0.2 and 0.3 installs, and PostgreSQL chains `0.2--0.3--0.4` for you.

The motivation is the one limit nothing here could work around. Every other object reports the
present, which is exactly what you cannot read at the moment an incident is noticed: by then
`pg_stat_activity` has moved on and the tree is empty. History is opt-in and starts empty.

### Added

- `lock_tree_history`, a table of sampled trees, one row per session per sample so the shape of
  the chain survives. Indexed on `sampled_at` and on `(pid, sampled_at DESC)`, since an unindexed
  history table is one nobody can afford to query once it holds a day of samples.
- `lock_tree_sample()`: takes one snapshot, returns the number of rows written. **0** when
  nothing is blocked, rather than a row recording that nothing was blocked, so an idle server
  costs one `SELECT` and no storage.
- `lock_tree_incidents(max_gap interval DEFAULT '5 minutes')`: the history grouped into
  incidents, each with when it ran, peak sessions blocked, deepest chain, longest wait, and the
  root pids and application names involved. `peak_sessions` is a high-water mark, not a sum: a
  session seen at four samples was not four sessions.
- `lock_tree_prune(older_than interval)`: deletes history older than the given age and returns
  how many. The table only ever grows, one row per blocked session per sample, so this is not
  optional in practice.
- `test/07_history.sql`, 24 assertions: the sample, the rows outliving the incident, the
  segmentation at two thresholds, and pruning at both extremes. It calls `lock_tree_sample()`
  directly rather than scheduling it, so the history logic is tested without depending on
  `pg_cron`. What it does not re-test is whether a scheduler can reach any of it, which
  `test/06_cron.sql` already covers.

### Notes

- `lock_tree_sample()` is `SECURITY DEFINER` so the scheduled job's role needs no `INSERT`
  grant. It takes no arguments and inserts a fixed column list, so there is nothing to steer.
- `sampled_at` is `statement_timestamp()`, which took two attempts to get right and is worth
  recording. `clock_timestamp()` is volatile, so it is evaluated once per **row**: the sessions
  of one sample land microseconds apart, grouping by `sampled_at` yields one group per session
  instead of one per sample, and `peak_sessions` silently becomes 1 in every incident ever
  recorded. `now()` fails the other way, being the transaction timestamp, collapsing everything
  written in one transaction to a single instant. `statement_timestamp()` is stable for the one
  statement that takes the sample and moves between samples.
- Because `lock_tree_sample()` pins `search_path` to `pg_catalog`, a relation name in the history
  can be schema-qualified where the same relation read from your session is not: `regclass`
  renders with or without the schema depending on whether the schema is visible. Pinning is the
  safe choice and the qualification is the better of the two for a record that outlives the
  session which created it, but it is worth knowing before grepping history for a bare table
  name.
- Pruning uses `DELETE`, not `TRUNCATE`, since `TRUNCATE` would take rows you meant to keep.
- `pg_cron` remains a convenience, not a requirement. Any scheduler works, including a host cron
  job calling `psql`, and the extension still needs no `shared_preload_libraries`.

### Fixed

Four bugs, all in the new test file and all found by running it rather than reading it:

- The fixture inserted one row per timestamp, so every sample looked like a single session and
  `peak_sessions` read 1 throughout. Each sample now carries all three depths at one instant,
  which is the point: rows sharing an instant are one observation of one tree.
- Both prune calls ran in one quiet block before the assertion that the rows had survived, so
  "the rows are still there" was checked against an already-emptied table.
- The pruning window was one second, which removed the 13 backdated rows but not the 2 written
  seconds earlier by the live sample. The window has to be older than the newest row, and the
  newest row is always the one just taken, so it is now zero seconds.
- The cleanup terminated pids unconditionally, warning `PID N is not a PostgreSQL backend
  process` twice per run for a session already terminated deliberately. Harmless, and not worth
  leaving: two warnings per run teaches people to ignore warnings, and then a real one goes
  unnoticed.
- `scripts/lint-docs.sh` failed on `lock_tree_history`, because it only looked for `FUNCTION`
  and `VIEW` definitions when checking that a documented object exists. A table is as much a
  documented object as a function. Found by running the linter, which is what it is for.

Verified: 97 tests green on PG 14, 15, 16, 17, 18 and 19beta4 from the registry images; the
0.3 -> 0.4 and 0.2 -> 0.3 -> 0.4 update paths; demo, all seven scenarios and check-install.

## 0.3 (2026-10-04)

The action block, split in two, and two bugs found while checking it. The `lock_tree` view is
untouched: same columns, same values, same semantics, still full and unabbreviated, so anything
selecting from it or grepping for `AccessExclusiveLock` keeps working.
`ALTER EXTENSION pg_lock_tree UPDATE` moves an existing installation in place; verified from a
clean 0.2 install.

### Fixed

- **A prepared transaction was given advice that could not work.** `lock_tree_roots()` returned
  the generic `pg_cancel_backend(0)` for the pid-0 root, but pid 0 is not a backend:
  `SELECT pg_cancel_backend(0)` returns false and warns `PID 0 is not a PostgreSQL backend
  process`. This was the one case where the queue is genuinely stuck and the operator has no
  other signal, so it is the worst possible place to hand back a no-op. It now says
  `ROLLBACK PREPARED`, and points at `pg_prepared_xacts` for the gid, which this extension
  cannot see. `scenarios/s7_prepared.sql` now exercises the action block, which it previously
  did not, which is why this survived 0.1 and 0.2.
- **`lock_tree_actions()` promised a copy-and-paste command and was not one.** Every line began
  with `--`, so pasting one did nothing at all and still exited 0; extracting just the fragment
  gave `syntax error at or near "pg_terminate_backend"`, since a bare call is not a statement.
  The trailing `;` announced runnability on a line that was inert.
- **`lock_tree_command()` never suggests terminating the session asking the question.** A
  monitoring session can itself be a root blocker; `root_pid <> pg_backend_pid()` now guards it.

### Added

- `lock_tree_command()`: one complete, runnable statement per root blocker, in one column and
  nothing else, so it pastes cleanly, `\copy`s cleanly, or runs all at once with psql's
  `SELECT command FROM lock_tree_command() \gexec`. Always the least destructive step that can
  work: `pg_terminate_backend()` for an idle-in-transaction blocker, since cancelling one could
  not achieve anything, and `pg_cancel_backend()` for anything else, leaving escalation to a
  terminate as the operator's decision. Prepared transactions and your own session produce no
  row, and `lock_tree_roots()` explains both.
- `test/06_cron.sql`: builds a live three-session chain and samples it with a `pg_cron` job,
  asserting the sampled rows outlive the incident. This is the feasibility check for scheduled
  history, not history itself: no retention policy, no threshold alerting. It skips itself
  where `pg_cron` is absent rather than failing.

### Changed

- `lock_tree_actions()` keeps its signature but now returns prose: no runnable statements, no
  semicolons, every line a comment, and a line pointing at `lock_tree_command()`. **This is a
  breaking change for anything parsing its output**, deliberately: the old text claimed to be
  executable and was not.
- `SET lock_tree.actions = off` suppresses `lock_tree_actions()` entirely, for anyone who would
  rather read the roots as the columns `lock_tree_roots()` already gives them. A pure-SQL
  extension can read and test a placeholder GUC without declaring it; `off`, `false`, `no` and
  `0` all switch it off.
- The version guard now says what a backport would cost rather than just refusing. On 13 and
  earlier the extension refuses to install, and the error states that `pg_locks.waitstart` is the
  only blocker and that everything else works on 9.6+. Verified by patching out the three
  `waitstart` references and running the real thing on 13: the tree, roots, depths, paths and
  `blocked_by` were all correct, with only wait age empty.
- `.forgejo/workflows/test.yml` loads `pg_lock_tree--0.3.sql`, and its note on why there is no
  `command:` override now covers `pg_cron` as well as `max_prepared_transactions`.
- `scripts/check-install.sh` verifies `lock_tree_command()` and `lock_tree_lines()` exist and
  are callable, and reports whether `pg_cron` is preloaded, so a skip in `test/06_cron.sql` is
  explained rather than mysterious.
- `scripts/lint-docs.sh` (`make lint-docs`, `make check`) and `.forgejo/workflows/lint.yml`:
  checks the documentation's factual claims against the code, since docs rot silently and
  nothing else would notice. Version agreement across `pg_lock_tree.control`, `README.md` and
  `CHANGELOG.md`; every object the docs name is defined in the release SQL; every SQL file is
  installed by the Makefile; every file and test the docs link to exists; each test's `plan()`
  matches its assertions and each `skip()` agrees with its plan; no em-dashes or en-dashes.
  Needs no database, so it runs as its own CI job rather than inside the test matrix.

### Not changed

`pg_lock_tree` still needs no `shared_preload_libraries`. `pg_cron` is a dependency of the test
harness, preloaded in the `pg-test` images so `test/06_cron.sql` has something to schedule. The
other five test files run and pass without it.

## 0.2 (2026-10-04)

Rendering and ergonomics only. The `lock_tree` view's columns, values and semantics are
unchanged and still carry full, unabbreviated names, so anything selecting from the view or
grepping for `AccessExclusiveLock` keeps working. `ALTER EXTENSION pg_lock_tree UPDATE` moves an
existing installation in place; verified from a clean 0.1 install.

### Added

- `lock_tree_text_short(query_width int DEFAULT 100)`: the same tree with abbreviated lock
  modes and session states. Measured at **17% narrower** on a 61-session incident, and the
  default query width is larger precisely because the abbreviations gave the room back.
- `lock_tree_actions()`: one command per root blocker, ordered by how many sessions each
  unblocks, each carrying its blast radius (`blocks N session(s), chain depth D`) on the same
  line. **Deliberately separate from the tree:** with a hundred sessions stuck the tree is
  already a wall of text, and a command on every line would double it. Superseded in **0.3**,
  which found the command was not actually pasteable; see the 0.3 entry.
- `lock_tree_age(interval)`: `4s`, `1m30s`, `2h05m`. Applies to both text forms.
- `lock_tree_mode_short(text)`, `lock_tree_state_short(text)`: `AX`, `idle-in-tx`. Values not
  in the tables pass through unchanged rather than being guessed at.
- `scenarios/`: seven incidents built with `dblink`, each queried both by this extension and
  by the published recursive CTE, with both outputs captured.
- `test/05_formatting.sql`: pins the exact output of the helpers above, since the scenario
  suite derives its width measurements from them.

### Changed

- `lock_tree_text()` output layout. The root line is now `pid  state  age  app  query` rather
  than `pid  [state, xact age]  app (user@db)  query`; waiter lines carry a compact wait age and
  the lock mode without the word "for". Same signature, same defaults, and the per-line
  suggestion moved out to `lock_tree_actions()`.
- `Makefile` now installs update scripts. Listing `pg_lock_tree--0.1--0.2.sql` in `DATA` does
  not work. PGXS copies `DATA` by name and an update path is found by a different convention, so
  so there is an explicit `install-upgrades` target.
- `.forgejo/workflows/test.yml` loads the then-current `pg_lock_tree--0.2.sql`.

### Scenario results

| scenario | waiting | published CTE | pg_lock_tree |
|---|---|---|---|
| 1 nightly batch | 4 | 4 | 4 |
| 2 three chains | 4 | 4 | 4 |
| 3 row locks | 2 | 2 | 2 |
| 4 wide queue | 60 | 60 | 60 |
| 5 advisory locks | 2 | 2 | 2 |
| 6 deadlock | 2 | 2 | 2 |
| 7 prepared transaction | 2 | **0** | 2 |

Coverage ties almost everywhere, and the suite reports that rather than overclaiming. The real
differences are that the published form times out when run verbatim (`s1`, `s4`), returns 40
rows for a 2-session deadlock (`s6`), and cannot see a blocker that has no `pg_locks.pid`
(`s7`).

## 0.1 (2026-10-03)

First release. Pure SQL, PostgreSQL 14+.

### Added

- `lock_tree` view: every session in a lock-wait chain, with `root_pid`, `depth`, `path`,
  `blocked_by`, `state`, `waiting_for`, `wait_age`, `xact_age`, `state_age` and `query`.
- `lock_tree_roots()`: head-of-line blockers only, ordered by how many sessions each one
  blocks, with `blocked_sessions`, `max_depth`, `longest_wait` and a `suggested_action`.
- `lock_tree_text(query_width int DEFAULT 60)`: the tree as indented text for psql.
- A session blocked by several blockers is placed on its deepest chain, so the queue order
  reads top to bottom rather than fanning out.
- Prepared transactions appear as a root at pid `0`.
- Relations locked in another database are shown by OID, since names only resolve in the
  current database.
- 31 pgTAP tests across four files, run against PG 14 to 19 by `scripts/matrix.sh` and CI.

### Fixed since the first draft

- **A wait-for cycle no longer empties the tree.** Root finding required a blocker that was
  not itself blocked. In a deadlock every session in the cycle is blocked, so the component
  matched nothing and `lock_tree` returned no rows, precisely when an operator most wants
  output. The walk is now seeded from every blocker and each session in a rootless cycle is
  reported as its own depth-0 root. `test/03_deadlock.sql` builds a real two-session cycle
  and covers this.
- **The documented monitoring grants were incomplete.** `GRANT pg_read_all_stats` alone still
  failed with `permission denied for view lock_tree`; `GRANT SELECT ON lock_tree` is also
  required. `test/02_permissions.sql` pins both halves.

### Notes

- `pg_blocking_pids()` briefly takes the lock manager's shared state, so the view calls it
  only for sessions already waiting on a heavyweight lock. Sample every few seconds at most,
  never in a tight loop.
- Behaviour that needs `max_prepared_transactions > 0` (the prepared-transaction path) is
  covered by `test/04_prepared.sql`; the shared internal compose file sets it.