#!/bin/sh
# Copyright (c) 2026 Robert August Vincent II <pillarsdotnet@gmail.com>
# Co-author: Claude Code.
# Fetch the pinned upstream commit and pack it as the orig tarball.
#
# THE COMMIT IS PINNED IN .forgejo/upstream.conf AND VERIFIED HERE. A branch
# name would move between builds, so the same packaging commit would produce
# different binaries under the same version string; a tag can be repointed by
# whoever controls the repository. This script checks out UPSTREAM_COMMIT and
# then asserts that HEAD is exactly that SHA, so a repository that quietly
# serves something else fails the build instead of shipping.
#
# The version is <UPSTREAM_BASE>+git<committer stamp>.<short sha>, all three
# parts derived from the pinned commit, so it is reproducible rather than
# dependent on when the build ran. The committer date is used and not the
# author date, because a rebased or cherry-picked commit keeps its author date
# and two different trees could otherwise claim the same stamp.
#
# NOTHING HERE VERIFIES UPSTREAM'S OWN IDENTITY. sane-backends publishes no
# signed tags, so debian/upstream/checksums records what was packaged rather
# than attesting to it - a weaker guarantee than a signature, stated plainly.
# The pinned SHA is what carries the real weight: a git commit id covers its
# whole tree and history, so serving different content under it is not
# something the hosting side can do quietly.
set -eu

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=/dev/null
. "$repo_root/.forgejo/upstream.conf"

: "${UPSTREAM_REPO:?missing from .forgejo/upstream.conf}"
: "${UPSTREAM_COMMIT:?missing from .forgejo/upstream.conf}"
: "${UPSTREAM_BASE:?missing from .forgejo/upstream.conf}"

# A short SHA would be ambiguous and a branch name would not be pinned at all.
case "$UPSTREAM_COMMIT" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) echo "UPSTREAM_COMMIT must be a full 40-character SHA, got: $UPSTREAM_COMMIT" >&2
       exit 1 ;;
esac

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
src="$workdir/backends"

echo "fetching $UPSTREAM_REPO at $UPSTREAM_COMMIT" >&2
git init --quiet "$src"
git -C "$src" remote add origin "$UPSTREAM_REPO"
# Ask for the one commit by id. Servers that refuse a SHA in want fall back to
# fetching everything, which is slower but still lands on the same object.
if ! git -C "$src" fetch --quiet --depth 1 origin "$UPSTREAM_COMMIT" 2>/dev/null; then
    echo "  server refused a fetch by commit id; fetching the whole history" >&2
    git -C "$src" fetch --quiet origin
fi
git -C "$src" checkout --quiet "$UPSTREAM_COMMIT"

# THE CHECK THAT MAKES THE PIN MEAN SOMETHING.
got="$(git -C "$src" rev-parse HEAD)"
if [ "$got" != "$UPSTREAM_COMMIT" ]; then
    echo "FATAL: asked for $UPSTREAM_COMMIT but got $got" >&2
    exit 1
fi
echo "  verified HEAD is $got" >&2

sha="$(git -C "$src" rev-parse --short=7 HEAD)"
stamp="$(TZ=UTC git -C "$src" show -s --format=%cd --date=format-local:%Y%m%d%H%M%S HEAD)"
version="${UPSTREAM_BASE}+git${stamp}.${sha}"
echo "  upstream version: $version" >&2

# autogen.sh reconstructs the version from git, which is gone once .git is
# removed, and then reports UNKNOWN. Writing it here is what autogen.sh's own
# header says to do, and it keeps the built library's version honest.
printf '%s\n' "$version" > "$src/.tarball-version"

rm -rf "$src/.git"
# Reproducible: a fixed mtime taken from the commit rather than "now", so the
# same pin always produces the same bytes and the checksum below means
# something.
mtime="$(TZ=UTC date -u -d "$(echo "$stamp" | sed -E \
    's/(....)(..)(..)(..)(..)(..)/\1-\2-\3 \4:\5:\6/')" +%s)"
# --mode=go-w IS WHAT MAKES THIS REPRODUCIBLE ACROSS MACHINES, and its
# absence is why the first CI build disagreed with a tarball built by hand.
# git records only the executable bit, so a checkout's modes come from the
# caller's umask: 002 on the workstation gives 664 and 775, the container's
# 022 gives 644 and 755, and the archives then differ in every single member
# while listing identical files. Clearing group and other write normalises
# both to git's own canonical 644 and 755.
#
# Two runs on ONE machine were byte-identical before this, which proved the
# archive does not depend on when it was built and said nothing about where.
tar --sort=name --owner=root:0 --group=root:0 --mtime="@$mtime" --mode=go-w \
    -czf "$repo_root/../sane-backends_${version}.orig.tar.gz" \
    -C "$workdir" --transform="s,^backends,sane-backends-${version}," \
    backends

# debian/upstream/checksums is a provenance record kept in git, so an
# automated build VERIFIES it rather than rewriting it. Rewriting would make
# the file always agree with whatever was just fetched, which is the one thing
# it must not do: a repointed UPSTREAM_COMMIT whose checksums were never
# refreshed would then pass silently. It also means a build does not modify
# its own source tree, which the first CI run proved matters - orig-source.sh
# died on "Read-only file system" the moment the checkout was not writable.
#
# Set ORIG_SOURCE_VERIFY=0 to refresh the record, which is what a maintainer
# does after moving the pin.
checksums="$repo_root/debian/upstream/checksums"
actual="$(sha256sum "$repo_root/../sane-backends_${version}.orig.tar.gz" | cut -d' ' -f1)"

if [ "${ORIG_SOURCE_VERIFY:-1}" = "1" ] && [ -f "$checksums" ]; then
    recorded="$(awk -v f="sane-backends_${version}.orig.tar.gz" \
        '$2 == f { print $1 }' "$checksums")"
    if [ -z "$recorded" ]; then
        echo "FATAL: $checksums records nothing for sane-backends_${version}.orig.tar.gz" >&2
        echo "  The pin was moved without refreshing it. Re-run with" >&2
        echo "  ORIG_SOURCE_VERIFY=0 to record the new tarball." >&2
        exit 1
    fi
    if [ "$recorded" != "$actual" ]; then
        echo "FATAL: the fetched tarball does not match the recorded checksum." >&2
        echo "  recorded: $recorded" >&2
        echo "  actual:   $actual" >&2
        exit 1
    fi
    echo "  checksum matches the committed record" >&2
else
    mkdir -p "$repo_root/debian/upstream"
    {
        printf '# Written by debian/orig-source.sh; records what was packaged.\n'
        printf 'upstream-repo: %s\n' "$UPSTREAM_REPO"
        printf 'upstream-commit: %s\n' "$UPSTREAM_COMMIT"
        printf '%s  %s\n' "$actual" "sane-backends_${version}.orig.tar.gz"
    } > "$checksums"
    cat "$checksums"
fi

echo >&2
echo "wrote ../sane-backends_${version}.orig.tar.gz" >&2
echo "Next: dch --newversion ${version}-1" >&2
