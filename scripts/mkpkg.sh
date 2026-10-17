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
# Optional 6th argument: the paths this package ships as CONFIGURATION rather than as
# immutable payload, comma-separated and DESTDIR-relative ("etc/login.defs"). They are
# recorded in the manifest's `config:` section and `clay-pkg verify-installed` reports a
# changed config file as "config changed" instead of failing on it -- see the section below.
config="${6:-}"
arch="x86_64"

[[ -d "$stage" ]] || { echo "FAIL mkpkg: stage dir missing: $stage" >&2; exit 1; }

project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
keys_dir="$project_root/keys"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/.clay"
# Scratch files live in $work, NOT in $work/.clay. The archive is built with
# `-C "$work" .clay`, which takes the whole directory, so anything left in .clay/ is packed
# as payload: a first attempt put these two there and every package then held two entries
# its manifest did not list, which scripts/pkg-closure.sh rejected for all six rebuilt
# packages ("lists 405 files but tar holds 407 payload entries").

# The file list first, on its own, so the `config:` section above can be checked against it.
# `<path> <hash|-> <mode>` per line; a path may contain a space, so the path is everything
# before the LAST TWO fields.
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
done > "$work/filelist"

# The paths a `config:` declaration may name: the regular files this package ships. A
# directory ("-" as the hash) and a symlink (LINK:<target>) are not configuration -- one is a
# container, the other is a pointer -- so neither can be declared.
awk '{
    mode = $NF; hash = $(NF - 1); path = ""
    for (i = 1; i <= NF - 2; i++) path = (i == 1 ? $i : path " " $i)
    if (path != "" && hash != "-" && hash !~ /^LINK:/) print path
}' "$work/filelist" > "$work/configurable"

{
    printf 'name: %s\nversion: %s\narch: %s\ndepends: %s\n' \
        "$name" "$ver" "$arch" "$deps"
    # The `config:` section, emitted BEFORE `files:` and only when the package declares any.
    #
    # Placement is load-bearing. Every consumer in this tree reads the file list as
    # "everything from the line `files:` to the end of the manifest" (awk '/^files:$/{f=1;next}
    # f' in mkunion.sh, pkg-closure.sh and clay-pkg.sh), so a section AFTER `files:` would be
    # read as file rows. Before it, the header stays a header and the old readers are untouched.
    #
    # One path per line, not a comma-separated value, because a recorded path may contain a
    # space (26 of them do) and could contain a comma: cmake's "Visual Studio 17 2022.rst" is
    # the reason the file list is TAB-normalised everywhere, and a second delimiter-sensitive
    # format would be the same defect one level up.
    if [ -n "$config" ]; then
        printf 'config:\n'
        IFS=',' read -r -a _cfg <<< "$config"
        for _c in ${_cfg[@]+"${_cfg[@]}"}; do
            _c=$(printf '%s' "$_c" | awk '{$1=$1};1')     # trim
            [ -n "$_c" ] || continue
            # A declared config path must be a regular file this package actually ships.
            # The declaration is the only thing that makes `verify-installed` stop comparing a
            # path, so an unchecked one would be a way to exempt anything from the check --
            # including a path that does not exist, or a whole directory.
            case "$_c" in
                /*|./*|../*|*/../*|*/..)
                    printf 'FAIL mkpkg: %s: config path "%s" must be relative to /, no ".." \n' \
                        "$name" "$_c" >&2
                    exit 1 ;;
            esac
            if ! grep -qxF "$_c" "$work/configurable"; then
                printf 'FAIL mkpkg: %s declares config path "%s", which it does not ship as a regular file\n' \
                    "$name" "$_c" >&2
                printf '       A config declaration exempts that path from verify-installed'"'"'s hash\n' >&2
                printf '       comparison, so it may only name a file in this package'"'"'s own files list.\n' >&2
                exit 1
            fi
            printf '%s\n' "$_c"
        done
    fi
    printf 'files:\n'
    cat "$work/filelist"
} > "$work/.clay/manifest"

# Payload + manifest, deterministic order, root-owned, xz.
# Reproducible timestamp policy (F.35).
#
# Every member of every .clay archive used to carry the wall-clock mtime of the
# staging tree, because the tar invocation pinned order, owner and group but NOT
# time. Two builds of identical content therefore produced different archive
# bytes. Measured in F.34: member counts and ownership matched exactly while every
# mtime differed.
#
# CLAY_BUILD_EPOCH is the v0.1.0 release tag commit time (2026-09-20T23:44:48+03:00,
# epoch 1789937088). It is derived from the project's own release history rather
# than chosen arbitrarily, and it is stable for the whole v0.1.x line. Override
# with SOURCE_DATE_EPOCH only if the build system genuinely supplies one; an
# override is recorded in the build log so a stray value cannot silently change
# every artifact.
#
# GNU tar does NOT consume SOURCE_DATE_EPOCH by itself -- verified in F.35: member
# mtimes stayed at build time when the variable was exported but --mtime was not
# passed. The flag is therefore mandatory, not a convenience.
: "${CLAY_BUILD_EPOCH:=1789937088}"
: "${SOURCE_DATE_EPOCH:=$CLAY_BUILD_EPOCH}"
export SOURCE_DATE_EPOCH

tar --sort=name --owner=0 --group=0 --mtime="@$SOURCE_DATE_EPOCH" -cJf "$out" \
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

# Artifact identity, emitted with the PACKED event.
#
# WHAT THIS IS: the digest and size of the exact final archive bytes, hashed AFTER
# tar completed and closed the file. This is the same A that the signature at
# line 87 covers, so the log event and the signature refer to one object.
#
# WHAT THIS IS NOT: a provenance attestation. It says which bytes were written.
# It says nothing about whether the inputs, the recipes, or the compiler were
# trustworthy, and it does not make this build host trustworthy. See
# docs/consumption-evidence-spec.md.
#
# Compatibility: the two new fields are APPENDED after the existing tokens, so a
# consumer matching `PACKED <name> (<n> entries) -> <path>` still matches. The
# digest is the FULL 64 hex characters; a prefix would be useless for matching.
#
# Fail closed. An absent, unreadable, or unhashable archive must NOT produce a
# PACKED line, because a PACKED line carrying an empty or fabricated digest is
# worse than no line at all: it would be read as evidence by exactly the tooling
# this phase exists to feed.
[[ -f "$out" ]] || { echo "FAIL mkpkg: archive missing at finalization: $out" >&2; exit 1; }
[[ -r "$out" ]] || { echo "FAIL mkpkg: archive not readable at finalization: $out" >&2; exit 1; }

archive_sha=$(sha256sum "$out" | cut -d' ' -f1) \
    || { echo "FAIL mkpkg: cannot hash the finalized archive $out" >&2; exit 1; }
[[ -n "$archive_sha" ]] \
    || { echo "FAIL mkpkg: empty digest for the finalized archive $out" >&2; exit 1; }
case "$archive_sha" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
    *) echo "FAIL mkpkg: malformed digest '$archive_sha' for $out" >&2; exit 1 ;;
esac
archive_size=$(wc -c < "$out" | tr -d ' ') \
    || { echo "FAIL mkpkg: cannot size the finalized archive $out" >&2; exit 1; }

# The archive digest is a property of the archive on disk. It is deliberately NOT
# placed inside the archive: a file cannot contain its own digest.
printf 'PACKED %s-%s (%s entries) -> %s sha256=%s size=%s\n' \
    "$name" "$ver" "$n" "$out" "$archive_sha" "$archive_size"
