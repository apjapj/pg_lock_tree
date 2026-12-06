#!/usr/bin/env bash
# vendored from the extension template at 91fbf6b; do not edit here.
# template-sha256: a074779591ced22f224567690b9a58d75bec20258d2fdcc5d873618d72840207
# ci/replication.sh: run one replication topology in this repository's CI.
#
# Reads the topology file from the configured topology source at the commit named by the Forgejo variables, verifies its
# sha256 and hands it to scripts/topology-ci.py. The executor carries no topology knowledge: the
# scenario is the file.
#
# Variables (Forgejo Actions repository variables, not files, so nothing reaches a mirror):
#   REPLICATION_FORGE_URL            Forgejo base URL, required; no default, set in CI
#   REPLICATION_SCENARIO             topology id, e.g. physical-async (one per run in this cut)
#   REPLICATION_TOPOLOGY_REPO        repository holding the topology file
#   REPLICATION_TOPOLOGY_PATH        directory inside that repository
#   REPLICATION_TOPOLOGY_REF         commit to read the file from
#   REPLICATION_DEFINITION_SHA256    expected sha256 of that file
#   REPLICATION_PLACEMENT            shared (default) or own; own is render-only in this cut
#   REPLICATION_OUT                  artifact directory, default build/replication
#   REPLICATION_PROBE                optional read-only SQL file run on the standby
# Secret (Forgejo Actions only):
#   REPLICATION_READ_TOKEN           user-level Actions secret under apjapj; token ci-read, read:repository
#
# A local dry run may set REPLICATION_TOML to a file and skip the secret entirely.
set -euo pipefail

scenario=${REPLICATION_SCENARIO:-}
[ -n "$scenario" ] || { echo "replication: REPLICATION_SCENARIO is not set" >&2; exit 2; }
case "$scenario" in
    *[!a-z0-9-]*) echo "replication: bad scenario id: $scenario" >&2; exit 2 ;;
esac

major=$(pg_config --version | sed -n 's/^PostgreSQL \([0-9][0-9]*\).*/\1/p')
[ -n "$major" ] || { echo "replication: cannot read the server major" >&2; exit 2; }

dir=$(cd "$(dirname "$0")/.." && pwd)
out=${REPLICATION_OUT:-$dir/build/replication}
mkdir -p "$out"
placement=${REPLICATION_PLACEMENT:-shared}
run_id=${GITHUB_RUN_ID:-local}-${major}-$$

if [ -n "${REPLICATION_TOML:-}" ]; then
    src=$REPLICATION_TOML
else
    [ -n "${REPLICATION_FORGE_URL:-}" ] || {
        echo "not measured: REPLICATION_FORGE_URL is not set; it is required and has no default" >&2
        exit 4
    }
    for var in REPLICATION_READ_TOKEN REPLICATION_TOPOLOGY_REPO REPLICATION_TOPOLOGY_PATH REPLICATION_TOPOLOGY_REF REPLICATION_DEFINITION_SHA256; do
        [ -n "${!var:-}" ] || {
            echo "not measured: $var is not set; this step runs only in Forgejo CI" >&2
            exit 4
        }
    done
    base=$REPLICATION_FORGE_URL
    url="$base/api/v1/repos/$REPLICATION_TOPOLOGY_REPO/contents/$REPLICATION_TOPOLOGY_PATH/$scenario.toml?ref=$REPLICATION_TOPOLOGY_REF"
    json=$(mktemp)
    src="$out/$scenario.toml"
    trap 'rm -f "$json"' EXIT
    # The token is read from the environment and passed through a process substitution, never in
    # argv and never in a regular file.
    code=$(curl -sS --max-time 60 -o "$json" -w '%{http_code}' \
        -H @<(printf 'Authorization: token %s\n' "$REPLICATION_READ_TOKEN") "$url") || {
        echo "not measured: cannot read the topology source: curl failed" >&2; exit 4; }
    if [ "$code" != "200" ]; then
        echo "not measured: topology source $scenario at commit $REPLICATION_TOPOLOGY_REF: HTTP $code" >&2
        exit 4
    fi
    python3 - "$json" "$src" <<'PY'
import base64, json, sys
data = json.load(open(sys.argv[1]))
if data.get("encoding") != "base64" or "content" not in data:
    raise SystemExit("not measured: the topology source returned no base64 content")
open(sys.argv[2], "wb").write(base64.b64decode(data["content"]))
PY
    got=$(sha256sum "$src" | cut -d' ' -f1)
    if [ "$got" != "$REPLICATION_DEFINITION_SHA256" ]; then
        echo "not measured: $scenario sha256 is $got, expected $REPLICATION_DEFINITION_SHA256" >&2
        exit 4
    fi
fi

record="$out/${scenario}-pg${major}.json"
cmd=(python3 "$dir/scripts/topology-ci.py" run "$src"
     --placement "$placement" --major "$major" --extension "pg_lock_tree"
     --record "$record" --run-id "$run_id")
[ -n "${REPLICATION_PROBE:-}" ] && cmd+=(--probe "$REPLICATION_PROBE")
"${cmd[@]}"
if [ "$placement" = own ]; then
    echo "replication: rendered the own-container sequence; no record"
else
    echo "replication: record $record"
fi
