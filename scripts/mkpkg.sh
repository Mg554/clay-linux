#!/usr/bin/env bash
# Pack one staged DESTDIR tree into a .clay package (decision 0004).
#
# Format: xz-compressed tar with:
#   ./.clay/manifest   — name, version, arch, depends, then per-file lines:
#                         <path> <sha256|-> <mode>
#                         (path is DESTDIR-relative, no leading slash;
#                          directories get "-" instead of a hash)
#   ./<payload...>      — the staged files at their DESTDIR-relative paths
#
# Also produces a detached GPG signature: <out>.sig
#
# Usage: bash scripts/mkpkg.sh <stage-dir> <name> <version> "<deps>" <out.clay>
#   <deps> is a comma-separated runtime dependency list (may be empty).
#   The manifest's name/version must match docs/versions.md pins (checked
#   by the caller, chroot-pkg-all.sh).
#
# Verification is the installer's job (mkunion.sh re-checks every hash);
# this script ALSO self-checks by re-listing the tar it just wrote.
set -eu
set -o pipefail
export LC_ALL=C

stage="$1"; name="$2"; ver="$3"; deps="$4"; out="$5"
arch="x86_64"

[[ -d "$stage" ]] || { echo "FAIL mkpkg: stage dir missing: $stage" >&2; exit 1; }

project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
keys_dir="$project_root/keys"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/.clay"

{
    printf 'name: %s\nversion: %s\narch: %s\ndepends: %s\nfiles:\n' \
        "$name" "$ver" "$arch" "$deps"
    ( cd "$stage" && find . -mindepth 1 -printf '%y %m %p\n' | sort -k3 ) |
    while read -r type mode path; do
        rel=${path#./}
        if [[ "$type" == d ]]; then
            printf '%s - %s\n' "$rel" "$mode"
        elif [[ "$type" == l ]]; then
            printf '%s LINK:%s %s\n' "$rel" "$(readlink "$stage/$rel")" "$mode"
        elif [[ "$type" == f ]]; then
            printf '%s %s %s\n' "$rel" "$(sha256sum "$stage/$rel" | awk '{print $1}')" "$mode"
        else
            printf 'FAIL mkpkg: unsupported type %s: %s\n' "$type" "$rel" >&2
            exit 1
        fi
    done
} > "$work/.clay/manifest"

# Payload + manifest, deterministic order, root-owned, xz.
tar --sort=name --owner=0 --group=0 -cJf "$out" \
    -C "$stage" . -C "$work" .clay

# Self-check: manifest inside the tar matches what we wrote.
if ! tar -xOf "$out" .clay/manifest | cmp -s - "$work/.clay/manifest"; then
    echo "FAIL mkpkg: manifest roundtrip mismatch for $name" >&2
    exit 1
fi

# Sign the package with the project signing key.
sig="${out}.sig"
if [[ -d "$keys_dir" && -f "$keys_dir/pubring.kbx" ]]; then
    gpg --homedir "$keys_dir" --batch --yes --detach-sign --armor --output "$sig" "$out"
    echo "SIGNED $out -> $sig"
else
    echo "WARN mkpkg: no signing key in $keys_dir; package unsigned" >&2
    # Touch a placeholder so the file exists (pkg-closure will enforce later)
    touch "$sig"
fi

n=$(tar -tf "$out" | wc -l)
printf 'PACKED %s-%s (%s entries) -> %s\n' "$name" "$ver" "$n" "$out"
