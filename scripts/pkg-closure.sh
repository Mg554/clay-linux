#!/usr/bin/env bash
# Verify dependency closure over a directory of .clay packages (decision 0004).
#
# For every package: read .clay/manifest from the tar, collect provides
# (name) and requires (depends, comma-separated). Every requirement must be
# satisfied by the set; every package file must be listed exactly once.
# Exits non-zero with a report otherwise.
#
# Usage: bash scripts/pkg-closure.sh <pkg-dir>
set -eu
set -o pipefail
export LC_ALL=C

pkg_dir="${1:?usage: pkg-closure.sh <pkg-dir>}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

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
