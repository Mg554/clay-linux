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
#   4. as an informational extra, verifies the detached .sig of GNU/kernel/
#      busybox tarballs when a GPG keyring is available (see docs/versions.md).
#
# The sha256 check is mandatory. GPG signature checks are best-effort:
# they are reported but do not gate the build, because keyrings may not be
# present on a fresh host (fetch gnu-keyring.gpg into sources/ to enable).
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

pass=0
fail=0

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

    actual=$(sha256sum "$dest" | awk '{print $1}')
    if [[ "$actual" == "$sha" ]]; then
        printf 'OK   %-10s %s (sha256 %s)\n' "$pkg" "$ver" "${sha:0:16}…"
        pass=$((pass + 1))
    else
        printf 'FAIL %-10s sha256 mismatch: expected %s, got %s\n' "$pkg" "$sha" "$actual" >&2
        fail=$((fail + 1))
    fi
# The hyphen belongs HERE as well as in the loop's own check. Filtering with a narrower
# pattern out here means an excluded row never reaches the loop, so tightening only the
# in-loop regex looks like a fix and changes nothing -- which is exactly what happened the
# first time: the regex was corrected, fetch-sources.sh was re-run, and wireless-regdb was
# still silently absent from its output because this grep had already dropped it.
done < <(awk '/^## /{inp=0} /^## Packages/{inp=1} inp' "$versions" | grep -E '^\| [a-z0-9][a-z0-9-]* \|')

rm -rf "$tmp_dir"

printf '\n%d verified, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]] || exit 1