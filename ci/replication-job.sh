#!/usr/bin/env bash
# ci/replication-job.sh host|container: run the physical-async (P1) topology with a live lock pair.
#
# Host mode expects pg-start to have run already. Container mode starts a private cluster, because
# the pg-test image's default server is not the entry the executor should use. Both modes install
# the checkout, create the extension and a probe table, start a deliberately blocked pair on the
# entry server, run ci/replication.sh as postgres, then check that the pair is visible in the
# entry's own tree. The standby probe checks the functions and the standby-local view.
#
# The scenario and its pinned definition are defaults here; they can be overridden with repository
# variables without editing this file. REPLICATION_FORGE_URL and REPLICATION_READ_TOKEN come from the
# workflow and are never written anywhere.
set -euo pipefail
mode=${1:?usage: replication-job.sh host|container}
cd "$(dirname "$0")/.."

export PGUSER=postgres
export PGDATABASE=postgres
export PATH="$(pg_config --bindir):$PATH"

holder_pid=""
waiter_pid=""
cleanup() {
    for pid in "$holder_pid" "$waiter_pid"; do
        [ -n "$pid" ] || continue
        kill "$pid" >/dev/null 2>&1 || true
        wait "$pid" 2>/dev/null || true
    done
    runuser -u postgres -- psql -X -q -d postgres -c \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
          WHERE application_name IN ('pg_lock_tree_primary_holder', 'pg_lock_tree_primary_waiter')
            AND pid <> pg_backend_pid()" >/dev/null 2>&1 || true
}
trap cleanup EXIT

case "$mode" in
    host)
        # pg-start has already started the entry server; use its default socket and port.
        # The base backup is a replication connection, which the runner image's stock pg_hba.conf
        # does not allow over the local socket. Add only that line, then reload; the entry server
        # itself is the job's and is discarded with the job.
        hba=$(runuser -u postgres -- psql -X -tA -d postgres -c "SHOW hba_file")
        if ! grep -qE '^[[:space:]]*local[[:space:]]+replication[[:space:]]' "$hba"; then
            printf '\n# replication CI: base backup over the local socket\nlocal replication all trust\n' >> "$hba"
            runuser -u postgres -- psql -X -tA -d postgres -c "SELECT pg_reload_conf()" >/dev/null
        fi
        # The runner image keeps pg_hba.conf outside PGDATA, so pg_basebackup would not copy it and
        # the standby would refuse to start. Put the same file in PGDATA; the primary ignores it,
        # and the base backup carries it to the standby.
        data=$(runuser -u postgres -- psql -X -tA -d postgres -c "SHOW data_directory")
        if [ "$hba" != "$data/pg_hba.conf" ]; then
            cp "$hba" "$data/pg_hba.conf"
            chown postgres:postgres "$data/pg_hba.conf"
            chmod 600 "$data/pg_hba.conf"
        fi
        # The runner image starts the entry with max_prepared_transactions above zero, but keeps
        # that in a config file outside PGDATA. The standby must not start with a lower value, so
        # put the primary's value in the PGDATA copy the base backup carries.
        mpt=$(runuser -u postgres -- psql -X -tA -d postgres -c "SHOW max_prepared_transactions")
        printf '\nmax_prepared_transactions = %s\n' "$mpt" >> "$data/postgresql.conf"
        ;;
    container)
        base=$(mktemp -d /tmp/pg_lock_tree-replication.XXXXXX)
        chown postgres:postgres "$base"
        mkdir "$base/socket"
        chown postgres:postgres "$base/socket"
        runuser -u postgres -- initdb -D "$base/data" -A trust --no-locale >/dev/null
        cat >> "$base/data/postgresql.conf" <<CONF
listen_addresses = 'localhost'
port = 55432
unix_socket_directories = '$base/socket'
CONF
        runuser -u postgres -- pg_ctl -D "$base/data" -l "$base/server.log" \
            -w -t 60 start >/dev/null
        export PGHOST="$base/socket"
        export PGPORT=55432
        ;;
    *)
        echo "replication-job: mode must be host or container, not '$mode'" >&2
        exit 2
        ;;
esac

make install
runuser -u postgres --preserve-environment -- psql -X -v ON_ERROR_STOP=1 -d postgres \
    -c "CREATE EXTENSION IF NOT EXISTS pg_lock_tree"
runuser -u postgres --preserve-environment -- psql -X -v ON_ERROR_STOP=1 -d postgres \
    -c "CREATE TABLE IF NOT EXISTS lock_tree_replication_probe (id integer, v integer)"
runuser -u postgres --preserve-environment -- psql -X -v ON_ERROR_STOP=1 -d postgres \
    -c "INSERT INTO lock_tree_replication_probe SELECT 1, 1 WHERE NOT EXISTS (SELECT 1 FROM lock_tree_replication_probe)"

# Keep one deliberately blocked pair on the primary. The standby probe must not see it; the
# primary check below must.
PGAPPNAME=pg_lock_tree_primary_holder \
    runuser -u postgres --preserve-environment -- psql -X -q -v ON_ERROR_STOP=1 -d postgres \
    -c "BEGIN; LOCK TABLE public.lock_tree_replication_probe IN ACCESS SHARE MODE; SELECT pg_sleep(900);" \
    >/tmp/pg_lock_tree-replication-holder.log 2>&1 &
holder_pid=$!
for _ in $(seq 1 100); do
    held=$(runuser -u postgres -- psql -X -tA -d postgres -c \
        "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
          WHERE l.relation = 'public.lock_tree_replication_probe'::regclass
            AND l.mode = 'AccessShareLock' AND l.granted
            AND a.application_name = 'pg_lock_tree_primary_holder'")
    [ "$held" -ge 1 ] && break
    sleep 0.1
done
[ "${held:-0}" -ge 1 ] || { echo "replication-job: the primary holder did not take its lock" >&2; exit 1; }

PGAPPNAME=pg_lock_tree_primary_waiter \
    runuser -u postgres --preserve-environment -- psql -X -q -v ON_ERROR_STOP=1 -d postgres \
    -c "BEGIN; LOCK TABLE public.lock_tree_replication_probe IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(900);" \
    >/tmp/pg_lock_tree-replication-waiter.log 2>&1 &
waiter_pid=$!
for _ in $(seq 1 100); do
    waited=$(runuser -u postgres -- psql -X -tA -d postgres -c \
        "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
          WHERE l.relation = 'public.lock_tree_replication_probe'::regclass
            AND NOT l.granted AND a.application_name = 'pg_lock_tree_primary_waiter'")
    [ "$waited" -ge 1 ] && break
    sleep 0.1
done
[ "${waited:-0}" -ge 1 ] || { echo "replication-job: the primary waiter did not block" >&2; exit 1; }

install -d -o postgres -g postgres build/replication

export REPLICATION_SCENARIO=physical-async
export REPLICATION_TOPOLOGY_REPO="${REPLICATION_TOPOLOGY_REPO:-}"
export REPLICATION_TOPOLOGY_PATH="${REPLICATION_TOPOLOGY_PATH:-}"
export REPLICATION_TOPOLOGY_REF="${REPLICATION_TOPOLOGY_REF:-eb211ab2b8539f0fdb8af73106d395bc06a867fd}"
export REPLICATION_DEFINITION_SHA256="${REPLICATION_DEFINITION_SHA256:-5ffc4545aea15aaa6666d1795db598ae10f5b34b7957b50338ad70c5d2aa5900}"
export REPLICATION_PLACEMENT="${REPLICATION_PLACEMENT:-shared}"
export REPLICATION_OUT="${REPLICATION_OUT:-build/replication}"
export REPLICATION_PROBE="${REPLICATION_PROBE:-ci/replication-standby.sql}"

runuser -u postgres --preserve-environment -- ./ci/replication.sh 2>&1 | tee build/replication/run.log

rows=$(runuser -u postgres -- psql -X -tA -d postgres -c \
    "SELECT count(*) FROM public.lock_tree
      WHERE application_name IN ('pg_lock_tree_primary_holder', 'pg_lock_tree_primary_waiter')")
roots=$(runuser -u postgres -- psql -X -tA -d postgres -c \
    "SELECT count(*) FROM public.lock_tree_roots()
      WHERE application_name = 'pg_lock_tree_primary_holder' AND blocked_sessions >= 1")
[ "$rows" -ge 2 ] || { echo "replication-job: the primary tree has $rows pair rows, expected at least 2" >&2; exit 1; }
[ "$roots" -ge 1 ] || { echo "replication-job: the primary tree has no holder root" >&2; exit 1; }
echo "primary tree ok: $rows pair row(s), $roots holder root(s)"
