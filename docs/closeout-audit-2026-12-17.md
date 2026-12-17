# pg_lock_tree 1.5.3 close-out audit, 2026-12-17

**Audited tree:** `7a6928f37946be35ad758e94a14bd1046dbd46e9` on `main`. The origin remote still pointed at this commit when the audit closed; main had not moved. Version 1.5.3 is the candidate; 1.5.2 is the public release.

**Scope:** close-out audit of the 1.5.3 candidate: upgrade paths, the 1.5.3 prepared-transaction fix and its neighbours, Act command safety, privileges and security, history/alerts/notify, documentation and the release route, and test-suite honesty. Every finding carries the command or file/line evidence used. No SQL, test, CI, packaging or release file is changed here. No tag, merge, approval, review, comment, release, GitHub push or PGXN upload was performed.

**Status:** findings only. This document is the only file added by the audit branch.

## Findings

| ID | Severity | One line | Status |
|---|---|---|---|
| PLT-01 | High | README/INSTALL/SECURITY say 1.5.3 is already the public release on GitHub and PGXN, but no v1.5.3 tag exists and `make lint` fails without a waiver | Open; Piotr decision on release wording and tag timing; blocks tag |
| PLT-02 | High | The prepared release archive strips executable bits from every script, so the documented `./scenarios/run.sh` fails with `Permission denied` | Open; blocks tag; rebuild archive after fix |
| PLT-03 | Medium | `test/16_duration_resolved.sql` is timing-dependent and failed intermittently on PostgreSQL 14 | Open; blocks a reliably green tag gate |
| PLT-04 | Medium | Negative and NULL `older_than` values are not uniformly rejected by prune/archive functions; a negative interval deletes or moves all rows including future rows | Open; Piotr decision whether in 1.5.3 or 1.5.4 |
| PLT-05 | Medium | INSTALL and reference say `lock_tree_replay_samples` works with no grant; it is denied with `permission denied for view` | Open; docs correction recommended before tag |
| PLT-06 | Low | `test/14_deadlocks.sql` calls `finish()` in the middle of the file and prints a misleading TAP plan diagnostic on every run | Open; not a tag blocker |
| PLT-07 | Low | INSTALL says v1.1.14 and v1.5.0 tags exist on the origin; neither tag exists | Open; not a tag blocker |
| PLT-08 | Low | `lock_tree_command()` emits cancel/terminate for any live root session, including a superuser root, with no backend-type filter; autovacuum and walsender cases were not constructed | Open; Piotr decision; not a tag blocker |
| PLT-09 | Low | A mutation of the per-root notify flag (`IF root_fired` to `IF fired > 0`) is not caught by the pgTAP suite; the separate check-alert script covers that scenario | Open; add a pgTAP assertion; not a tag blocker because CI runs check-alert |

## Evidence run

Six exact-name containers, one per major (14, 15, 16, 17, 18, 19.0), were used and removed with `docker rm -f -v`; none remain. The server versions were 14.25, 15.20, 16.16, 17.12, 18.7 and 19.0.

| Check | 14 | 15 | 16 | 17 | 18 | 19.0 | How |
|---|---|---|---|---|---|---|---|
| `test/*.sql` through psql, 642 assertions | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | Every file ran; test/14 printed `# Looks like you planned 38 tests but ran 30` on every major (PLT-06) |
| `scripts/check-upgrade.sh` | all paths pass | all paths pass | all paths pass | all paths pass | all paths pass | all paths pass | 1.0.0 through 1.5.2 to 1.5.3; all catalog fingerprints match fresh; 1.1.8 guards pass |
| 1.5.2 to 1.5.3 data preservation | history 2, archive 1, alert 1, deadlock 1 | not separately rerun | not separately rerun | not separately rerun | same counts | same counts | Fresh 1.5.2 database, inserted rows, `ALTER EXTENSION ... UPDATE TO '1.5.3'` |
| Uninstall and reinstall | pass | pass | pass | pass | pass | pass | `DROP EXTENSION` left 0 relations and 0 functions; reinstall returned 1.5.3 |
| `pg_dump` and restore with extension installed | not run | not run | not run | not run | pass | not run | Dump contained only `CREATE EXTENSION ... pg_lock_tree`; restore created 1.5.3 with all four tables empty |
| `scripts/check-examples.sh` | 89 statements, 0 failed | same | same | same | same | same | 55 planned cleanly, 34 not planned (placeholders/meta/DDL), 0 failed |
| `scripts/check-install.sh` | all checks passed | all checks passed | all checks passed | all checks passed | all checks passed | all checks passed | Includes queries, prepared-root column, alert table, optional features |
| `scripts/check-schema.sh` | pass | not run | not run | not run | pass | pass | Private-schema install and pinned-search-path checks |
| `demo.sql` and `scenarios/run.sh` | not run | not run | not run | not run | pass | not run | Run from the unpacked archive with `bash`; `./scenarios/run.sh` failed because of PLT-02 |
| `scripts/check-alert.sh` | not run | not run | not run | not run | pass | not run | Two-root escalation/quiet case, resolution and re-block case passed |
| `scripts/check-deadlock.sh` | not run | not run | not run | not run | pass | not run | Real deadlock counter moved and sample recorded it |
| `scripts/lint.sh` | fail 1 of 731 | same | same | same | same | same | Only failure is PLT-01; with `LINT_ALLOW_UNTAGGED_RELEASE=1` all 731 pass |
| `scripts/release.sh` dry run | pass | n/a | n/a | n/a | n/a | n/a | Named head and tree, no writes |
| `scripts/release.sh --prepare` | pass | n/a | n/a | n/a | n/a | n/a | Archive built, 201 entries (200 tree files plus META.json); gitleaks and internal-ref checks clean; detect-secrets and validate_pgxn_meta were not installed and were skipped with warnings |
| Archive fresh install + test suite | 641 ok, 1 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | 642 ok, 0 not ok | PG14 failure was test/16 not ok 13 (PLT-03) |

## 1. Upgrade paths

**Result:** no finding in the catalog comparison or data preservation. One release-gate finding (PLT-01) and one archive-mode finding (PLT-02) belong to the release route.

- `EXT=pg_lock_tree ./scripts/check-upgrade.sh` ran inside each of the six containers. It compared 2332 fingerprint lines on 14-16, 2344 on 17 and 2365 on 18-19.0. Every path from `1.0.0` through `1.5.2` to `1.5.3` reported `ok`, including the SQL-only versions `1.1.14` and `1.5.0` that have no tag on the origin. The fresh and updated catalogs matched for functions, view definition, tables, columns, constraints, indexes, comments, ACLs, ownership and `extconfig`.
- The 1.1.8 guards passed on all six: the direct path is `1.1.8--1.1.10--...--1.5.3`, a view in another schema is refused and rolls back to 1.1.8, and an explicit update to 1.1.9 still gives the old message.
- **History, alert and deadlock state across 1.5.2 to 1.5.3:** on PG14, PG18 and PG19.0, a fresh 1.5.2 database was given two history rows, one archive row, one alert row and one deadlock row. After `ALTER EXTENSION pg_lock_tree UPDATE TO '1.5.3'`, `extversion` was 1.5.3 and all four counts were unchanged. The 1.5.2 to 1.5.3 script uses `CREATE OR REPLACE VIEW` and `CREATE OR REPLACE FUNCTION` and does not touch table data or grants.
- **Uninstall/reinstall:** on all six, `CREATE EXTENSION`, `DROP EXTENSION`, a catalog count for `public.lock_tree%` relations and functions (both 0), then `CREATE EXTENSION` returned 1.5.3.
- **Dump/restore:** on PG18 a database with rows in all four tables was dumped with `pg_dump -d ... --no-owner --no-privileges`. The dump contained only `CREATE EXTENSION IF NOT EXISTS pg_lock_tree WITH SCHEMA public;` and no `COPY` or table data for `lock_tree_history`, `lock_tree_history_archive`, `lock_tree_alert` or `lock_tree_deadlock`. Restoring into a fresh database with the extension files installed created 1.5.3 and all four tables were empty. This matches INSTALL.md:647-671.

## 2. Correctness of the 1.5.3 fix and its neighbours

**Result:** no finding. The 1.5.3 view fix behaves consistently across the consumers tested.

- `test/30_prepared_chain.sql` passed all 76 assertions on all six majors. It covers a two-deep and three-deep chain behind one prepared root, two prepared roots with two-deep chains, a waiter behind both a prepared transaction and a session, an ordinary deadlock and an ordinary session-root chain.
- A separate PG18 fixture checked relation locks held by a session, row/transactionid waits, a backend exiting while waiting, an advisory-lock scenario through the scenario suite, and a prepared transaction with a gid containing quotes and semicolons. For the relation, row and transactionid cases, `lock_tree`, `lock_tree_wide`, `lock_tree_root_holds` and `lock_tree_command` agreed: root depth 0, waiter depth 1, correct held mode and waiting mode, and the root's command only. When the waiter was terminated, `lock_tree` returned from 2 rows to 0; the root remained but had no blocked sessions, so it was no longer a tree root. The scenario suite's advisory-lock case `s5_mixed_locks` returned 2 waiting sessions for both the standard recursive CTE and the extension.
- **Prepared gid with odd characters:** `PREPARE TRANSACTION 'g''id; -- odd'` produced a root at pid 0 with `root_object = AccessExclusiveLock on public.lt215_c`; `lock_tree_roots()` printed `ROLLBACK PREPARED '<gid>'` as a placeholder, not the gid, and `lock_tree_command()` returned 0 rows. No command injection was observed.
- The 1.5.3 test file's view consumers (view, text, short text, wide, summary, roots, root_holds, backend, actions, command, history sampling, notify and notify_resolved) agreed on the same prepared-chain fixture. `lock_tree_backend(0)` returns no row because a prepared transaction has no backend; that is the documented shape, not a disagreement in the chain data.

## 3. Safety of the Act functions

**Result:** one Low decision finding (PLT-08), plus the maintenance-function input finding (PLT-04).

- **Own backend:** a session held an ACCESS EXCLUSIVE lock on a table while a second session waited. From the holding session, `lock_tree_roots()` returned `root_pid` equal to `pg_backend_pid()` with `suggested_action = 'This is your own session, so there is nothing to terminate. Re-run from another connection.'`; `lock_tree_command()` returned 0 rows. This is safe.
- **Prepared transaction:** `lock_tree_command()` returned 0 rows for pid 0. `lock_tree_roots()` returned the placeholder instruction `SELECT gid FROM pg_prepared_xacts, then ROLLBACK PREPARED '<gid>'.`; it does not interpolate a gid, so quotes and odd characters in the gid cannot escape the placeholder.
- **Superuser session root:** a superuser session held a lock and was the root. `lock_tree_roots()` returned `Idle in an open transaction. SELECT pg_terminate_backend(3752);` and `lock_tree_command()` returned `SELECT pg_terminate_backend(3752);`. The function does not filter on `rolsuper` or `backend_type`; a superuser caller can therefore terminate another superuser session, and a monitoring role can print the command even if it lacks signal privilege. This is PLT-08 (Piotr decision).
- **Autovacuum, walsender or replication backend:** not constructed. The code path in `lock_tree_command()` (pg_lock_tree--1.5.3.sql:1223-1234) selects from `lock_tree_roots()` and filters only `root_pid <> 0` and `root_pid <> pg_backend_pid()`; it has no `backend_type` filter. I did not find a reliable way to hold a walsender or autovacuum worker as a root in the audit window, so I do not claim an observed command for those cases.
- **Pid reuse:** the Act commands are computed from the live `lock_tree` view, not from stored pids, so there is no stored-pid command to execute after reuse. Alert state is keyed by pid and root_object in `lock_tree_alert`; I did not construct a real pid-reuse collision. The comment at pg_lock_tree--1.5.3.sql:1945-1946 that says a pid "will never be reused" is factually wrong, but no observed Act command used a stale pid.
- **Quoting database/role names:** commands contain only `pg_cancel_backend(pid)` or `pg_terminate_backend(pid)` with an integer pid; no database, role or table name is interpolated into a command. `lock_tree_roots()` and `lock_tree_actions()` render names as text, not SQL. No quoting defect was found.

## 4. Privileges and security

**Result:** one documentation truth finding (PLT-05). No privilege escalation or query-text leak was found in the tested role matrix.

- The documented least-privilege role was created with `pg_read_all_stats`, `USAGE ON SCHEMA public`, `SELECT ON lock_tree`, `SELECT ON lock_tree_history` and `EXECUTE ON FUNCTION lock_tree_sample()`. A second role had only `SELECT ON lock_tree`; a third had no grants.
- **No-grant role:** `lock_tree`, `lock_tree_roots()`, `lock_tree_text()`, `lock_tree_sample()`, `lock_tree_history_size()` and `lock_tree_replay_samples` all failed with `permission denied for view lock_tree` (or the function/table named in the error). The view is not readable by PUBLIC; the function `lock_tree_roots()` is PUBLIC executable but its body reads the view, so the view check fails first. This is the documented "two grants" behavior.
- **SELECT-on-view role without `pg_read_all_stats`:** `SELECT ... FROM lock_tree` returned 0 rows while another superuser pair was blocked. It did not leak the other roles' query text or sessions.
- **Monitoring role with both grants:** `lock_tree`, `lock_tree_roots()`, `lock_tree_text()`, `lock_tree_wide()`, `lock_tree_summary()`, `lock_tree_backend(pid)`, `lock_tree_root_holds()`, `lock_tree_actions()`, `lock_tree_command()`, `lock_tree_statements()`, `lock_tree_history_size()`, `lock_tree_incidents()`, `lock_tree_duration()`, `lock_tree_history_statements()`, `lock_tree_sample()` and history reads all worked. The role saw the superuser blocker's query text because it held `pg_read_all_stats`; that is the documented grant's purpose.
- **Functions needing extra grants:** `lock_tree_notify()` failed with `permission denied for table lock_tree_alert` until all four alert-table privileges were granted; `lock_tree_prune()` failed with `permission denied for table lock_tree_history`; `lock_tree_archive_find()` failed with `permission denied for function lock_tree_archive_find`; `lock_tree_prune_alerts()` failed with `permission denied for table lock_tree_alert`. INSTALL.md:239-241 and 301-304 acknowledge that these errors name the object rather than the missing privilege; the errors were observed as documented.
- **PLT-05:** INSTALL.md:249-253 and docs/reference.md:11-13 say `lock_tree_replay_samples` is a view that runs with definer's rights and can be read "with no grant at all." The installed view has `relacl = NULL` (owner-only default). As both the no-grant role and the monitoring role without an explicit grant on the view, `SELECT count(*) FROM lock_tree_replay_samples` returned `ERROR: permission denied for view lock_tree_replay_samples`. Definer rights apply to the underlying table access, not to the view's own SELECT privilege. The docs need to say the view needs `SELECT` (or the view needs an explicit grant, which would be a code change).
- **SECURITY DEFINER and search_path:** the only SECURITY DEFINER function is `lock_tree_sample()` (pg_lock_tree--1.5.3.sql:2384-2390), with `SET search_path = pg_catalog` and `SET lock_timeout = '1s'`; `lock_tree_redact()` also pins `search_path = pg_catalog` (lines 2237-2243). `EXECUTE` on `lock_tree_sample()` is revoked from PUBLIC (line 2503). No writable table or function was found granted to PUBLIC; `lock_tree_alert` and history tables have no PUBLIC grants. The `lock_tree_replay_samples` view is not `security_invoker` on PostgreSQL 14, which is the documented inconsistency; its ACL still denies PUBLIC.

## 5. History, alerts and notify

**Result:** one Medium input-validation finding (PLT-04); no other finding.

- **Sampler under load/lock:** holding `ACCESS EXCLUSIVE` on `lock_tree_history` and calling `lock_tree_sample()` on PG14 failed after 1002 ms with `canceling statement due to lock timeout`, as the function's `SET lock_timeout = '1s'` promises. The function's error text included the full SQL body because PostgreSQL reports the failing SQL function statement; it contains no data or credentials.
- **Read-only/standby behaviour:** on PG14 a `BEGIN READ ONLY` transaction could read `lock_tree` and `lock_tree_summary()`, but `lock_tree_sample()` failed with `cannot execute SELECT in a read-only transaction`. A real physical standby was not built in this audit, so standby `pg_is_in_recovery` and replay behaviour are **not tested**; the read-only simulation is consistent with the sampler failing on a standby.
- **Retention and prune odd values (PLT-04):** in a PG18 scratch database:
  - `SELECT lock_tree_prune(NULL)` returned 0 and left all 3 rows; no error.
  - `SELECT lock_tree_prune(interval '0')` removed 2 old rows and left 1 future row.
  - After reinserting old, recent and future rows, `SELECT lock_tree_prune(interval '-1 day')` removed 4 rows, including the future row, and left 0.
  - `CALL lock_tree_prune_batched(NULL)` printed `NOTICE: lock_tree_prune_batched: removed 0 history rows older than <NULL>` and did not error.
  - `CALL lock_tree_archive(NULL)` correctly errored `lock_tree_archive() needs older_than, got NULL`.
  - `CALL lock_tree_archive(interval '-1 day')` printed `NOTICE: lock_tree_archive: moved 2 history rows older than -1 days into lock_tree_history_archive` and moved the future row as well as the old one.
  - `lock_tree_prune(older_than)` and `lock_tree_archive(older_than)` compute `sampled_at < statement_timestamp() - older_than`; a negative interval makes the cutoff a future time. The smallest fix is to reject `older_than IS NULL OR older_than < interval '0'` consistently in `lock_tree_prune()`, `lock_tree_prune_batched()` and `lock_tree_archive()`, and add tests for all three odd inputs.
- **Alert escalation/dedup:** `scripts/check-alert.sh` passed on PG18, including two roots where one escalates and the other stays quiet, a cleared notice, and a root that returns while being resolved. `test/11_alert.sql`, `test/13_prepared_roots.sql`, `test/26_resolve_reblock.sql` and `test/30_prepared_chain.sql` passed on all six.
- **Payload size:** `test/30_prepared_chain.sql` exercises prepared roots with long table names and multiple roots; `scripts/check-alert.sh` exercises multiple roots. No NOTIFY failure was observed. I did not construct an 8000-byte payload with many simultaneous roots or a deliberately enormous channel/application name; the payload fields are bounded by PostgreSQL name limits and `first_waiting_for` is truncated to 60 characters by `lock_tree_wide()` (pg_lock_tree--1.5.3.sql:1395-1396), but the 8000-byte boundary was not tested directly.
- **PostgreSQL 14 to 19.0 differences:** all six ran the full pgTAP suite, scenarios/demo checks and upgrade paths; no version-specific difference was observed in the tested cases. `pg_blocking_pids`, wait events and lock modes behaved as expected on each major.

## 6. Docs against reality and the release route

**Result:** PLT-01, PLT-02, PLT-05, PLT-06, PLT-07 are the documentation/release findings. The README/INSTALL SQL examples and install checks pass.

- `scripts/check-examples.sh` on all six: 89 example statements, 55 plan cleanly, 34 not planned, 0 failed. `scripts/check-install.sh` passed on all six. `scripts/check-schema.sh` passed on 14, 18 and 19.0. `demo.sql` passed on PG18. `bash scenarios/run.sh` passed on PG18; `./scenarios/run.sh` from the unpacked archive failed with `Permission denied` because of PLT-02.
- **PLT-01:** `README.md:16` says `Current release | **v1.5.3**`; `INSTALL.md:41-44` says `The 1.5.3 release is on PGXN`; `INSTALL.md:65-70` says `git checkout v1.5.3` and lists v1.5.3 among GitHub tags; `SECURITY.md:7` marks 1.5.3 as `the current release`. On the origin, `git tag --list v1.5.3` and `git ls-remote --tags origin 'refs/tags/v1.5.3*'` both returned nothing. `scripts/lint.sh` returned `1 of 731 checks failed` with `control version is 1.5.3 but there is no v1.5.3 tag`; with `LINT_ALLOW_UNTAGGED_RELEASE=1` all 731 checks passed. The task states 1.5.2 is public and 1.5.3 is the candidate. The release text needs to say candidate/unreleased until the tag exists, or the tag must be cut before the release text is presented as public. This is Piotr's decision on wording and tag timing.
- **PLT-02:** `scripts/release.sh --prepare` built `/tmp/pg_lock_tree-release.fARx37/out/pg_lock_tree-1.5.3.zip` with 201 entries: the 200 files of the tree plus `META.json`. `zipinfo -l` showed `?rw-r--r--` for `scenarios/run.sh`, `scripts/check-examples.sh` and `scripts/release.sh`, while `git ls-files -s` shows mode `100755` for all three. `scripts/pgxn-meta.py:186` hard-codes `info.external_attr = 0o644 << 16`. Extracting the archive and running `./scenarios/run.sh` gave `sh: 1: ./scenarios/run.sh: Permission denied`; `bash scenarios/run.sh` passed. `docs/release.md:145-146` tells the post-release test to run `./scenarios/run.sh`, so the archive does not work as written. The smallest fix is to preserve each file's mode in the zip (for example `info.external_attr = (path.stat().st_mode & 0o777) << 16`), add a mode check to the archive scan, and rebuild the archive.
- **PLT-03:** `test/16_duration_resolved.sql:193` sleeps one second four times; `:still_max` is computed at lines 199-202 and asserted `<= 5` at lines 223-224, while the fixture's expected slow duration is allowed to be between 1.5 and 6 seconds at lines 153-158. In the archive suite on PG14 the file returned `not ok 13` and `# Looks like you failed 1 test of 19`; repeated five times, four runs failed (one with `not ok 6` and `not ok 13`, three with `not ok 13`), while the same file passed on PG15-19 and passed in an earlier non-archive PG14 run. The fix is to make the assertion independent of wall-clock duration (compare `still_max` with the pre-loop maximum or derive the bound from the fixture's own measured span) and rerun the archive matrix.
- **PLT-06:** `test/14_deadlocks.sql:247` calls `SELECT * FROM finish();` before the participants section at lines 256 onward. Every run printed `# Looks like you planned 38 tests but ran 30` before `ok 31` through `ok 38`, even though all 38 assertions passed. Move `finish()` to the end of the file.
- **PLT-07:** `INSTALL.md:69-70` says `v1.1.1 through v1.1.14, plus v1.5.0 and v1.5.1, exist only on the author's Forgejo`. `git ls-remote --tags origin` has no `v1.1.14` and no `v1.5.0` (it has `v1.5.1`). `docs/roadmap.md:102-104` itself says `v1.1.14` was never tagged anywhere. Correct the tag list.
- **Changelog/META/control:** control, `pg_lock_tree--1.5.3.sql`, CHANGELOG top entry and generated `META.json` all say 1.5.3; maintainer in `pgxn.toml` and `META.json` is `Piotr Adamiak <maintainer@slonik.vip>`, licence PostgreSQL, PostgreSQL floor 14.0.0. No mismatch found there.
- **Release archive contents:** the archive has one top-level directory `pg_lock_tree-1.5.3`, contains the 200 tracked files plus `META.json`, and no `.git`. `scripts/check-internal-refs.sh` and gitleaks reported no findings. `detect-secrets` and `validate_pgxn_meta` were not installed in the audit environment, so those two scans were skipped with the script's warnings; that is a coverage limit, not a finding.

## 7. Test suite honesty

**Result:** four of five mutations were caught; one was not (PLT-09). PLT-03 and PLT-06 are separate test-suite findings above.

The five mutations were applied one at a time to a scratch copy of the unpacked 1.5.3 archive on PG18, installed with `make install`, and the full `test/*.sql` suite was run. The original archive was restored after each mutation.

| Mutation | Function/area | Result |
|---|---|---|
| M1: prepared walk condition changed to `AND w.root_object IS NULL` | 1.5.3 prepared-chain view fix | Caught: test/30_prepared_chain.sql failed 39 of 76 assertions, including chain depth, text indentation, wide, summary, roots, actions, history, notify and resolve |
| M2: prepared suggestion changed from `ROLLBACK PREPARED ''<gid>''.` to `ROLLBACK PREPARED ''<gid''.` | `lock_tree_roots()` | Caught: test/30 not ok 17 |
| M3: `IF root_fired THEN` changed to `IF fired > 0 THEN` | `lock_tree_notify()` per-root flag | **Not caught by `test/*.sql`**: no `not ok` in any test file. The separate `scripts/check-alert.sh` has a two-root quiet/escalation assertion and passed on the clean tree; it is run by the install-path CI job, but the pgTAP suite itself has no assertion for this regression |
| M4: `AND w.depth > 0` changed to `AND w.depth >= 0` | `lock_tree_duration()` root-to-waiter join | Caught: test/17_duration_by_application.sql failed 2 of 21; test/19_index_usage.sql failed 3 of 20 |
| M5: sample redaction branch changed to store raw query text | `lock_tree_sample()` redaction | Caught: test/02_permissions.sql failed 1 of 10; test/21_redaction.sql failed 7 of 34 |

`test/30_prepared_chain.sql` itself passed all 76 assertions on the clean tree on all six majors, so the 1.5.3 regression is well pinned. The M3 gap should be closed with a pgTAP case in test/11 or test/30 that has one root escalate and a later root remain notable but unchanged, asserting only one notification is delivered.

## What was not tested

- **Real physical standby:** not tested. No standby container was built; a `BEGIN READ ONLY` transaction on PG14 was tested and showed reads work while `lock_tree_sample()` fails with `cannot execute SELECT in a read-only transaction`. Replication CI claims are not rerun here.
- **Autovacuum and walsender as root blockers:** not constructed. The Act function has no backend-type filter; the superuser case was constructed and recorded, but no observed autovacuum/walsender command is claimed.
- **Real pid-reuse collision in `lock_tree_alert`:** not constructed. Live Act commands read the current tree; stored alert state is keyed by pid/root_object and could collide on reuse, but this was not demonstrated with a real reused backend pid.
- **8000-byte NOTIFY boundary:** not directly constructed with a maximal many-root/long-name fixture; multi-root tests and prepared-root tests passed, and the payload fields are bounded, but the exact boundary was not hit.
- **`detect-secrets` and `validate_pgxn_meta`:** not installed in the audit environment, so those two release scans were skipped with warnings; gitleaks and internal-reference checks ran and were clean.
- **All 28 update paths with populated data:** catalog comparison covered all 28 starting versions on all six; populated-state preservation was tested from 1.5.2 on PG14, PG18 and PG19.0 only.
- **`pg_upgrade` across major versions:** not tested; only same-major `CREATE EXTENSION` and `ALTER EXTENSION` paths were run.
- **Managed-instance/pg_tle install:** not tested.
