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
#   1. iwlwifi keeps only the NEWEST API revision per device family, and the family is
#      named by the DRIVER, not by a pattern invented here.
#      Upstream carries 199 files: every historical revision of every chip, plus the .pnvm
#      module data. scripts/firmware-curation.py does the selection, derives the family
#      list from the pinned kernel's own MODULE_FIRMWARE() declarations, and refuses to
#      classify any file it does not recognise.
#
#      THIS RULE REPLACED A REGEX THAT WAS SILENTLY DROPPING 173 OF 199 FILES. The old
#      selector was
#          re.match(r"iwlwifi-(\d+)-(\d+)\.ucode$", f)
#      whose family component is digits-only, so every descriptively named family
#      (6000g2a, 6000g2b, 7265D, 8000C, 9000-pu-b0-jf-b0, so-a0-jf-b0, Qu-b0-hr-b0, ...)
#      matched nothing and was discarded without a word. The script printed
#      "199 upstream files -> 26 kept" and exited 0. Among the discarded files were
#      iwlwifi-6000g2b-6.ucode -- the exact blob the project's own hardware lab needs.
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
# THE INVENTORY GATE
#
# docs/firmware-inventory.tsv is the reviewed contract between the two pins: one row per
# firmware family the kernel can request, the blob that must be shipped for it, and why.
# This script re-derives it and refuses to build on drift. A new family, a renamed family
# or a changed revision therefore stops the build instead of silently altering the payload.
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
curation="$project_root/scripts/firmware-curation.py"
inventory="$project_root/docs/firmware-inventory.tsv"

# Where the pinned kernel source lives. The firmware inventory is derived from the DRIVER,
# not from a list maintained here, so it needs the kernel tree to read.
kernel_iwl="$project_root/build/phase2-native/linux-6.12.110/drivers/net/wireless/intel/iwlwifi"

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
    # Rule 1, and the gate that makes it unable to fail silently.
    #
    # firmware-curation.py selects newest-per-family from the DRIVER's own family list and
    # exits non-zero on any file it cannot classify. `select` also PRINTS the class of every
    # upstream file, so the tally below is computed from that output rather than asserted.
    sel_list=$(mktemp)
    python3 "$curation" select --upstream "$clone/intel/iwlwifi" > "$sel_list" \
        || { echo "FAIL: firmware curation could not classify the upstream tree" >&2; exit 1; }
    awk '$1 == "KEEP" || $1 == "PNVM" { print $2 }' "$sel_list" \
        | while read -r f; do cp -p "$clone/intel/iwlwifi/$f" .; done
    n_up=$(wc -l < "$sel_list")
    n_keep=$(grep -c '^KEEP' "$sel_list" || true)
    n_pnvm=$(grep -c '^PNVM' "$sel_list" || true)
    n_sup=$(grep -c '^SUPERSEDED' "$sel_list" || true)
    n_nr=$(grep -c '^NOT-REQUESTED' "$sel_list" || true)
    # Count files, not entries: the same directory also holds the mediatek/ath10k/ath11k/
    # rtw88/rtw89/LICENSES trees copied just above, and `ls | wc -l` counts those six
    # directories too.
    n_here=$(find . -maxdepth 1 -type f | wc -l)
    rm -f "$sel_list"
    echo "    iwlwifi: $n_up upstream files -> $n_keep newest revision + $n_pnvm .pnvm kept"
    echo "             ($n_sup superseded revisions, $n_nr c-series names this kernel"
    echo "              cannot request -- all accounted for, none silently dropped)"
    [ "$n_here" -eq $(( n_keep + n_pnvm )) ] || {
        echo "FAIL: selected $(( n_keep + n_pnvm )) iwlwifi files but copied $n_here" >&2
        exit 1
    }
)

total=$(du -sh "$subset/usr/lib/firmware" | cut -f1)
echo "curated payload: $total installed"

# --- the inventory gate -----------------------------------------------------------------
# Run AFTER selection so the check is against what was actually built, and against the
# pinned kernel source. Without a kernel tree the check cannot be done, and it must not be
# quietly skipped: an inventory that cannot be verified is exactly the artefact the
# curation defect produced. So it fails, naming what is missing.
if [ ! -d "$kernel_iwl" ]; then
    echo "FAIL: no kernel driver source at $kernel_iwl" >&2
    echo "     The firmware inventory is derived from the driver's own MODULE_FIRMWARE()" >&2
    echo "     declarations, so it cannot be verified without it. Build the kernel tree" >&2
    echo "     (scripts/chroot-build-kernel.sh) or re-run from an existing build." >&2
    exit 1
fi
echo "== firmware inventory gate =="
python3 "$curation" verify \
    --kernel-src "$kernel_iwl" \
    --upstream "$clone/intel/iwlwifi" \
    --inventory "$inventory" \
    || { echo "FAIL: the curated payload does not match $inventory" >&2; exit 1; }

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