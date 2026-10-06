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
# Also produces a detached signature: <out>.sig, a raw Ed25519 signature over the byte
# string "clay-package-v1 <sha256 of the .clay file>". See the signing section below.
#
# Usage: bash scripts/mkpkg.sh <stage-dir> <name> <version> "<deps>" <out.clay>
#   <deps> is a comma-separated runtime dependency list (may be empty).
#   The manifest's name/version must match docs/versions.md pins (checked
#   by the caller, chroot-pkg-all.sh).
#
# Verification is the installer's job, and clay-install now does it: this script proves the
# signature verifies at write time, and the installer proves it again before extraction and
# again at extraction. This script ALSO self-checks by re-listing the tar it just wrote.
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

# Sign the package.
#
# WHAT IS SIGNED: the exact byte string "clay-package-v1 <sha256 of the .clay file>", with
# no trailing newline. The package is an xz tar holding ./...payload and ./.clay/manifest,
# so signing the file covers both -- there is no separate manifest digest to check, and
# therefore no window in which a payload and a manifest can disagree.
#
# Ed25519 via openssl, replacing an OpenPGP RSA signature. GPG produced a signature nothing
# in the installed system could verify: the medium has no gpg, no gpgv and no sqv, so the
# signed package set was unverifiable at the only point verification matters. openssl is
# already in the package set, so this adds no runtime dependency.
#
# The signature is written ALONGSIDE the package rather than inside it. Inside would be
# self-referential -- the signature would be of a file that does not exist until the
# signature is in it -- and it would be extracted into the target root, where a signature
# sitting next to the payload it covers is one `rm` away from being useless.
sig="${out}.sig"
sign_key="$keys_dir/clay-release-ed25519.pem"

if [[ -f "$sign_key" ]]; then
    msg=$(printf 'clay-package-v1 %s' "$(sha256sum "$out" | cut -d' ' -f1)")
    printf '%s' "$msg" > "$work/.clay/sigmsg"
    if ! openssl pkeyutl -sign -inkey "$sign_key" -rawin \
            -in "$work/.clay/sigmsg" -out "$sig" 2>/dev/null; then
        echo "FAIL mkpkg: could not sign $out" >&2
        rm -f "$sig"
        exit 1
    fi
    # Verify what was just written, against the public key, before declaring success. A
    # signature file that exists but does not verify is worse than none: the installer's
    # gate treats presence as meaningful, and a broken signer would be discovered as
    # "all 144 packages rejected" rather than as "the signer is broken".
    pub="$keys_dir/clay-release-ed25519.pub"
    [[ -f "$pub" ]] || { echo "FAIL mkpkg: no public key at $pub" >&2; rm -f "$sig"; exit 1; }
    if ! openssl pkeyutl -verify -pubin -inkey "$pub" -rawin \
            -in "$work/.clay/sigmsg" -sigfile "$sig" >/dev/null 2>&1; then
        echo "FAIL mkpkg: the signature just written does not verify against $pub" >&2
        rm -f "$sig"
        exit 1
    fi
    echo "SIGNED $out -> $sig"
else
    # No signing key. The package is still built, and the signature is absent rather than
    # present-and-empty: an empty .sig is indistinguishable from an interrupted signing run,
    # and the installer treats an absent signature as UNKNOWN and a present one as a
    # verification failure. The two mean different things and must not share a state.
    echo "FAIL mkpkg: no signing key at $sign_key -- refusing to build an unsigned package" >&2
    echo "      run scripts/generate-signing-key.sh first" >&2
    rm -f "$sig"
    exit 1
fi

n=$(tar -tf "$out" | wc -l)
printf 'PACKED %s-%s (%s entries) -> %s\n' "$name" "$ver" "$n" "$out"
