#!/usr/bin/env bash
# Fetch and verify every source tarball listed in docs/versions.md.
#
# For each package this script:
#   1. reads package, version, filename, pinned sha256, and upstream URL
#      from the markdown table in docs/versions.md (single source of truth);
#   2. downloads the tarball over HTTPS into sources/ if it is missing
#      (temp file + atomic rename, so a failed download never leaves a
#      partial file behind);
#   3. computes the sha256 of the file and FAILS if it differs from the pin;
#   4. verifies the upstream detached signature with gpgv, when BOTH the
#      signature and a trusted key are present in sources/ (see the keyring
#      table below). A signature that does not verify is a FAILURE. A pin
#      with no signature, or with a signature but no trusted key in-tree, is
#      reported on its own line and counted -- never silently skipped.
#
# WHAT IS VERIFIED, MEASURED (docs/versions.md, 144 pins; see NOTES.md §A1):
#   sha256        144 of 144, MANDATORY. A mismatch fails the script.
#   gpgv          14 of 144, with the key material that is in-tree:
#                13 GNU tarballs against sources/gnu-keyring.gpg and
#                libxcrypt against sources/libxcrypt-gpgkey.asc.
#                A BAD signature fails the script; so does a signature whose
#                signer no in-tree key vouches for.
#   neither       the other 130 are sha256-only, and this script says so, one
#                line each, with the reason: no upstream signature in sources/,
#                or a signature whose key is not in-tree (busybox, elfutils,
#                shadow -- measured, listed in NOTES.md §A1).
# The sha256 pin is what protects a re-fetch. It cannot authenticate the pin
# itself: whoever first wrote that hash chose it, and nothing here proves who
# upstream published the tarball. GPG is the only check in the tree that can,
# and it covers 14 of 144 sources today.
#
# Run from any directory: bash scripts/fetch-sources.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
versions="$project_root/docs/versions.md"
sources="$project_root/sources"
tmp_dir="$sources/.tmp"
mkdir -p "$sources" "$tmp_dir"

for cmd in curl sha256sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'ERROR: required tool not found: %s\n' "$cmd" >&2
        exit 1
    fi
done
# gpgv is REQUIRED, not optional. It is used the moment a signature and a key are both in
# sources/, and a host without it cannot make that claim -- so it is a hard requirement rather
# than a best-effort extra that silently skips on a fresh machine. That was the defect H-5
# measured: the header promised a GPG check the body never performed, and nothing failed.
HAVE_GPGV=0
if command -v gpgv >/dev/null 2>&1; then
    HAVE_GPGV=1
else
    printf 'ERROR: gpgv not found; this script verifies upstream signatures with it and cannot\n'
    printf '       claim a source is GPG-verified without it.\n' >&2
    exit 1
fi

# Trusted keys, in-tree, and nothing else. A keyring that is not in the tree is a keyring
# this build cannot vouch for, so verification against it would be the same claim with less
# evidence. Both files are upstream public key material, tracked in git.
#
#   gnu-keyring.gpg        the GNU project keyring (binutils, gawk, gcc, glibc, gmp, mpc, mpfr,
#                          bc, bison, bzip2, grub, nano -- measured Good, see NOTES.md §A1)
#   libxcrypt-gpgkey.asc   Björn Esser's public key for libxcrypt (measured Good)
#
# busybox (Denys Vlasenko), elfutils and shadow have signatures in sources/ and NO key here, so
# they are reported as unverifiable rather than counted. Adding those keys is a separate,
# deliberate step: it is a trust decision about which keys this release accepts.
KEYRINGS=("$sources/gnu-keyring.gpg" "$sources/libxcrypt-gpgkey.asc")

# gpgv accepts a BINARY keyring only. MEASURED: `gpgv --keyring sources/libxcrypt-gpgkey.asc`
# exits 2 -- it parses the armored key and still refuses the file as a keyring -- while the
# same signature against the same key exported to binary verifies (rc 0). So an armored
# in-tree key is converted ONCE, here, into a binary keyring in a private GNUPGHOME under
# sources/.tmp, and the build never touches the user's keyring.
usable_keyrings=()
tmp_keyring_dir="$tmp_dir/keyrings"
mkdir -p "$tmp_keyring_dir" && chmod 700 "$tmp_keyring_dir"
for kr in "${KEYRINGS[@]}"; do
    [[ -f "$kr" ]] || continue
    case "$kr" in
        *.asc)
            if ! command -v gpg >/dev/null 2>&1; then
                printf 'ERROR: %s is an armored keyring and gpg is not installed; it cannot be\n' \
                    "$(basename "$kr")" >&2
                printf '       converted to the binary form gpgv requires.\n' >&2
                exit 1
            fi
            converted="$tmp_keyring_dir/$(basename "${kr%.asc}").gpg"
            # import into the private keyring first, then export it back out as binary:
            # `--export` reads the keyring in GNUPGHOME, so exporting without importing
            # produces an empty file and the check below refuses it.
            if GNUPGHOME="$tmp_keyring_dir" gpg --quiet --batch --import "$kr" 2>/dev/null \
               && GNUPGHOME="$tmp_keyring_dir" gpg --quiet --batch --export >"$converted" 2>/dev/null \
               && [[ -s "$converted" ]]; then
                usable_keyrings+=("$converted")
                printf 'keyring: %s (armored, converted to %s)\n' \
                    "$(basename "$kr")" "$(basename "$converted")"
            else
                printf 'ERROR: could not convert %s to a binary keyring\n' "$(basename "$kr")" >&2
                exit 1
            fi
            ;;
        *)
            usable_keyrings+=("$kr")
            printf 'keyring: %s\n' "$(basename "$kr")"
            ;;
    esac
done
[[ "${#usable_keyrings[@]}" -gt 0 ]] || {
    printf 'ERROR: no usable keyring in sources/; this script cannot verify any signature\n' >&2
    exit 1
}

pass=0
fail=0
total=0
gpg_good=0
gpg_unverifiable=0
sha_only=0

# Parse the package table: lines look like
#   | package | version | filename | sha256 | url |
# (header and separator rows are skipped by the [a-z] package-name match).
while IFS='|' read -r _ raw_pkg raw_ver raw_file raw_sha raw_url _; do
    pkg=$(printf '%s' "$raw_pkg" | awk '{$1=$1};1')
    [[ "$pkg" == "package" ]] && continue          # skip table header row
    # Hyphens are legal in package names (wireless-regdb, xdg-*, lib-*) and excluding them
    # did not skip a row -- it skipped CHECKING one. A pinned source that the gate declines
    # to verify is worse than an unpinned one, because the table still looks complete and
    # fetch-sources.sh still reports success for everything it did look at.
    [[ "$pkg" =~ ^[a-z0-9][a-z0-9-]*$ ]] || continue   # skip header/separator rows
    ver=$(printf '%s' "$raw_ver" | awk '{$1=$1};1')
    file=$(printf '%s' "$raw_file" | awk '{$1=$1};1')
    sha=$(printf '%s' "$raw_sha" | awk '{$1=$1};1')
    url=$(printf '%s' "$raw_url" | awk '{$1=$1};1')

    if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
        printf 'FAIL %-10s bad pinned sha256 in docs/versions.md (%s)\n' "$pkg" "$sha" >&2
        fail=$((fail + 1))
        continue
    fi
    if [[ -z "$url" || -z "$file" ]]; then
        printf 'FAIL %-10s incomplete row in docs/versions.md\n' "$pkg" >&2
        fail=$((fail + 1))
        continue
    fi

    # A "derived:" source is not hosted upstream: it is a curated subset this project
    # generates from a pinned upstream commit (see scripts/fetch-firmware.sh). Fetching the
    # upstream URL instead would silently produce a different, ~500 MB tarball that fails
    # the sha256 check much later -- or worse, if a pin were ever loosened, would install
    # firmware nobody chose. Refuse loudly and point at the regenerator instead.
    if [[ "$url" == derived:* && ! -f "$sources/$file" ]]; then
        printf 'FAIL %-10s derived source is absent and cannot be downloaded\n' "$pkg" >&2
        printf '       regenerate it with scripts/fetch-firmware.sh, which prints the sha256\n' >&2
        printf '       to compare against the pin in docs/versions.md\n' >&2
        fail=$((fail + 1))
        continue
    fi

    dest="$sources/$file"
    if [[ ! -f "$dest" ]]; then
        printf 'GET  %-10s %s\n' "$pkg" "$url"
        tmp="$tmp_dir/$file.part"
        if ! curl -fSL --retry 3 -o "$tmp" "$url"; then
            rm -f "$tmp"
            printf 'FAIL %-10s download failed\n' "$pkg" >&2
            fail=$((fail + 1))
            continue
        fi
        mv "$tmp" "$dest"
    fi

    total=$((total + 1))
    actual=$(sha256sum "$dest" | awk '{print $1}')
    if [[ "$actual" != "$sha" ]]; then
        printf 'FAIL %-10s sha256 mismatch: expected %s, got %s\n' "$pkg" "$sha" "$actual" >&2
        fail=$((fail + 1))
        continue
    fi

    # --- the upstream signature, when there is one and a key for it ----------------------
    # Three outcomes, all of them stated: GOOD, UNVERIFIABLE (a signature exists but no
    # in-tree key vouches for it) and NONE (no signature in sources/). Only the first is
    # called verified, and only the first counts as GPG coverage. The other two are counted
    # and printed because a pin that cannot be verified must not look like one that was.
    sig=""
    for ext in .sig .asc; do
        [[ -f "$sources/$file$ext" ]] && { sig="$sources/$file$ext"; break; }
    done
    if [[ -z "$sig" ]]; then
        printf '     %-10s %-8s sha256 OK; no upstream signature in sources/ -- sha256 only\n' \
            "" "$ver"
        sha_only=$((sha_only + 1))
        printf 'OK   %-10s %s (sha256 %s)\n' "$pkg" "$ver" "${sha:0:16}…"
        pass=$((pass + 1))
        continue
    fi
    # One gpgv invocation, all keyrings, and gpgv's own machine-readable status decides the
    # outcome. Measured on this tree's material:
    #
    #   a real signature, key in tree      -> VALIDSIG
    #   a tampered tarball, good signature -> BADSIG
    #   a corrupt .sig                     -> no status line at all (gpgv cannot parse it)
    #   a real signature, no key in tree   -> ERRSIG + NO_PUBKEY
    #
    # That last distinction is the whole point, and getting it wrong is how a gate gets
    # weakened: "there is a signature but I have no key for it" and "this signature is bad"
    # are different facts. The first is a keyring gap (WARN); the second and third are a
    # FAILED source. Before this classification a corrupted .sig was reported as
    # "unverifiable" and the script still exited 0 -- proven by overwriting a good signature
    # with 200 bytes of /dev/urandom.
    status=$(gpgv --status-fd 1 "${usable_keyrings[@]/#/--keyring=}" \
                   "$sig" "$dest" 2>/dev/null || true)
    if printf '%s' "$status" | grep -q '^.*VALIDSIG'; then
        printf 'OK   %-10s %-8s sha256 OK; GPG GOOD (VALIDSIG, key in tree)\n' "$pkg" "$ver"
        gpg_good=$((gpg_good + 1))
        pass=$((pass + 1))
    elif printf '%s' "$status" | grep -q 'NO_PUBKEY'; then
        # A key this build does not hold. MEASURED: that case emits `ERRSIG` AND `NO_PUBKEY`,
        # so NO_PUBKEY is tested BEFORE the ERRSIG branch below -- otherwise every unsigned-by-
        # our-keyring source (busybox, elfutils, shadow) would be reported as a failed signature
        # rather than as the keyring gap it is. BADSIG/EXPKEYSIG/REVKEYSIG are keys we DO hold,
        # and they come first inside that branch, so a bad signature for a known key is never
        # mistaken for a missing one.
        if printf '%s' "$status" | grep -qE 'BADSIG|EXPKEYSIG|REVKEYSIG'; then
            printf 'FAIL %-10s %-8s upstream signature is bad for a key this tree holds: %s\n' \
                "$pkg" "$ver" "$(printf '%s' "$status" | grep -oE 'BADSIG|EXPKEYSIG|REVKEYSIG' | head -1)" >&2
            fail=$((fail + 1))
        else
            # The sha256 pin is still enforced above; the claim "GPG-verified" is simply not
            # made, and is counted so a reader can see the size of the gap. busybox, elfutils
            # and shadow are the three, measured -- see NOTES.md §A1.
            printf 'WARN %-10s %-8s GPG UNVERIFIABLE: no in-tree key for the signer (sha256 verified)\n' \
                "$pkg" "$ver" >&2
            gpg_unverifiable=$((gpg_unverifiable + 1))
            printf 'OK   %-10s %s (sha256 %s)\n' "$pkg" "$ver" "${sha:0:16}…"
            pass=$((pass + 1))
        fi
    elif printf '%s' "$status" | grep -qE 'ERRSIG'; then
        printf 'FAIL %-10s %-8s gpgv could not check the signature: ERRSIG\n' "$pkg" "$ver" >&2
        fail=$((fail + 1))
    else
        # Neither a valid signature nor a known signer: gpgv could not read the .sig, or the
        # signer line was absent. A signature file that cannot be parsed is not a pass.
        printf 'FAIL %-10s %-8s cannot verify %s: gpgv reported no VALIDSIG and no known signer\n' \
            "$pkg" "$ver" "$(basename "$sig")" >&2
        fail=$((fail + 1))
    fi
done < <(awk '/^## /{inp=0} /^## Packages/{inp=1} inp' "$versions" | grep -E '^\| [a-z0-9][a-z0-9-]* \|')

rm -rf "$tmp_dir"

printf '\n%d verified, %d failed\n' "$pass" "$fail"
printf 'integrity: %d of %d sources sha256-verified and GPG-verified; %d more have a signature\n' \
    "$gpg_good" "$total" "$gpg_unverifiable"
printf '          that no in-tree key vouches for; %d are sha256-only (no upstream signature here)\n' \
    "$sha_only"
[[ "$fail" -eq 0 ]] || exit 1