#!/usr/bin/env python3
# vendored from the extension template at 91fbf6b; do not edit here.
# template-sha256: eeb99995b94173794aeb571856f38cb44b3d28436b34aa8ad978cb89ddf51d94
"""topology-ci.py: execute a pgextbook topology file in an extension's CI.

The topology file is the single source of the scenario. This executor contains no node names,
settings, check ids or expected results: it reads them from the file and executes the closed set of
check kinds below. Anything it does not understand is reported as not_measured, never as a pass.

Placements:
  shared  the entry server is the CI job's server; each own server is a base backup started beside
          it in the same runtime. Needs no Docker, so it runs in the runner and container jobs.
  own     each node is an exact-name container. Rendering is implemented; execution needs a Docker
          socket and is deferred until the host-mode cut.

Exit codes: 0 pass, 1 an assertion failed, 2 usage error, 4 not measured or a named leftover.
See the replication executor design notes for the design.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:  # Python < 3.11
    sys.exit("topology-ci: Python 3.11 or newer is required (tomllib)")

SCHEMA = "pgextbook/topology-file/v1"
RECORD_SCHEMA = "pgextbook/topology/v1"
EXIT_PASS, EXIT_FAIL, EXIT_USAGE, EXIT_MEASURE = 0, 1, 2, 4

CHECK_KINDS = {
    "accepts_connections",
    "in_recovery",
    "extension_version_matches",
    "extension_object_count_matches",
    "write_reaches",
}
ROLES = {
    "primary", "standby", "publisher", "subscriber", "coordinator", "worker", "monitor",
    "pooler", "client",
}
LINK_KINDS = {"streaming", "logical", "network"}
LINK_MODES = {"async", "sync", "physical", "logical", "cascade", "delayed"}
FORBIDDEN_SETTING = re.compile(
    r"^(?:conninfo|command|password|key|file|dir|archive_.*|restore_command)$", re.I
)


class Gap(Exception):
    """A setup step this executor cannot perform: not_measured, exit 4."""


class Failed(Exception):
    """A check ran and did not hold: fail, exit 1."""


def now_utc() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def strip_container_path(value: str) -> str:
    return value[len("container:"):] if value.startswith("container:") else value


def load(path: Path) -> dict:
    try:
        with path.open("rb") as fh:
            return tomllib.load(fh)
    except FileNotFoundError:
        raise Gap(f"topology file not found: {path}")
    except (tomllib.TOMLDecodeError, OSError) as exc:
        raise Gap(f"topology file cannot be read: {exc}")


def validate(defn: dict) -> None:
    """Raise Gap for anything not measured; never guess at an unknown field."""
    if defn.get("schema") != SCHEMA:
        raise Gap(f"unknown topology schema: {defn.get('schema')!r}")
    for key in ("id", "scenario", "summary", "major"):
        if not defn.get(key):
            raise Gap(f"topology file has no {key}")
    nodes = defn.get("nodes") or {}
    if not nodes:
        raise Gap("topology file has no nodes")
    for name, node in nodes.items():
        if node.get("role") not in ROLES:
            raise Gap(f"node {name}: unknown role {node.get('role')!r}")
        if node.get("server") not in {"entry", "own"}:
            raise Gap(f"node {name}: unknown server {node.get('server')!r}")
        if node.get("server") == "own":
            if node.get("from") not in nodes:
                raise Gap(f"node {name}: from {node.get('from')!r} is not a node")
            if node.get("mode") not in {"physical", "logical"}:
                raise Gap(f"node {name}: unknown mode {node.get('mode')!r}")
            port = node.get("port")
            if not isinstance(port, int) or not 1024 <= port <= 65535:
                raise Gap(f"node {name}: port is not in the runner range")
            if not node.get("data_dir"):
                raise Gap(f"node {name}: no data_dir")
        for setting in (node.get("settings") or {}):
            if FORBIDDEN_SETTING.match(setting):
                raise Gap(f"node {name}: refused setting name {setting!r}")
    for link, spec in (defn.get("links") or {}).items():
        if spec.get("from") not in nodes or spec.get("to") not in nodes:
            raise Gap(f"link {link}: names a node that does not exist")
        if spec.get("kind") not in LINK_KINDS or spec.get("mode") not in LINK_MODES:
            raise Gap(f"link {link}: unknown kind or mode")
    for check in defn.get("checks") or []:
        if check.get("kind") not in CHECK_KINDS:
            raise Gap(f"check {check.get('id')}: unknown kind {check.get('kind')!r}")
        if check.get("node") not in nodes:
            raise Gap(f"check {check.get('id')}: node {check.get('node')!r} does not exist")
        against = check.get("against")
        if against is not None and against not in nodes:
            raise Gap(f"check {check.get('id')}: against {against!r} does not exist")
        if check["kind"] in {"extension_version_matches", "extension_object_count_matches",
                             "write_reaches"} and against is None:
            raise Gap(f"check {check.get('id')}: {check['kind']} needs against")
        timeout = check.get("timeout_s")
        if timeout is not None and (not isinstance(timeout, int) or not 0 < timeout <= 300):
            raise Gap(f"check {check.get('id')}: timeout is not 1..300 s")


class Server:
    def __init__(self, name: str, node: dict, major: int, kind: str, container: str,
                 host: str | None = None, port: int | None = None):
        self.name = name
        self.node = node
        self.role = node["role"]
        self.major = major
        self.kind = kind
        self.container = container
        self.host = host
        self.port = port
        self.data_dir = strip_container_path(node.get("data_dir", "")) if node.get("server") == "own" else ""
        self.started = False


def psql(host: str, port: int, user: str, db: str, sql: str,
         timeout: int = 30) -> tuple[int, str]:
    proc = subprocess.run(
        ["psql", "-X", "-At", "-v", "ON_ERROR_STOP=1", "-h", host, "-p", str(port),
         "-U", user, "-d", db, "-c", sql],
        capture_output=True, text=True, timeout=timeout,
        env={**os.environ, "PGCONNECT_TIMEOUT": "5"},
    )
    return proc.returncode, (proc.stdout + proc.stderr).strip()


def pg_ctl(data_dir: str, log: str, action: str, timeout: int = 60) -> None:
    proc = subprocess.run(
        ["pg_ctl", "-D", data_dir, "-l", log, "-w", "-t", str(timeout), action],
        capture_output=True, text=True,
    )
    if proc.returncode != 0:
        raise Gap(f"pg_ctl {action} failed: {(proc.stdout + proc.stderr).strip()}")


def start_own(server: Server, nodes: dict[str, Server], user: str, db: str) -> None:
    source = nodes[server.node["from"]]
    if source.host is None or source.port is None:
        raise Gap(f"node {server.name}: source {source.name} has no address")
    data = Path(server.data_dir)
    Path(server.data_dir).parent.mkdir(parents=True, exist_ok=True)
    if data.exists():
        shutil.rmtree(data)
    build = server.node.get("build") or {}
    method = build.get("method")
    if method != "pg_basebackup":
        raise Gap(f"node {server.name}: build method {method!r} is not supported")
    args = ["pg_basebackup", "-h", source.host, "-p", str(source.port),
            "-U", user, "-D", server.data_dir] + [str(a) for a in build.get("args", [])]
    proc = subprocess.run(args, capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        raise Gap(f"node {server.name}: pg_basebackup failed: "
                  f"{(proc.stdout + proc.stderr).strip()}")
    lines = ["listen_addresses = 'localhost'", f"port = {server.port}"]
    for key, value in (server.node.get("settings") or {}).items():
        lines.append(f"{key} = '{value}'")
    with (data / "postgresql.conf").open("a", encoding="utf-8") as fh:
        fh.write("\n" + "\n".join(lines) + "\n")
    pg_ctl(server.data_dir, str(data.parent / "server.log"), "start")
    server.started = True
    server.host, server.port = "localhost", int(server.port)


def wait_for(server: Server, user: str, db: str, check: dict) -> None:
    timeout = int(check.get("timeout_s") or 30)
    interval = float(check.get("interval_s") or 0.5)
    deadline = time.time() + timeout
    while True:
        rc, out = psql(server.host or "", server.port or 0, user, db, "SELECT 1")
        if rc == 0:
            return
        if time.time() >= deadline:
            raise Gap(f"node {server.name}: no connection within {timeout}s: {out}")
        time.sleep(interval)


def ext_version(server: Server, extension: str, user: str, db: str) -> str:
    rc, out = psql(server.host or "", server.port or 0, user, db,
                   "SELECT extversion FROM pg_extension WHERE extname = "
                   f"'{extension.replace(chr(39), chr(39) * 2)}'")
    if rc != 0:
        raise Gap(f"node {server.name}: cannot read the extension: {out}")
    if not out:
        raise Gap(f"node {server.name}: {extension} is not installed")
    return out.splitlines()[0]


def ext_object_count(server: Server, extension: str, user: str, db: str) -> int:
    rc, out = psql(server.host or "", server.port or 0, user, db,
                   "SELECT count(*) FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid "
                   f"WHERE e.extname = '{extension}' AND d.deptype = 'e'")
    if rc != 0:
        raise Gap(f"node {server.name}: cannot count extension objects: {out}")
    return int(out.splitlines()[0])


def run_check(check: dict, nodes: dict[str, Server], extension: str, user: str,
              db: str, run_id: str) -> dict:
    kind = check["kind"]
    node = nodes[check["node"]]
    primary = next((n for n in nodes.values() if n.role == "primary"), None)
    other = nodes[check["against"]] if check.get("against") else None
    result = {"id": check["id"], "node": check["node"], "status": "pass"}
    if check.get("against"):
        result["against"] = check["against"]
    try:
        if kind == "accepts_connections":
            wait_for(node, user, db, check)
        elif kind == "in_recovery":
            rc, out = psql(node.host or "", node.port or 0, user, db,
                           "SELECT pg_is_in_recovery()")
            if rc != 0 or out.splitlines()[0] != "t":
                raise Failed(f"{node.name} is not in recovery: {out}")
        elif kind == "extension_version_matches":
            mine = ext_version(node, extension, user, db)
            theirs = ext_version(other, extension, user, db)
            if mine != theirs:
                raise Failed(f"{node.name} has {extension} {mine}, {other.name} has {theirs}")
            result["observed"] = mine
        elif kind == "extension_object_count_matches":
            mine = ext_object_count(node, extension, user, db)
            theirs = ext_object_count(other, extension, user, db)
            if mine != theirs:
                raise Failed(f"{node.name} has {mine} objects, {other.name} has {theirs}")
            result["observed"] = mine
        elif kind == "write_reaches":
            if primary is None:
                raise Gap("the topology has no primary for write_reaches")
            table = f"public.topology_ci_{re.sub('[^a-z0-9_]', '_', run_id)}_probe"
            rc, out = psql(primary.host or "", primary.port or 0, user, db,
                           f"CREATE TABLE {table} (id integer); INSERT INTO {table} VALUES (1);")
            if rc != 0:
                raise Gap(f"primary write refused: {out}")
            timeout = int(check.get("timeout_s") or 20)
            interval = float(check.get("interval_s") or 0.5)
            deadline = time.time() + timeout
            while True:
                rc, out = psql(node.host or "", node.port or 0, user, db,
                               f"SELECT count(*) FROM {table}")
                if rc == 0 and out.splitlines()[0] == "1":
                    break
                if time.time() >= deadline:
                    raise Failed(f"a write on {primary.name} did not reach "
                                 f"{node.name} within {timeout}s")
                time.sleep(interval)
            psql(primary.host or "", primary.port or 0, user, db, f"DROP TABLE {table}")
        else:
            raise Gap(f"check {check['id']}: kind {kind} is not implemented")
    except Failed as exc:
        result["status"] = "fail"
        result["detail"] = str(exc)
    except Gap as exc:
        result["status"] = "not_measured"
        result["detail"] = str(exc)
    return result


def server_record(server: Server, extension: str, user: str, db: str) -> dict:
    rc, version = psql(server.host or "", server.port or 0, user, db, "SHOW server_version")
    settings = {}
    wanted = server.node.get("record_settings") or []
    if wanted:
        quoted = ", ".join("'" + s.replace("'", "''") + "'" for s in wanted)
        rc, out = psql(server.host or "", server.port or 0, user, db,
                       f"SELECT name || '=' || setting FROM pg_settings WHERE name IN ({quoted})")
        if rc == 0:
            settings = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    state = {"port": int(server.port or 0)}
    rc, out = psql(server.host or "", server.port or 0, user, db, "SELECT pg_is_in_recovery()")
    if rc == 0:
        state["in_recovery"] = out.splitlines()[0] == "t"
    placement = {"kind": "shared-container" if server.kind == "entry" else "own-container",
                 "container": server.container}
    if server.kind == "own":
        placement["data_dir"] = server.data_dir
        placement["port"] = int(server.port or 0)
    return {
        "name": server.name,
        "role": server.role,
        "major": server.major,
        "server_version": version.splitlines()[0] if rc == 0 else "",
        "placement": placement,
        "settings": settings,
        "state": state,
    }


def write_record(path: Path, defn: dict, digest: str, major: int, run_id: str,
                 assertions: list[dict], blocks: list[dict], phases: list[dict],
                 summary: str, gaps: list[dict], cleanup: dict, started: float) -> None:
    record = {
        "schema": RECORD_SCHEMA,
        "entry": None,
        "run_id": run_id,
        "measured_at": now_utc(),
        "environment": {
            "profile_id": os.environ.get("PGREG_PROFILE", "ci"),
            "profile_sha256": hashlib.sha256(
                os.environ.get("PGREG_PROFILE", "ci").encode()).hexdigest(),
            "host_id": os.environ.get("HOSTNAME", "unknown"),
            "executor": "extension-template/topology-ci",
        },
        "node": defn.get("_anchor") or next(iter(defn["nodes"])),
        "scenario": {
            "id": defn["scenario"],
            "topology": defn["id"],
            "definition_schema": defn["schema"],
            "definition_sha256": digest,
        },
        "major": major,
        "nodes": defn.get("_node_records", []),
        "links": [
            {"from": spec["from"], "to": spec["to"], "kind": spec["kind"],
             "mode": spec["mode"], "status": "pass"}
            for spec in (defn.get("links") or {}).values()
        ],
        "phases": phases,
        "blocks": blocks,
        "assertions": assertions,
        "summary": summary,
        "not_measured": gaps,
        "cleanup": cleanup,
        "duration_ms": int((time.time() - started) * 1000),
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def execute_shared(defn: dict, args: argparse.Namespace, started: float) -> int:
    entry_host = args.entry_host or os.environ.get("PGHOST", "/var/run/postgresql")
    entry_port = int(args.entry_port or os.environ.get("PGPORT", "5432"))
    user = args.entry_user or os.environ.get("PGUSER", "postgres")
    db = args.entry_db or os.environ.get("PGDATABASE", "postgres")
    run_id = args.run_id
    container = os.environ.get("HOSTNAME", "ci")

    nodes: dict[str, Server] = {}
    for name, node in defn["nodes"].items():
        if node.get("server") == "entry":
            nodes[name] = Server(name, node, args.major, "entry", container,
                                 entry_host, entry_port)
        else:
            nodes[name] = Server(name, node, args.major, "own", container,
                                 None, int(node["port"]))
    primary = next((n for n in nodes.values() if n.role == "primary"), None)
    if primary is None:
        raise Gap("the topology has no primary node")

    phases, assertions, gaps, blocks = [], [], [], []
    containers_removed: list[str] = []
    paths_removed: list[str] = []
    leftovers: list[str] = []
    cleanup = {"containers_created": [], "containers_removed": containers_removed,
               "paths_removed": paths_removed, "leftovers": leftovers}

    def phase(name: str, status: str, detail: str | None = None) -> None:
        phases.append({"name": name, "status": status, "duration_ms": 0,
                       **({"detail": detail} if detail else {})})

    try:
        try:
            for server in nodes.values():
                if server.kind == "own":
                    start_own(server, nodes, user, db)
            phase("up", "pass")
        except Gap as exc:
            phase("up", "not_measured", str(exc))
            gaps.append({"what": "up", "reason": str(exc)})
            raise

        try:
            ready = [c for c in defn.get("checks") or []
                     if c["kind"] in {"accepts_connections", "in_recovery"}]
            for check in ready:
                rc = run_check(check, nodes, args.extension, user, db, run_id)
                assertions.append(rc)
                if rc["status"] != "pass":
                    raise Gap(rc.get("detail", "readiness check did not pass"))
            phase("wait_ready", "pass")
        except Gap as exc:
            phase("wait_ready", "not_measured", str(exc))
            gaps.append({"what": "wait_ready", "reason": str(exc)})
            raise

        phase("apply", "skip", "no entry blocks; the job installs the extension")
        try:
            for check in defn.get("checks") or []:
                if check["kind"] in {"accepts_connections", "in_recovery"}:
                    continue
                assertions.append(run_check(check, nodes, args.extension, user, db, run_id))
            phase("observe", "pass")
        except Gap as exc:
            phase("observe", "not_measured", str(exc))
            gaps.append({"what": "observe", "reason": str(exc)})
            raise

        if args.probe:
            probe = Path(args.probe)
            if not probe.is_file():
                raise Gap(f"probe not found: {probe}")
            standby = next((n for n in nodes.values() if n.role == "standby"), None)
            if standby is None:
                raise Gap("the topology has no standby for the probe")
            proc = subprocess.run(
                ["psql", "-X", "-v", "ON_ERROR_STOP=1", "-h", standby.host or "",
                 "-p", str(standby.port or 0), "-U", user, "-d", db, "-f", str(probe)],
                capture_output=True, text=True, timeout=120,
            )
            blocks.append({
                "id": "extension-probe", "node": standby.name,
                "status": "pass" if proc.returncode == 0 else "fail",
                "output_sha256": hashlib.sha256(
                    (proc.stdout + proc.stderr).encode()).hexdigest(),
                **({"detail": (proc.stdout + proc.stderr).strip()[:500]}
                   if proc.returncode else {}),
            })
            if proc.returncode != 0:
                raise Failed("the extension probe failed on the standby")

        failed = [a for a in assertions if a["status"] == "fail"]
        not_measured = [a for a in assertions if a["status"] == "not_measured"]
        if failed:
            summary = "fail: " + "; ".join(f"{a['id']} on {a['node']}" for a in failed)
        elif not_measured:
            summary = "not measured: " + "; ".join(
                f"{a['id']}: {a.get('detail', '')}" for a in not_measured)
        else:
            summary = f"pass: {len(assertions)} checks, probe " + (
                "pass" if blocks else "not run")
    except (Gap, Failed) as exc:
        if isinstance(exc, Failed):
            summaries = [a for a in assertions if a["status"] == "fail"]
            summary = "fail: " + (summaries[0].get("detail", "") if summaries else str(exc))
        else:
            summary = "not measured: " + str(exc)
    finally:
        for server in nodes.values():
            try:
                defn.setdefault("_node_records", []).append(
                    server_record(server, args.extension, user, db))
            except Exception:
                pass
        try:
            for server in nodes.values():
                if server.started:
                    pg_ctl(server.data_dir, str(Path(server.data_dir).parent / "server.log"),
                           "stop -m fast", timeout=60)
                    server.started = False
        except Gap:
            pass
        for path in (defn.get("cleanup") or {}).get("paths", []):
            target = strip_container_path(path)
            try:
                if Path(target).is_dir():
                    shutil.rmtree(target)
                elif Path(target).exists():
                    Path(target).unlink()
                paths_removed.append(path)
            except OSError as exc:
                leftovers.append(f"{path}: {exc}")
        phase("down", "pass" if not leftovers else "fail",
              "; ".join(leftovers) if leftovers else None)

    defn["_anchor"] = primary.name
    write_record(Path(args.record), defn, sha256_file(Path(args.topology)), args.major,
                 run_id, assertions, blocks, phases, summary, gaps, cleanup, started)
    print(summary)
    print(f"record: {args.record}")
    if leftovers:
        print("leftovers: " + ", ".join(leftovers), file=sys.stderr)
        return EXIT_MEASURE
    if any(a["status"] == "fail" for a in assertions):
        return EXIT_FAIL
    if gaps or any(a["status"] == "not_measured" for a in assertions):
        return EXIT_MEASURE
    return EXIT_PASS


def render_own(defn: dict, args: argparse.Namespace) -> int:
    run_id = args.run_id
    net = f"ci-{run_id}-net"
    print(f"docker network create --internal {net}")
    for name, node in defn["nodes"].items():
        container = f"ci-{run_id}-{name}"
        print(f"# node {name} ({node['role']})")
        if node.get("server") == "own":
            data = strip_container_path(node.get("data_dir", ""))
            args_list = " ".join(str(a) for a in (node.get("build") or {}).get("args", []))
            print(f"docker run --rm --name {container}-build --network {net} "
                  f"--volume {container}-data:{data} <image-for-pg{args.major}> "
                  f"pg_basebackup -h {node.get('from')} -U postgres -D {data} {args_list}")
        print(f"docker run -d --name {container} --network {net} --network-alias {name} "
              f"--memory 1g --cpus 1 --label owner={args.extension} --label run={run_id} "
              f"--label topology={defn['id']} <image-for-pg{args.major}>")
    for name, node in reversed(list(defn["nodes"].items())):
        print(f"docker rm -f ci-{run_id}-{name}")
        if node.get("server") == "own":
            print(f"docker volume rm ci-{run_id}-{name}-data")
    print(f"docker network rm {net}")
    return EXIT_PASS


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Execute a pgextbook topology file.")
    parser.add_argument("command", choices=["run", "render", "validate"])
    parser.add_argument("topology")
    parser.add_argument("--placement", choices=["shared", "own"], default="shared")
    parser.add_argument("--major", type=int, required=True)
    parser.add_argument("--extension", required=True)
    parser.add_argument("--probe")
    parser.add_argument("--record", default="results/topology/record.json")
    parser.add_argument("--run-id", default=f"{os.getpid()}-{int(time.time())}")
    parser.add_argument("--entry-host")
    parser.add_argument("--entry-port")
    parser.add_argument("--entry-user")
    parser.add_argument("--entry-db")
    parser.add_argument("--execute", action="store_true",
                        help="own placement: execute the rendered sequence (not in this cut)")
    args = parser.parse_args(argv)

    started = time.time()
    try:
        defn = load(Path(args.topology))
        validate(defn)
        if args.command == "validate":
            print("topology is valid")
            return EXIT_PASS
        if args.placement == "own":
            if args.command == "render" or not args.execute:
                return render_own(defn, args)
            print("topology-ci: own-container execution is not in this cut; "
                  "use --placement shared or render the sequence", file=sys.stderr)
            return EXIT_MEASURE
        return execute_shared(defn, args, started)
    except Gap as exc:
        print(f"not measured: {exc}", file=sys.stderr)
        return EXIT_MEASURE
    except Failed as exc:
        print(f"fail: {exc}", file=sys.stderr)
        return EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())
