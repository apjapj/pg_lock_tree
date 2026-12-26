# Release route

This is the repeatable release procedure for this repository and its siblings in the family. The
script prepares and proves the artifacts; **Piotr runs every publishing command**. The script has no
credential, no push, no upload, and no code path that publishes.

Run it from a clean checkout of the release base.

## Principles

- Dry-run is the default. `scripts/release.sh` with no arguments changes nothing.
- `--prepare` writes only inside a fresh temporary directory. It builds a one-commit public tree,
  a temporary local tag, the PGXN archive, and the scan output.
- The script never creates a tag in the working repository, pushes anywhere, creates a release, or
  uploads to PGXN.
- Publishing is manual and is never done by an agent.
- A PGXN version can never be re-uploaded. Treat the archive as final before the upload.
- The public tree is the tree the book pins. Record the tree SHA, not only the commit SHA.

## Prerequisites

- `git`, `python3`, `unzip`
- `gitleaks`
- `detect-secrets` (Python module or command)
- `validate_pgxn_meta` from `PGXN::Meta::Validator`
- the PGXN client for post-release tests
- PostgreSQL 14 through 19 test images or servers for the archive matrix
- `git config user.email` set to the maintainer address in `pgxn.toml` in the repository you
  release from: `--prepare` refuses any other identity, because it becomes the public commit's
  author

Missing scanners produce a warning, not a silent pass. Install them before a real release.

## Checklist

### 1. Freeze and verify

- [ ] `main` is the intended release commit and its CI is green.
- [ ] `*.control` has the release version.
- [ ] `CHANGELOG.md` has the matching heading.
- [ ] The version does not already exist on PGXN.
- [ ] The tag does not already exist on the public remotes.
- [ ] The working tree is clean.

### 2. Dry run

```bash
./scripts/release.sh
```

Read the plan. It must name the same tree that main currently has and must show the scans and the
archive step. Nothing is written.

### 3. Prepare locally

```bash
./scripts/release.sh --prepare
```

The temporary directory holds:

- a fresh public commit with no parent;
- a local throwaway tag for packaging;
- `META.json` and the PGXN archive;
- gitleaks and detect-secrets output.

The temporary directory is kept on success and printed at the end. Remove it yourself after copying
the artifacts. On failure the script removes its temporary directory.

The release tag may already exist on the internal remote when `--prepare` runs. The script handles
that inherited local tag only in the temporary clone, prints where it pointed, and replaces it with
the packaging tag; if the inherited tag points anywhere other than the current HEAD, it stops with
a clear error instead of overriding it.

### 4. Inspect what would become public

- [ ] The fresh commit tree equals the merged main tree.
- [ ] The fresh commit has no parent.
- [ ] The commit message and tag message contain no private or reserved names.
- [ ] `scripts/check-internal-refs.sh` passes on the fresh tree.
- [ ] gitleaks reports no leaks on the tree, the commit, and the archive.
- [ ] detect-secrets reports only reviewed fixtures, if any.
- [ ] The archive has exactly one top-level directory, named `EXT-VERSION`.
- [ ] `validate_pgxn_meta` says `META.json is OK`.
- [ ] `META.json` has the right name, version, maintainer, licence, provides, and public resources.
- [ ] File names, commit messages, and tag messages have been checked with the private-name list.

### 5. Test the archive

- [ ] pgTAP on PostgreSQL 14, 15, 16, 17, 18, and 19.
- [ ] Fresh install of the release version.
- [ ] Upgrade from the previous minor and from the previous release.
- [ ] Uninstall leaves no extension objects behind.
- [ ] The README and INSTALL read correctly for a PGXN user.

### 6. Record the pin

Record:

- merged main commit;
- merged main tree;
- fresh public commit;
- fresh public tree;
- archive SHA-256;
- PGXN version.

The public tree SHA is what the book repin records.

### 7. Publish (manual, Piotr only)

Follow the numbered commands in the release report. Each step has a read-only check first. Do not
continue if the check differs.

- Forgejo tag on the merged main commit.
- Public push of the fresh one-commit branch and its tag.
- Public release text.
- PGXN upload.
- Post-release tests.

### 8. After publish

- [ ] Install from PGXN in clean containers on PG 14 to 19.
- [ ] Install from the public tag.
- [ ] Run the demo and scenarios from the installed archive.
- [ ] Record every problem as a candidate for the next patch release.

Post-release test template, one clean container per major version. The 19 entry uses the `19.0`
image tag with apt major `19`; adjust the image/apt pair if the tag changes. Rebuild or pull the
images first: an old local image plus a fresh `postgresql-server-dev-N` from apt upgrades the
libraries past the running server, and the install then fails with an undefined symbol in
`plpgsql.so`. Current minor-version images pass.

```bash
EXT=pg_lock_tree
VERSION=1.6.0
TAG=v1.6.0
SOURCE_DIR=/path/to/unpacked/archive   # the prepared archive tree
for SPEC in 14:14 15:15 16:16 17:17 18:18 19.0:19; do
    IMAGE_TAG=${SPEC%%:*}
    MAJOR=${SPEC##*:}
    NAME="${EXT}-post-${MAJOR}"
    docker rm -f -v "$NAME" >/dev/null 2>&1 || true
    docker run -d --name "$NAME" -e POSTGRES_PASSWORD=test \
        -p "127.0.0.1:58${MAJOR}:5432" "pg-lock-tree-ci:${IMAGE_TAG}" \
        postgres -c max_prepared_transactions=10 \
                 -c shared_preload_libraries=pg_cron,pg_stat_statements
    # wait for pg_isready
    docker exec "$NAME" sh -c \
        'apt-get update && apt-get install -y make python3-pip postgresql-server-dev-'"$MAJOR"
    docker exec "$NAME" pip3 install --break-system-packages pgxnclient
    docker exec "$NAME" pgxn install "${EXT}=${VERSION}" --yes --nosudo \
        --pg_config "$(docker exec "$NAME" command -v pg_config)" --make make
    docker exec "$NAME" psql -U postgres -c 'CREATE EXTENSION pg_lock_tree;'
    docker exec "$NAME" psql -U postgres -c 'SELECT extversion FROM pg_extension;'
    docker cp "$SOURCE_DIR/." "$NAME:/src"
    docker exec "$NAME" sh -c 'cd /src && psql -U postgres -f demo.sql'
    docker exec "$NAME" sh -c 'cd /src && ./scenarios/run.sh'
    docker rm -f -v "$NAME"
done
```

Then repeat from the public tag:

```bash
git clone --branch "$TAG" https://github.com/apjapj/pg_lock_tree.git
cd pg_lock_tree
sudo make install
psql -c 'CREATE EXTENSION pg_lock_tree;'
psql -f demo.sql
./scenarios/run.sh
```

Record every failure with the major version, the command, and the first error line. Those are
candidates for the next patch release.

## What the script does not do

It does not:

- create a tag in the working repository;
- push to any remote;
- create a release;
- upload to PGXN;
- read a token, password, or credential;
- merge, approve, review, or comment on a pull request.

The only write path is `--prepare`, and it is confined to a temporary directory.
