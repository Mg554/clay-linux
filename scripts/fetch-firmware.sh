#!/usr/bin/env bash
# Regenerate the curated wireless firmware subset from upstream linux-firmware.
#
# WHY THIS EXISTS
#
#   linux-firmware is ~500 MB compressed and ~2 GB installed. Shipping all of it would be
#   larger than CLAY's entire package set, and most of it is for hardware no CLAY user owns.
#   So the firmware package carries a SUBSET, selected per driver family, and this script is
#   what makes that subset reproducible rather than an opaque blob in sources/.
#
#   The pin in docs/versions.md is the sha256 of the tarball this script produces. It is NOT
#   an upstream checksum, because there is no upstream artifact -- the selection is ours. The
#   upstream provenance is the COMMIT below, which is the real trust anchor: it is a
#   first-party kernel.org tag and git verifies it cryptographically.
#
# CURATION RULES, and why each is not just "whatever fit"
#
#   1. iwlwifi keeps only the NEWEST API revision per device family.
#      Upstream ships 190 .ucode files across 17 families -- every historical revision of
#      every chip. The driver loads the highest revision it supports and never falls back to
#      older ones, so the rest is dead weight: 286 MB -> 12 MB, verified by file count.
#
#   2. Intel blobs are FLATTENED to the top of /lib/firmware.
#      Upstream moved them to intel/iwlwifi/, but the kernel requests "iwlwifi-100-5.ucode"
#      with no directory prefix. Installed at upstream's path the loader never finds them and
#      every Intel card reports a firmware failure -- which is indistinguishable from a
#      missing driver, the exact ambiguity this subset exists to avoid.
#
#   3. mediatek/, ath10k/, ath11k/, rtw88/, rtw89/ keep upstream's layout.
#      Those drivers DO request a directory prefix, read out of the driver sources rather
#      than assumed. Flattening them would break them.
#
#   4. LICENSES/ ships with the blobs.
#      linux-firmware is licensed per-directory. Redistributing a subset without the licence
#      text is not redistributing it properly.
#
# USAGE
#
#   scripts/fetch-firmware.sh            regenerate and compare against the pin
#   scripts/fetch-firmware.sh --list     print the curated paths and sizes, change nothing
#
# If the sha256 this prints differs from docs/versions.md, the pin is what the build verifies
# and the pin is what should be corrected -- deliberately, by a human, after looking at why.

set -euo pipefail

UPSTREAM_URL=https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git
UPSTREAM_TAG=20260916
# The commit the tag points at. Git verified this when we cloned; it is the trust anchor.
UPSTREAM_COMMIT=ab23307cfe7f9366c819025ca3e4778299bc2db2

project_root=$(cd "$(dirname "$0")/.." && pwd)
sources="$project_root/sources"
work="$project_root/build/fw-src"
clone="$work/linux-firmware"
subset="$work/subset"
out="$sources/linux-firmware-${UPSTREAM_TAG}-subset.tar.xz"

# Sparse patterns. Non-cone, because iwlwifi is selected by prefix not by directory.
SPARSE=(
    '/intel/iwlwifi/*'   # flattened at package time -- see rule 2 above
    '/mediatek/*'
    '/ath10k/*'
    '/ath11k/*'
    '/rtw88/*'
    '/rtw89/*'
    '/LICENSES/*'
)

list_only=0
[[ "${1:-}" == "--list" ]] && list_only=1

# --- fetch -------------------------------------------------------------------------
# A blobless partial clone. Without --filter=blob:none git would pull every blob in the
# repository (~2 GB) only to delete 95% of them; with it, only the selected blobs arrive.
if [[ ! -d "$clone/.git" ]]; then
    mkdir -p "$work"
    echo "cloning $UPSTREAM_TAG (blobless, depth 1) -- this fetches trees only"
    git clone --filter=blob:none --no-checkout --depth 1 \
        --branch "$UPSTREAM_TAG" "$UPSTREAM_URL" linux-firmware
fi

# --- verify the tag really is the commit we pinned ------------------------------------
# A tag can be moved. Git will not notice that we pinned a different commit than the one we
# intended unless we check, and "the tag moved" is exactly the kind of event that should stop
# a build rather than pass one.
actual=$(git -C "$clone" rev-parse HEAD)
if [[ "$actual" != "$UPSTREAM_COMMIT" ]]; then
    echo "FAIL upstream tag $UPSTREAM_TAG is now $actual" >&2
    echo "     this script pins $UPSTREAM_COMMIT" >&2
    echo "     a moved tag is a supply-chain event: review the diff, then update both" >&2
    exit 1
fi

echo "upstream $UPSTREAM_TAG = $actual (verified)"

# --- select --------------------------------------------------------------------------
git -C "$clone" sparse-checkout init --no-cone 2>/dev/null || true
git -C "$clone" sparse-checkout set --no-cone "${SPARSE[@]}" 2>/dev/null || true
git -C "$clone" checkout -f HEAD >/dev/null

# --- apply the curation rules ----------------------------------------------------------
rm -rf "$subset"
# usr/lib/firmware, NOT lib/firmware: on the image /lib is a symlink to usr/lib and no
# package may own a ./lib/... path, because tar would replace that symlink with a real
# directory and remove a path the loader uses.
mkdir -p "$subset/usr/lib/firmware"
(
    cd "$subset/usr/lib/firmware"
    for g in mediatek ath10k ath11k rtw88 rtw89 LICENSES; do
        cp -a "$clone/$g" .
    done
    # Rule 1: newest .ucode revision per device family, all .pnvm, nothing else.
    python3 - "$clone/intel/iwlwifi" <<'PY'
import collections, os, re, shutil, sys
src = sys.argv[1]
fam = collections.defaultdict(list)
pnvm = []
for f in os.listdir(src):
    m = re.match(r"iwlwifi-(\d+)-(\d+)\.ucode$", f)
    if m:
        fam[m.group(1)].append((int(m.group(2)), f))
    elif f.endswith(".pnvm"):
        # Every .pnvm is kept. These were once folded into the same bucket keyed on 0, and
        # max() over (0, name) tuples then returned the lexicographically LARGEST name --
        # silently keeping one of the nine and dropping the rest. .pnvm files are per-module
        # data, not revisions of each other, so there is no "newest" to pick.
        pnvm.append(f)
kept = {max(v)[1] for v in fam.values()} | set(pnvm)
for f in sorted(kept):
    shutil.copy2(os.path.join(src, f), f)
print(f"    iwlwifi: {len(os.listdir(src))} upstream files -> {len(kept)} kept")
PY
)

total=$(du -sh "$subset/usr/lib/firmware" | cut -f1)
echo "curated payload: $total installed"

if (( list_only )); then
    (cd "$subset/usr/lib/firmware" && du -sh * | sort -k2)
    exit 0
fi

# --- pack reproducibly -------------------------------------------------------------------
# --sort/--mtime/--owner make the sha256 stable, so the pin in docs/versions.md verifies on
# someone else's machine instead of only on the one that happened to build it first.
tar --sort=name --mtime='UTC 2026-09-16' --owner=0 --group=0 --numeric-owner \
    -cJf "$out" -C "$subset" usr/

sha=$(sha256sum "$out" | cut -d' ' -f1)
echo
echo "wrote  sources/linux-firmware-${UPSTREAM_TAG}-subset.tar.xz  ($(du -h "$out" | cut -f1))"
echo "sha256 $sha"
echo
pinned=$(grep -oE "linux-firmware-${UPSTREAM_TAG}-subset\.tar\.xz \| [0-9a-f]{64}" \
    "$project_root/docs/versions.md" | grep -oE '[0-9a-f]{64}' | head -1 || true)
if [[ -n "$pinned" ]]; then
    if [[ "$sha" == "$pinned" ]]; then
        echo "MATCHES the pin in docs/versions.md"
    else
        echo "DIFFERS from the pin in docs/versions.md:" >&2
        echo "  pinned $pinned" >&2
        echo "  built $sha" >&2
        echo "  the build will fail on this until the pin is deliberately updated" >&2
        exit 1
    fi
else
    echo "no pin found for this file in docs/versions.md -- add the sha256 above as a row"
fi