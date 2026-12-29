#!/usr/bin/env bash
# check-release-tag-prepare.sh: prove --prepare handles an inherited release tag in the temporary clone.
#
# The internal release tag normally exists before --prepare runs. A local clone inherits it, so the
# temporary clone must replace that local tag only after reporting where it pointed, and must refuse
# when the tag points at any commit other than the release HEAD. All three cases use temporary
# repositories under TMPDIR; nothing is written under this working repository and no network is used.
set -euo pipefail

cd "$(dirname "$0")/.."
repo=$PWD
# release.sh --prepare needs the private-name list, which lives in .forgejo/ and never ships. A public
# tree (GitHub, the PGXN zip) has no list and cannot prepare a release, so there is nothing to prove.
if [ ! -f .forgejo/private-names.txt ]; then
    echo "  skip  release tag check: no .forgejo/private-names.txt (a public tree cannot prepare a release)"
    exit 0
fi
root=$(mktemp -d "${TMPDIR:-/tmp}/pg_lock_tree-release-tag-check.XXXXXX")
trap 'rm -rf "$root"' EXIT

version=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" pg_lock_tree.control)
[ -n "$version" ] || { echo "  FAIL  pg_lock_tree.control has no default_version" >&2; exit 1; }
tag="v$version"
# release.sh --prepare refuses any user.email but the pgxn.toml maintainer address.
maint_email=$(sed -n 's/^maintainer *= *"[^<]*<\([^>]*\)>".*/\1/p' pgxn.toml)
[ -n "$maint_email" ] || { echo "  FAIL  pgxn.toml has no maintainer address" >&2; exit 1; }

make_repo() {
    local dest=$1
    mkdir -p "$dest"
    ( cd "$repo" && tar --exclude=.git -cf - . ) | tar -C "$dest" -xf -
    git -C "$dest" init -q
    git -C "$dest" config user.name 'Release Check'
    git -C "$dest" config user.email "$maint_email"
    git -C "$dest" add -A
    git -C "$dest" commit -q -m 'release check fixture'
}

# release.sh --prepare refuses without HARNESS_DIR, the canonical release kit it compares its copies
# with. This fixture is about tags, not about a stale kit, so it rebuilds the canonical bodies from
# the vendored copies (each copy is the canonical file plus a header) and points HARNESS_DIR there.
kit_dir() {
    # Outside the fixture, which --prepare requires to be a clean commit.
    local case_dir=$1 d name
    d=$(mktemp -d)
    for name in release.sh pgxn-meta.py check-internal-refs.sh check-public-release.sh; do
        sed -e '/^# vendored from the /d' -e '/^# Edit the /d' -e '/^# vendored-from: /d' \
            -e '/^# vendored-sha256: /d' "$case_dir/scripts/$name" > "$d/$name"
    done
    # The private-name list is vendored to .forgejo/ (never shipped); release.sh compares it too.
    sed -e '/^# vendored from the /d' -e '/^# Edit the /d' -e '/^# vendored-from: /d' \
        -e '/^# vendored-sha256: /d' "$case_dir/.forgejo/private-names.txt" > "$d/private-names.txt"
    printf '%s' "$d"
}

run_prepare() {
    local case_dir=$1 out=$2
    set +e
    local kit; kit=$(kit_dir "$case_dir")
    ( cd "$case_dir" && HARNESS_DIR=$kit ./scripts/release.sh --prepare ) >"$out" 2>&1
    local rc=$?
    rm -rf "$kit"
    set -e
    return "$rc"
}

remove_kept() {
    local out=$1 kept
    kept=$(sed -n 's/^Artifacts kept at: //p' "$out" | tail -1)
    [ -n "$kept" ] || return 0
    case "$kept" in
        */pg_lock_tree-release.*) rm -rf -- "$kept" ;;
        *) echo "  FAIL  refusing to remove unexpected artifact path: $kept" >&2; exit 1 ;;
    esac
}

# 1. Inherited tag at the released commit: prepare succeeds, reports the inherited tag, and leaves
#    the source repository's tag untouched.
at_head="$root/at-head"
make_repo "$at_head"
head=$(git -C "$at_head" rev-parse HEAD)
git -C "$at_head" tag -a "$tag" "$head" -m "fixture internal tag"
before=$(git -C "$at_head" rev-parse "refs/tags/$tag")
out="$root/at-head.out"
if ! run_prepare "$at_head" "$out"; then
    cat "$out" >&2
    echo "  FAIL  --prepare failed with an inherited tag at HEAD" >&2
    exit 1
fi
remove_kept "$out"
after=$(git -C "$at_head" rev-parse "refs/tags/$tag")
[ "$before" = "$after" ] || { echo "  FAIL  --prepare changed the source repository's tag" >&2; exit 1; }
grep -Fxq "internal tag $tag present at $head; packaging tag in the temporary clone replaces it" "$out" \
    || { echo "  FAIL  --prepare did not report the inherited tag at $head" >&2; exit 1; }
echo "  ok    inherited tag at the released commit is reported and replaced only in the temporary clone"

# 2. Inherited tag elsewhere: prepare stops clearly before replacing anything.
elsewhere="$root/elsewhere"
make_repo "$elsewhere"
old=$(git -C "$elsewhere" rev-parse HEAD)
git -C "$elsewhere" tag -a "$tag" "$old" -m "fixture internal tag"
printf '\nsecond fixture commit\n' >> "$elsewhere/README.md"
git -C "$elsewhere" commit -qam 'second fixture commit'
head2=$(git -C "$elsewhere" rev-parse HEAD)
before2=$(git -C "$elsewhere" rev-parse "refs/tags/$tag")
out2="$root/elsewhere.out"
if run_prepare "$elsewhere" "$out2"; then
    cat "$out2" >&2
    echo "  FAIL  --prepare succeeded with an inherited tag pointing at another commit" >&2
    exit 1
fi
remove_kept "$out2"
grep -Fq "release: internal tag $tag points at $old, not the commit being released ($head2); refusing to replace it in the temporary clone" "$out2" \
    || { cat "$out2" >&2; echo "  FAIL  --prepare did not stop with the expected elsewhere-tag message" >&2; exit 1; }
grep -Fq 'Artifacts kept at:' "$out2" && { echo "  FAIL  --prepare kept artifacts after refusing an elsewhere tag" >&2; exit 1; }
after2=$(git -C "$elsewhere" rev-parse "refs/tags/$tag")
[ "$before2" = "$after2" ] || { echo "  FAIL  --prepare changed the source repository's elsewhere tag" >&2; exit 1; }
echo "  ok    inherited tag pointing elsewhere stops with a clear error and changes nothing"

# 3. No inherited tag: prepare succeeds as before and prints no inherited-tag line.
no_tag="$root/no-tag"
make_repo "$no_tag"
out3="$root/no-tag.out"
if ! run_prepare "$no_tag" "$out3"; then
    cat "$out3" >&2
    echo "  FAIL  --prepare failed with no inherited tag" >&2
    exit 1
fi
remove_kept "$out3"
if grep -Fq "internal tag $tag present at" "$out3"; then
    echo "  FAIL  --prepare printed an inherited-tag line when no tag existed" >&2
    exit 1
fi
[ -z "$(git -C "$no_tag" tag -l "$tag")" ] || { echo "  FAIL  --prepare created a tag in the source repository" >&2; exit 1; }
echo "  ok    no inherited tag leaves prepare behaviour unchanged"

# 4. Wrong identity: prepare refuses before building anything public.
wrong_id="$root/wrong-id"
make_repo "$wrong_id"
git -C "$wrong_id" config user.email 'release-check@example.invalid'
out4="$root/wrong-id.out"
if run_prepare "$wrong_id" "$out4"; then
    remove_kept "$out4"
    echo "  FAIL  --prepare succeeded with a git user.email that is not the maintainer address" >&2
    exit 1
fi
grep -Fq "release: git user.email is 'release-check@example.invalid', not the pgxn.toml maintainer address '$maint_email'" "$out4" \
    || { cat "$out4" >&2; echo "  FAIL  --prepare did not stop with the expected identity message" >&2; exit 1; }
grep -Fq 'Artifacts kept at:' "$out4" && { echo "  FAIL  --prepare kept artifacts after refusing the identity" >&2; exit 1; }
echo "  ok    a git user.email other than the maintainer address is refused"
