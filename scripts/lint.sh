#!/usr/bin/env bash
# scripts/lint.sh: every database-free check, in one script. No Makefile and no PostgreSQL.
#
# Why this is a script and not the `lint` recipe. `make lint` parses the Makefile first, and the
# Makefile includes $(PGXS) unconditionally, so `make lint` needs pgxs.mk to exist. A CI container
# can have pg_config and no server-dev package, and then `make lint` stops at the include and no
# check runs at all. A lint that needs a PostgreSQL toolchain to check shell scripts is the wrong
# dependency. `make lint` calls this, and both CI copies call it directly.
#
# It also closes a real gap: the two lint jobs ran `lint-docs.sh` alone, so `check-pg-matrix-claims.sh`
# (the Makefile's lint-matrix) never ran in CI. One script is the list.
#
# Everything here is text and git only: no database, no network, no superuser, so it is safe
# anywhere and cheap enough for a pre-commit hook.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n== %s\n' "$1"; }

# Documentation, objects, paths, links, anchors, and the test table: the version agrees across
# control/README/CHANGELOG, every object and file the docs name exists, every test plan matches its
# assertions, and the house style rules hold.
step "the documentation's claims"
./scripts/lint-docs.sh
# A document that states the PostgreSQL range the matrix covers must state the range CI declares.
step "the stated PostgreSQL range"
./scripts/check-pg-matrix-claims.sh
# The two CI copies define the same jobs and run the same command for the ones they share. Vendored
# from the internal harness; run with bash, it has no shebang. Which files hold the jobs is in
# scripts/ci-parity-paths, this repository splitting them across test.yml and lint.yml.
step "the two CI copies agree"
bash ./scripts/check-ci-parity.sh
# The PGXN metadata is generated from the control file and the stable fields, and it must not name a
# private host or address: META.json is published and permanent.
step "no internal addresses or private repositories"
./scripts/check-internal-refs.sh
# Nothing that must never be published: personal addresses, assistant mentions, a PG 19 pre-release
# in CI. release.sh runs the same check on the public tree and the zip.
step "nothing unpublishable in the tree"
./scripts/check-public-release.sh
# The README family section is generated from scripts/family.toml (vendored with the release kit).
step "the README family section matches the family list"
python3 ./scripts/family-section.py --check
step "the PGXN metadata"
./scripts/pgxn-meta.py --check >/dev/null

# release.sh --prepare must tolerate the release tag already existing on the internal remote, but
# only when it points at the commit being released.
step "release.sh handles an inherited tag in the temporary clone"
./scripts/check-release-tag-prepare.sh

# Every vendored harness copy still matches the sha256 in its own header. The canonical is private,
# so this is the in-repo half of the sync. Vendored from the internal harness; run with bash.
step "the vendored harness matches its headers"
bash ./scripts/check-vendored-hashes.sh

echo
echo "run 'make prove' and 'make scenarios' against a server for the rest"
