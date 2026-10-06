#!/usr/bin/env bash
# Verify dependency closure over a directory of .clay packages (decision 0004).
#
# For every package: read .clay/manifest from the tar, collect provides
# (name) and requires (depends, comma-separated). Every requirement must be
# satisfied by the set; every package file must be listed exactly once.
# Also verifies the detached Ed25519 signature of every package against the project's
# signing key. Unlike the previous GPG check, this is MANDATORY: signing is not optional
# for a CLAY package, so a package with no signature is a build failure here rather than a
# warning. The old version printed "no signing key; skipping signature check" and exited 0,
# which meant a build with no key at all produced a completely unsigned package set and
# reported success.
# Exits non-zero with a report otherwise.
#
# Usage: bash scripts/pkg-closure.sh <pkg-dir>
set -eu
set -o pipefail
export LC_ALL=C

pkg_dir="${1:?usage: pkg-closure.sh <pkg-dir>}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
keys_dir="$project_root/keys"
sign_pub="$keys_dir/clay-release-ed25519.pub"

# The signing key is mandatory, and its ABSENCE stops the build here. The previous version
# carried `have_key=false` and printed "no signing key; skipping signature check" and
# exited 0 -- so a build with no key produced a completely unsigned package set and
# reported success. This is the one place a missing tool must be fatal, because the thing
# it is missing is the property the package set is supposed to have.
[[ -f "$sign_pub" ]] || {
    echo "FAIL closure: no signing key at $sign_pub" >&2
    echo "      run scripts/generate-signing-key.sh. An unsigned package set is not a CLAY" >&2
    echo "      package set, and clay-install will refuse to install one." >&2
    exit 1
}
command -v openssl >/dev/null 2>&1 || {
    echo "FAIL closure: openssl is required to verify package signatures" >&2
    exit 1
}

provides=" "
fail=0
report="$tmp/reqs.txt"
: > "$report"

shopt -s nullglob
pkgs=( "$pkg_dir"/*.clay )
(( ${#pkgs[@]} > 0 )) || { echo "FAIL closure: no .clay packages in $pkg_dir" >&2; exit 1; }

for p in "${pkgs[@]}"; do
    base=$(basename "$p")
    man="$tmp/${base}.manifest"
    if ! tar -xOf "$p" .clay/manifest > "$man" 2>/dev/null; then
        echo "FAIL closure: $base has no .clay/manifest" >&2
        fail=1
        continue
    fi
    name=$(awk -F': ' '/^name: /{print $2}' "$man")
    ver=$(awk -F': ' '/^version: /{print $2}' "$man")
    deps=$(awk -F': ' '/^depends: /{print $2}' "$man")
    [ -n "$name" ] && [ -n "$ver" ] || { echo "FAIL closure: $base manifest missing name/version" >&2; fail=1; continue; }
    provides="$provides$name "
    printf '%s' "$deps" | tr ',' '\n' | awk '{$1=$1};1' | while read -r d; do
        [ -n "$d" ] || continue
        printf '%s needs %s\n' "$name" "$d" >> "$report"
    done
    # every payload file listed exactly once in files:
    n_tar=$(tar -tf "$p" | grep -vc -e '^\./$' -e '^\.clay/$' -e '^\.clay/manifest$' || true)
    n_man=$(awk '/^files:$/{f=1;next} f' "$man" | grep -c . || true)
    if [[ "$n_tar" != "$n_man" ]]; then
        echo "FAIL closure: $base lists $n_man files but tar holds $n_tar payload entries" >&2
        fail=1
    fi
    # Verify the detached Ed25519 signature. Mandatory: no signature is a failure, not a
    # warning. The signed message is the exact byte string clay-install recomputes, so this
    # check and the installer's are the same check on the same bytes -- if they disagree,
    # one of them is wrong, and the disagreement would show up as an install that rejects
    # every package this script approved.
    sig="${p}.sig"
    if [[ ! -f "$sig" ]]; then
        echo "FAIL closure: $base has no .sig file (signing is enforced)" >&2
        fail=1
    elif [[ ! -s "$sig" ]]; then
        # An empty .sig is what an interrupted signing run leaves behind. Treating it as
        # "present but invalid" would blame the package; treating it as absent is the
        # honest description, and the installer draws the same distinction.
        echo "FAIL closure: $base has an EMPTY .sig file (interrupted signing?)" >&2
        fail=1
    else
        sigmsg="$tmp/${base}.sigmsg"
        printf 'clay-package-v1 %s' "$(sha256sum "$p" | cut -d' ' -f1)" > "$sigmsg"
        if openssl pkeyutl -verify -pubin -inkey "$sign_pub" -rawin \
               -in "$sigmsg" -sigfile "$sig" >/dev/null 2>&1; then
            echo "SIG  OK $base"
        else
            echo "FAIL closure: $base signature does NOT verify against $sign_pub" >&2
            echo "      Either the package was altered after signing, or the signer is" >&2
            echo "      broken. clay-install will reject this package." >&2
            fail=1
        fi
    fi
    printf 'PKG %-12s %-10s deps:[%s] files:%s\n' "$name" "$ver" "$deps" "$n_man"
done

while read -r who _ need; do
    [ -n "${need:-}" ] || continue
    case "$provides" in
        *" $need "*) ;;
        *) echo "FAIL closure: $who requires missing package [$need]" >&2; fail=1 ;;
    esac
done < "$report"

[[ "$fail" -eq 0 ]] || exit 1
echo "PASS: dependency closure holds over ${#pkgs[@]} packages."
