#!/usr/bin/env bash
# scripts/check-install-binding.sh
# Some parts of an extension are bound when the install or update script creates them, in the
# installer's search_path, which starts with the extension's schema: view queries, SQL-standard
# function bodies, column defaults, constraints and index expressions. An operator or function planted
# in that schema beforehand, with arguments that fit better than pg_catalog's, stays bound.
#
# The check, in three steps:
#   1. install into a clean schema and read from pg_depend every pg_catalog function and operator the
#      extension's members are bound to;
#   2. for each of those, plant look-alikes in the target schema: same name and result type, one
#      argument replaced by another common type, so wherever the call relies on a coercion the
#      look-alike fits better (a probe confirms that such a plant binds an unqualified body);
#   3. install into that schema fresh; and, separately, plant what the previous release is known to
#      bind, install it (it must bind them), and run ALTER EXTENSION UPDATE, which has to replace every
#      such binding. Then no member may depend on anything outside pg_catalog and the extension.
#
# Usage:  EXT=pg_lock_tree scripts/check-install-binding.sh   (libpq env vars pick the server; needs superuser)
# AUDIT_VERSION=0.4 instead installs only that version, with the plant in place, and reports what it
# binds: how to tell which published versions are affected.
# Exit 0 = nothing binds outside pg_catalog; 1 = something does (listed); 3 = could not run.
set -euo pipefail

EXT=${EXT:-pg_lock_tree}
PREV=${PREV:-1.6.0}
DB=${PREFIX:-ibchk}_$$
PSQL=(psql -X -q -v ON_ERROR_STOP=1 -At)
ERR=$(mktemp)
trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true; rm -f "$ERR"' EXIT
cant() { echo "check-install-binding: $*" >&2; exit 3; }

newdb() { dropdb --if-exists "$DB" >/dev/null 2>&1 || true; createdb "$DB" >/dev/null 2>&1 || cant "cannot create a database"; }

# Member objects whose definitions are bound at creation, and what they depend on outside pg_catalog
# and the extension. Members are found through the extension's 'e' dependencies; a view is reached
# through its rewrite rule, a default through pg_attrdef, constraints and indexes directly.
MEMBERS=$(cat <<'SQL'
WITH ext AS (SELECT oid FROM pg_extension WHERE extname = :'ext'),
mem AS (SELECT d.classid, d.objid FROM pg_depend d, ext
        WHERE d.refclassid = 'pg_extension'::regclass AND d.refobjid = ext.oid AND d.deptype = 'e'),
bound AS (
  SELECT 'pg_proc'::regclass AS classid, m.objid FROM mem m WHERE m.classid = 'pg_proc'::regclass
  UNION ALL SELECT 'pg_rewrite'::regclass, r.oid FROM mem m JOIN pg_rewrite r ON r.ev_class = m.objid WHERE m.classid = 'pg_class'::regclass
  UNION ALL SELECT 'pg_attrdef'::regclass, a.oid FROM mem m JOIN pg_attrdef a ON a.adrelid = m.objid WHERE m.classid = 'pg_class'::regclass
  UNION ALL SELECT 'pg_constraint'::regclass, c.oid FROM mem m JOIN pg_constraint c ON c.conrelid = m.objid WHERE m.classid = 'pg_class'::regclass
  UNION ALL SELECT 'pg_class'::regclass, i.indexrelid FROM mem m JOIN pg_index i ON i.indrelid = m.objid WHERE m.classid = 'pg_class'::regclass
)
SELECT DISTINCT b.classid, b.objid, d.refclassid, d.refobjid
FROM bound b JOIN pg_depend d ON d.classid = b.classid AND d.objid = b.objid
WHERE d.refclassid IN ('pg_proc'::regclass, 'pg_operator'::regclass, 'pg_type'::regclass)
SQL
)

FOREIGN="WITH x AS ($MEMBERS)
SELECT DISTINCT pg_describe_object(x.classid, x.objid, 0) || ' -> ' || pg_describe_object(x.refclassid, x.refobjid, 0)
FROM x
WHERE coalesce((SELECT o.oprnamespace FROM pg_operator o WHERE x.refclassid = 'pg_operator'::regclass AND o.oid = x.refobjid),
               (SELECT f.pronamespace FROM pg_proc f     WHERE x.refclassid = 'pg_proc'::regclass     AND f.oid = x.refobjid),
               (SELECT t.typnamespace FROM pg_type t     WHERE x.refclassid = 'pg_type'::regclass     AND t.oid = x.refobjid))
      NOT IN ('pg_catalog'::regnamespace, 'lt_bind'::regnamespace)
   OR (x.refclassid = 'pg_operator'::regclass AND EXISTS (SELECT 1 FROM pg_operator o WHERE o.oid = x.refobjid AND o.oprnamespace = 'lt_bind'::regnamespace))
   OR (x.refclassid = 'pg_proc'::regclass AND EXISTS (SELECT 1 FROM pg_proc f WHERE f.oid = x.refobjid AND f.pronamespace = 'lt_bind'::regnamespace
                                                     AND NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass AND e.objid = f.oid AND e.deptype = 'e')))
ORDER BY 1"

# Step 1: the plant. PostgreSQL records no dependency on built-in objects, so pg_depend cannot say
# which pg_catalog operators and functions the members use. The install script's text can: every
# pg_catalog operator whose name appears in it, and every function whose name appears before a "(",
# gets look-alikes.
SRC=${SRC:-$(ls ${EXT}--*.sql | grep -v -- '--.*--' | sort -V | tail -1)}
[ -f "$SRC" ] || cant "no install script found"
newdb
# The script's text reaches psql inside the generated SQL, as a dollar-quoted literal set with \gset,
# not through a backtick `cat`: a backtick runs where psql runs, and in the GitHub job psql is
# ci/psql, which runs the client inside the server's container, where this file does not exist.
tag=lt_src
while grep -qF "\$$tag\$" "$SRC"; do tag=${tag}_x; done
GEN=$(cat <<'SQL'
-- conc(p, t): the concrete type for polymorphic type p when the element type is t
WITH types(t) AS (VALUES ('text'::regtype), ('name'), ('varchar'), ('"char"'), ('int2'), ('int4'), ('int8'),
                    ('numeric'), ('float8'), ('oid'), ('interval'), ('timestamptz'), ('timestamp'),
                    ('regclass'), ('bool'), ('jsonb')),
alltypes(t) AS (SELECT t FROM types UNION ALL SELECT ty.typarray::regtype FROM types JOIN pg_type ty ON ty.oid = types.t),
polys(p) AS (SELECT oid FROM pg_type WHERE typname IN ('anyelement', 'anynonarray', 'anyarray', 'anycompatible',
                                                     'anycompatiblenonarray', 'anycompatiblearray')),
conc AS (
  SELECT ty.oid AS p, e.t AS elem,
         CASE WHEN ty.typname LIKE '%array' THEN (SELECT typarray FROM pg_type WHERE oid = e.t) ELSE e.t END AS c
  FROM pg_type ty JOIN polys ON polys.p = ty.oid, types e),
-- every pg_catalog operator named in the script, polymorphic ones once per element type
ops0 AS (
  SELECT o.oprname, o.oprleft, o.oprright, o.oprresult, NULL::regtype AS elem FROM pg_operator o
  WHERE o.oprnamespace = 'pg_catalog'::regnamespace AND pg_catalog.strpos(:'src', o.oprname) > 0
    AND NOT EXISTS (SELECT 1 FROM pg_type ty WHERE ty.oid IN (o.oprleft, o.oprright, o.oprresult) AND ty.typtype = 'p')
  UNION ALL
  SELECT o.oprname, coalesce(cl.c, o.oprleft), coalesce(cr.c, o.oprright), coalesce(cs.c, o.oprresult), e.t
  FROM pg_operator o CROSS JOIN types e
  LEFT JOIN conc cl ON cl.p = o.oprleft AND cl.elem = e.t
  LEFT JOIN conc cr ON cr.p = o.oprright AND cr.elem = e.t
  LEFT JOIN conc cs ON cs.p = o.oprresult AND cs.elem = e.t
  WHERE o.oprnamespace = 'pg_catalog'::regnamespace AND pg_catalog.strpos(:'src', o.oprname) > 0
    AND (o.oprleft IN (SELECT p FROM polys) OR o.oprright IN (SELECT p FROM polys))
    AND NOT EXISTS (SELECT 1 FROM pg_type ty WHERE ty.oid IN (o.oprleft, o.oprright, o.oprresult) AND ty.typtype = 'p'
                    AND ty.oid NOT IN (SELECT p FROM polys))),
names AS (
  SELECT DISTINCT p.proname FROM pg_proc p
  WHERE p.pronamespace = 'pg_catalog'::regnamespace AND p.prokind IN ('f', 'a')
    AND :'src' ~* ('(^|[^a-z0-9_."])' || p.proname || '\s*\(')),
-- every pg_catalog function or aggregate of those names, polymorphic ones once per element type
fns0 AS (
  SELECT p.proname, p.proargtypes::oid[] AS args, p.prorettype AS ret FROM pg_proc p JOIN names USING (proname)
  WHERE p.pronamespace = 'pg_catalog'::regnamespace AND p.prokind IN ('f', 'a') AND p.pronargs BETWEEN 1 AND 3 AND NOT p.proretset
    AND NOT EXISTS (SELECT 1 FROM unnest(p.proargtypes::oid[] || p.prorettype) a JOIN pg_type ty ON ty.oid = a WHERE ty.typtype = 'p')
  UNION ALL
  SELECT p.proname,
         (SELECT array_agg(coalesce(c.c, u.a) ORDER BY u.n) FROM unnest(p.proargtypes::oid[]) WITH ORDINALITY u(a, n)
            LEFT JOIN conc c ON c.p = u.a AND c.elem = e.t),
         coalesce((SELECT c.c FROM conc c WHERE c.p = p.prorettype AND c.elem = e.t), p.prorettype)
  FROM pg_proc p JOIN names USING (proname) CROSS JOIN types e
  WHERE p.pronamespace = 'pg_catalog'::regnamespace AND p.prokind IN ('f', 'a') AND p.pronargs BETWEEN 1 AND 3 AND NOT p.proretset
    AND EXISTS (SELECT 1 FROM unnest(p.proargtypes::oid[]) a WHERE a IN (SELECT p FROM polys))
    AND NOT EXISTS (SELECT 1 FROM unnest(p.proargtypes::oid[] || p.prorettype) a JOIN pg_type ty ON ty.oid = a
                    WHERE ty.typtype = 'p' AND ty.oid NOT IN (SELECT p FROM polys))),
-- look-alikes: the concrete form itself, and every form with one argument swapped for another type
op_plant AS (
  -- pri 0, a concrete polymorphic form, wins over a swapped form with the same arguments, so the
  -- look-alike returns what the real operator would and a script that does install still installs
  SELECT oprname, oprleft AS lt, oprright AS rt, oprresult, 0 AS pri FROM ops0 WHERE elem IS NOT NULL
  UNION
  SELECT o.oprname, l.t, o.oprright, o.oprresult, 1 FROM ops0 o, alltypes l WHERE o.oprleft <> 0 AND l.t <> o.oprleft
  UNION
  SELECT o.oprname, o.oprleft, r.t, o.oprresult, 1 FROM ops0 o, alltypes r WHERE r.t <> o.oprright),
fn_plant AS (
  SELECT proname, args, ret, 0 AS pri FROM fns0
  UNION
  SELECT f.proname, (SELECT array_agg(CASE WHEN i = k THEN t.t ELSE f.args[i] END ORDER BY i)
                     FROM generate_series(1, array_length(f.args, 1)) i), f.ret, 1
  FROM fns0 f, generate_series(1, 3) k, alltypes t
  WHERE k <= array_length(f.args, 1) AND t.t <> f.args[k]),
op_new AS (
  SELECT DISTINCT ON (oprname, lt, rt) * FROM op_plant o
  WHERE NOT EXISTS (SELECT 1 FROM pg_operator e WHERE e.oprname = o.oprname AND e.oprleft = o.lt AND e.oprright = o.rt
                    AND e.oprnamespace = 'pg_catalog'::regnamespace)
  ORDER BY oprname, lt, rt, pri),
fn_new AS (
  SELECT DISTINCT ON (proname, args) * FROM fn_plant f
  WHERE NOT EXISTS (SELECT 1 FROM pg_proc e WHERE e.proname = f.proname AND e.proargtypes::oid[] = f.args
                    AND e.pronamespace = 'pg_catalog'::regnamespace)
  ORDER BY proname, args, pri)
SELECT format('CREATE FUNCTION lt_bind.lt_bind_op_%s(%s) RETURNS %s LANGUAGE sql AS %L; '
              'CREATE OPERATOR lt_bind.%s (%s FUNCTION = lt_bind.lt_bind_op_%s);',
              n, CASE WHEN lt = 0 THEN rt::regtype::text ELSE lt::regtype::text || ', ' || rt::regtype::text END,
              oprresult::regtype, 'SELECT NULL::' || oprresult::regtype::text,
              oprname, CASE WHEN lt = 0 THEN '' ELSE format('LEFTARG = %s, ', lt::regtype) END || format('RIGHTARG = %s,', rt::regtype), n)
FROM (SELECT *, row_number() OVER () AS n FROM op_new) o
UNION ALL
SELECT format('CREATE FUNCTION lt_bind.%I(%s) RETURNS %s LANGUAGE sql AS %L;', proname,
              (SELECT string_agg(a::regtype::text, ', ' ORDER BY n) FROM unnest(args) WITH ORDINALITY u(a, n)),
              ret::regtype, 'SELECT NULL::' || ret::regtype::text)
FROM fn_new
SQL
)
GEN=$(printf 'SELECT $%s$%s$%s$ AS src \\gset\n%s' "$tag" "$(cat "$SRC")" "$tag" "$GEN")
PLANT=$("${PSQL[@]}" -d "$DB" <<<"$GEN") || cant "cannot list what the members bind to"
nplant=$(printf '%s\n' "$PLANT" | grep -c . || true)
[ "$nplant" -gt 0 ] || cant "nothing to plant"
echo "planting $nplant look-alike operators and functions"

plant() { # db
    "${PSQL[@]}" -d "$1" -c "SET client_min_messages = warning" -c "CREATE SCHEMA IF NOT EXISTS lt_bind" >/dev/null
    # Some look-alikes cannot be created (an operator that would be its own commutator, say); each
    # statement runs on its own so one refusal does not stop the rest.
    printf '%s\n' "$PLANT" | psql -X -q -At -d "$1" >/dev/null 2>&1 || true
}

# Probe: the plant must bind an unqualified view that relies on a coercion (numeric / integer is
# answered by pg_catalog's numeric / numeric after a cast, so a planted exact match wins).
newdb; plant "$DB"
probe=$("${PSQL[@]}" -d "$DB" <<'SQL'
SET search_path = lt_bind;
CREATE VIEW lt_bind.lt_bind_probe AS SELECT 1.5::numeric / 60::int4 AS v;
RESET search_path;
SELECT count(*) FROM pg_depend d JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid
JOIN pg_operator o ON d.refclassid = 'pg_operator'::regclass AND o.oid = d.refobjid
WHERE r.ev_class = 'lt_bind.lt_bind_probe'::regclass AND o.oprnamespace = 'lt_bind'::regnamespace;
SQL
) || cant "the probe did not run"
[ "$probe" -ge 1 ] || cant "the planted numeric / integer did not bind an unqualified view, so this check proves nothing"
echo "probe: an unqualified view binds a planted operator, as expected"

# What 1.6.0 and earlier bind when the matching look-alike is there (found by the release audit and
# by the wide plant above), each with the result type the real one has.
REPAIR_PLANT=$(cat <<'SQL'
CREATE FUNCTION lt_bind.lt_rp_1(text, name) RETURNS text LANGUAGE sql AS 'SELECT NULL::text';
CREATE OPERATOR lt_bind.|| (LEFTARG = text, RIGHTARG = name, FUNCTION = lt_bind.lt_rp_1);
CREATE FUNCTION lt_bind.lt_rp_2(name, name) RETURNS text LANGUAGE sql AS 'SELECT NULL::text';
CREATE OPERATOR lt_bind.|| (LEFTARG = name, RIGHTARG = name, FUNCTION = lt_bind.lt_rp_2);
CREATE FUNCTION lt_bind.lt_rp_3(text, oid) RETURNS text LANGUAGE sql AS 'SELECT NULL::text';
CREATE OPERATOR lt_bind.|| (LEFTARG = text, RIGHTARG = oid, FUNCTION = lt_bind.lt_rp_3);
CREATE FUNCTION lt_bind.lt_rp_4(name, text) RETURNS text LANGUAGE sql AS 'SELECT NULL::text';
CREATE OPERATOR lt_bind.|| (LEFTARG = name, RIGHTARG = text, FUNCTION = lt_bind.lt_rp_4);
CREATE FUNCTION lt_bind.lt_rp_5(integer[], integer) RETURNS integer[] LANGUAGE sql AS 'SELECT NULL::integer[]';
CREATE OPERATOR lt_bind.|| (LEFTARG = integer[], RIGHTARG = integer, FUNCTION = lt_bind.lt_rp_5);
CREATE FUNCTION lt_bind.cardinality(integer[]) RETURNS integer LANGUAGE sql AS 'SELECT NULL::integer';
CREATE AGGREGATE lt_bind.array_agg(bigint) (SFUNC = pg_catalog.array_append, STYPE = bigint[]);
CREATE AGGREGATE lt_bind.array_agg(text) (SFUNC = pg_catalog.array_append, STYPE = text[]);
SQL
)

fail=0
paths="fresh update"; [ -z "${AUDIT_VERSION:-}" ] || paths=audit
for path in $paths; do
    newdb
    if [ "$path" = audit ]; then
        plant "$DB"
        "${PSQL[@]}" -d "$DB" -c "CREATE EXTENSION $EXT VERSION '$AUDIT_VERSION' SCHEMA lt_bind" >/dev/null 2>"$ERR" \
            || { echo "audit $AUDIT_VERSION: CREATE EXTENSION failed:"; sed 's/^/  /' "$ERR"; exit 3; }
        bad=$("${PSQL[@]}" -d "$DB" -v ext="$EXT" <<<"$FOREIGN")
        if [ -n "$bad" ]; then echo "audit $AUDIT_VERSION: binds planted objects:"; printf '%s\n' "$bad" | sed 's/^/  /'; exit 1; fi
        echo "audit $AUDIT_VERSION: binds nothing planted"; exit 0
    elif [ "$path" = fresh ]; then
        plant "$DB"
        "${PSQL[@]}" -d "$DB" -c "CREATE EXTENSION $EXT SCHEMA lt_bind" >/dev/null 2>"$ERR" \
            || { echo "FAIL fresh: CREATE EXTENSION failed with the plant in place:"; sed 's/^/  /' "$ERR"; rm -f "$ERR"; fail=1; continue; }
    else
        # Repair: an install of a published version may already hold planted bindings, and the update
        # has to replace them. The wide plant breaks the previous release's own install (a look-alike
        # with the wrong result type), so this step plants the look-alikes the previous release is
        # known to bind, with the right result types, before installing it; checks that it did bind
        # them (else this step proves nothing); then updates.
        "${PSQL[@]}" -d "$DB" -c "SET client_min_messages = warning" -c "CREATE SCHEMA IF NOT EXISTS lt_bind" -c "$REPAIR_PLANT" >/dev/null || cant "cannot plant for the repair step"
        "${PSQL[@]}" -d "$DB" -c "CREATE EXTENSION $EXT VERSION '$PREV' SCHEMA lt_bind" >/dev/null 2>"$ERR" \
            || { echo "FAIL update: CREATE EXTENSION VERSION '$PREV' failed with the plant in place:"; sed 's/^/  /' "$ERR"; fail=1; continue; }
        before=$("${PSQL[@]}" -d "$DB" -v ext="$EXT" <<<"$FOREIGN" | grep -c . || true)
        [ "$before" -gt 0 ] || cant "$PREV bound none of the repair plant, so the repair step proves nothing"
        echo "repair: $PREV installed with the plant binds $before planted object(s); the update must replace them"
        "${PSQL[@]}" -d "$DB" -c "ALTER EXTENSION $EXT UPDATE" >/dev/null 2>"$ERR" \
            || { echo "FAIL update: ALTER EXTENSION UPDATE failed with the plant in place:"; sed 's/^/  /' "$ERR"; rm -f "$ERR"; fail=1; continue; }
    fi
    rm -f "$ERR"
    bad=$("${PSQL[@]}" -d "$DB" -v ext="$EXT" <<<"$FOREIGN")
    if [ -n "$bad" ]; then
        echo "FAIL $path: bound to an object outside pg_catalog:"; printf '%s\n' "$bad" | sed 's/^/  /'
        fail=1; continue
    fi
    out=$("${PSQL[@]}" -d "$DB" -c "SELECT lt_bind.lock_tree_age('90 seconds') || ' ' || lt_bind.lock_tree_mode_short('AccessExclusiveLock') || ' ' || lt_bind.lock_tree_state_short('idle in transaction') || ' ' || (SELECT count(*) FROM lt_bind.lock_tree)::text")
    [ "$out" = "1m30s AX idle-in-tx 0" ] || { echo "FAIL $path: the extension answered '$out'"; fail=1; continue; }
    echo "ok $path: every bound member depends only on pg_catalog and the extension"
done
exit $fail
