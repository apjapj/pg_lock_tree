# Security policy

## Supported versions

| Version | Supported | Why |
|---|---|---|
| 1.7.0 | **yes** | every function pins its `search_path`, and the scripts bind only to `pg_catalog`; the only version without the issues below |
| every version before 1.7.0 | **no** | see below; update with `ALTER EXTENSION pg_lock_tree UPDATE` |

**Every version before 1.7.0, from 0.4 on, when `lock_tree_sample()` was added: a role allowed to
run `lock_tree_sample()` can run code with the rights of the extension's owner.** The function is
`SECURITY DEFINER`, and its `search_path` named `pg_catalog` without `pg_temp`, which PostgreSQL then
searches first for relations. From 1.0.1 that is the roles granted `EXECUTE` on it, such as the
`monitoring` role INSTALL.md describes; in 0.4 to 1.0.0 `EXECUTE` was granted to `PUBLIC`, so it was
any role that could connect. Fixed in 1.7.0, recorded as `defects/sample-temp-first`, and caught by
`test/35_search_path.sql`. Until you can update, revoke the grant from every role but the owner and
run the sampler as the owner:

```sql
REVOKE EXECUTE ON FUNCTION lock_tree_sample() FROM monitoring;
```

**Every version before 1.7.0: a role that can create objects in the schema pg_lock_tree is installed
in can make a later reader of the `lock_tree` view run code with that reader's rights.** A view's
query is bound to its operators and functions when the view is created, in the search_path of the
role running `CREATE EXTENSION` or `ALTER EXTENSION UPDATE`, and that path starts with the
extension's schema. A look-alike operator or function created there beforehand, fitting better than
the catalog one, is bound into the view for good; whoever reads the view runs it, a superuser
included. `lock_tree_replay_samples`, added in 0.14, has the same exposure. Fixed in 1.7.0: its scripts
resolve every name in `pg_catalog` alone, and the update re-creates both views, which replaces a
binding an earlier install picked up. `scripts/check-install-binding.sh` checks both installs and
the update in CI. Until you can update, make sure no role you do not trust can create objects in
that schema (on PostgreSQL 14, `REVOKE CREATE ON SCHEMA public FROM PUBLIC` if it is installed in
`public`; 15 and later already work that way).

The other functions of those versions run with the caller's rights and are not affected in the same
way, but they follow the caller's `search_path` too, so a role that can create objects in a schema
on another role's path could put a look-alike function or operator in front of the catalog one.
1.7.0 pins all of them.

1.1.11 also cannot be installed with `make install`, and updating *through* it removes `EXECUTE`
grants on two functions (INSTALL.md says how to restore them).

Fixes are made on `main` and released as a new version. Released tags are not edited.

## Reporting a vulnerability

**Do not open a public issue.** There are two ways to report privately, and either is fine.

**By e-mail: security@slonik.vip.** This works today, and it keeps working: the
address does not depend on anything about this repository.

**By GitHub:** the **Report a vulnerability** button, on this repository's Security tab, under
Advisories. A report there is a private advisory that only you and the maintainers can see, and you
are credited on it. GitHub offers this on public repositories only, so it appears here once this
repository is public; the e-mail above is the channel that works either way.

Either way, please include the pg_lock_tree version (`SELECT extversion FROM pg_extension WHERE extname =
'pg_lock_tree'`), the PostgreSQL major version, the roles the statements ran as and its grants, and the
smallest set of statements that shows the problem.

You will get an acknowledgement within 7 days. This is a small project maintained in spare time, so
there is no fixed date for a fix; you will be told what is planned, and credited in the CHANGELOG
unless you ask not to be.

## What counts

pg_lock_tree is pure SQL and runs inside the database with the privileges INSTALL.md describes, so the
issues that matter most are about privilege:

- a role reading something its grants should hide, for example another user's query text without
  `pg_read_all_stats`;
- `lock_tree_sample()`, the one `SECURITY DEFINER` function, usable to do more than insert its fixed
  column list, to read unredacted query text, or to run code as its owner (from 1.7.0 every
  function's `search_path` is pinned to `pg_catalog, pg_temp`, `pg_temp` last on purpose);
- any function following a caller's `search_path` to an object someone else put there;
- a role able to page people, write history or change thresholds without the grant INSTALL.md says it
  needs;
- an update script that changes or drops grants silently (as 1.1.11 did, and which is documented).

Lock data shown to a role that is entitled to see it is not a vulnerability, and neither is a monitoring
query's cost on a large server; those are ordinary issues.
