#!/usr/bin/env bash
# Regenerate the iwd source tarball from the pinned upstream tag.
#
# WHY THIS EXISTS
#
#   iwd publishes git tags but no release tarballs, and git.kernel.org's snapshot endpoint
#   refuses automated fetches (HTTP 403/400 on curl). So the pin in docs/versions.md is the
#   sha256 of a tarball this script generates, not of an upstream artefact.
#
#   The trust anchor is the COMMIT below: a first-party kernel.org tag, which git verifies
#   cryptographically. A tag can be moved, so the commit is re-checked after cloning and the
#   script refuses to continue if it no longer matches. A moved tag is a supply-chain event,
#   not a routine update.
#
# USAGE
#
#   scripts/fetch-iwd.sh            regenerate and compare against the pin
#   scripts/fetch-iwd.sh --list     print the version and commit, change nothing

set -euo pipefail

UPSTREAM_URL=https://git.kernel.org/pub/scm/network/wireless/iwd.git
UPSTREAM_TAG=3.12
# The commit tag 3.12 points at. Git verified this when the tag was cloned.
UPSTREAM_COMMIT=d003d0e593323b3de427f01284ede81ba61e9dcc

project_root=$(cd "$(dirname "$0")/.." && pwd)
sources="$project_root/sources"
work="$project_root/build/iwdsrc"
pkgdir="$project_root/build/.iwd-pkg"
out="$sources/iwd-${UPSTREAM_TAG}.tar.xz"

if [[ "${1:-}" == "--list" ]]; then
    echo "iwd $UPSTREAM_TAG = $UPSTREAM_COMMIT"
    exit 0
fi

if [[ ! -d "$work/.git" ]]; then
    mkdir -p "$work"
    echo "cloning tag $UPSTREAM_TAG (depth 1)"
    git clone --depth 1 --branch "$UPSTREAM_TAG" "$UPSTREAM_URL" "$work"
fi

actual=$(git -C "$work" rev-parse HEAD)
if [[ "$actual" != "$UPSTREAM_COMMIT" ]]; then
    echo "FAIL upstream tag $UPSTREAM_TAG is now $actual" >&2
    echo "     this script pins $UPSTREAM_COMMIT" >&2
    echo "     a moved tag is a supply-chain event: review the diff, then update both" >&2
    exit 1
fi
echo "upstream $UPSTREAM_TAG = $actual (verified)"

# iwd is a NON-RECURSIVE automake project: one top-level Makefile.am builds src/, client/,
# monitor/ and the bundled ell/ together. There is no src/Makefile.am, which reads like a
# broken checkout until you know that.
rm -rf "$pkgdir"
mkdir -p "$pkgdir"
cp -a "$work/." "$pkgdir/"
rm -rf "$pkgdir/.git"

# --sort/--mtime/--owner make the sha256 stable, so the pin verifies on someone else machine.
tar --sort=name --mtime='UTC 2026-01-01' --owner=0 --group=0 --numeric-owner \
    -cJf "$out" -C "$pkgdir" .
rm -rf "$pkgdir"

sha=$(sha256sum "$out" | cut -d' ' -f1)
echo
echo "wrote  sources/iwd-${UPSTREAM_TAG}.tar.xz  ($(du -h "$out" | cut -f1))"
echo "sha256 $sha"
echo
pinned=$(grep -oE "iwd-${UPSTREAM_TAG}\.tar\.xz \| [0-9a-f]{64}" \
    "$project_root/docs/versions.md" | grep -oE '[0-9a-f]{64}' | head -1 || true)
if [[ -n "$pinned" ]]; then
    if [[ "$sha" == "$pinned" ]]; then
        echo "MATCHES the pin in docs/versions.md"
    else
        echo "DIFFERS from the pin in docs/versions.md:" >&2
        echo "  pinned $pinned" >&2
        echo "  built $sha" >&2
        exit 1
    fi
else
    echo "no pin found for this file in docs/versions.md -- add the sha256 above as a row"
fi
