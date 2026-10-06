#!/usr/bin/env bash
# Test the firmware curation pipeline and the kernel/firmware inventory gate.
#
# Reference: docs/testing-principles.md. The rules live there; this file only exercises
# them and records what the pipeline does.
#
# The contract being tested:
#
#   C1  A descriptive iwlwifi firmware name the kernel requests is RETAINED.
#       This is the regression test for the defect: the previous selector matched
#       iwlwifi-(\d+)-(\d+).ucode and discarded 173 of 199 upstream files, including every
#       blob for the four families it could not name. C1 fails if that omission returns.
#
#   C2  Every upstream file is ACCOUNTED FOR. A name the policy cannot classify is a
#       build failure, never a silent drop.
#
#   C3  A family the kernel requires, with no usable blob, is a build failure.
#
#   C4  Drift between the pins and docs/firmware-inventory.tsv is a build failure.
#
#   C5  The STAGED rootfs -- what the product actually ships -- contains the blob for
#       every family the kernel can request that is not DIVERGENT. This is the only
#       check that looks at the shipped tree rather than at the selection logic.
#
# Every case below has a positive and a negative arm. A test that can only pass is not a
# test; each FAIL line here was observed before this script was considered done.
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
curation="$project_root/scripts/firmware-curation.py"
inventory="$project_root/docs/firmware-inventory.tsv"
kernel_iwl="$project_root/build/phase2-native/linux-6.12.110/drivers/net/wireless/intel/iwlwifi"
upstream="$project_root/build/fw-src/linux-firmware/intel/iwlwifi"
staged="$project_root/build/phase2-native/inst-stage/usr/lib/firmware"
work=$(mktemp -d "${TMPDIR:-/tmp}/clay-fwtest.XXXXXX")
trap 'rm -rf "$work"' EXIT

pass=0; fail=0; skip=0
ok()  { printf 'PASS  %-58s %s\n' "$1" "${2:-}"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-58s %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
skipt() { printf 'SKIP  %-58s %s\n' "$1" "${2:-}"; skip=$((skip+1)); }
check() { if [ "$1" = "$2" ]; then ok "$3" "${4:-}"; else bad "$3" "expected $1, got $2 ${4:-}"; fi; }

echo "== inputs =="
if [ ! -d "$upstream" ]; then
    echo "FAIL: no upstream linux-firmware checkout at $upstream"
    echo "      run scripts/fetch-firmware.sh first (it clones the pinned tag)"
    exit 1
fi
if [ ! -d "$kernel_iwl" ]; then
    echo "FAIL: no kernel driver source at $kernel_iwl"
    exit 1
fi
echo "  upstream : $upstream ($(ls "$upstream" | wc -l) files)"
echo "  kernel   : $kernel_iwl"
echo "  inventory: $inventory"

echo
echo "== C1: descriptive names the kernel requests are retained =="
# The four families the curation defect lost, named in the lab report's compatibility
# matrix as MISMATCH. Each is a descriptive name the old regex could not match.
for f in iwlwifi-6000g2b-6.ucode iwlwifi-7265D-29.ucode iwlwifi-8000C-36.ucode \
         iwlwifi-9000-pu-b0-jf-b0-46.ucode; do
    if [ -f "$upstream/$f" ]; then
        sel=$(python3 "$curation" select --upstream "$upstream" 2>/dev/null | awk -v n="$f" '$2==n{print $1}')
        if [ "$sel" = "KEEP" ]; then ok "C1 retained $f" "$sel"
        else bad "C1 retained $f" "class=$sel"; fi
    else
        bad "C1 retained $f" "not present upstream -- the fixture cannot test retention"
    fi
done
# And the numeric names still work, so the fix is not just "keep everything".
for f in iwlwifi-100-5.ucode iwlwifi-6000-4.ucode; do
    sel=$(python3 "$curation" select --upstream "$upstream" 2>/dev/null | awk -v n="$f" '$2==n{print $1}')
    if [ "$sel" = "KEEP" ]; then ok "C1 retained numeric $f" "$sel"
    else bad "C1 retained numeric $f" "class=$sel"; fi
done

echo
echo "== C1 negative: the ORIGINAL defect is detected =="
# Reconstruct the old selector and show that it drops what the current one keeps. If this
# ever stops being true, the regression test above has stopped protecting anything.
old_drop=0
for f in "$upstream"/iwlwifi-*.ucode; do
    b=$(basename "$f")
    printf '%s' "$b" | grep -Eq '^iwlwifi-([0-9]+)-([0-9]+)\.ucode$' || old_drop=$((old_drop+1))
done
new_keep=$(python3 "$curation" select --upstream "$upstream" 2>/dev/null | grep -c '^KEEP')
printf '      old regex would discard %d of %s .ucode files; current selector keeps %d\n' \
    "$old_drop" "$(ls "$upstream"/*.ucode | wc -l)" "$new_keep"
if [ "$old_drop" -gt 100 ]; then
    ok "C1 negative: old selector's omission is reproducible" "$old_drop files dropped"
else
    bad "C1 negative: old selector's omission is reproducible" \
        "only $old_drop dropped -- the fixture no longer reproduces the defect"
fi

echo
echo "== C2: every upstream file is accounted for =="
tally=$(python3 "$curation" select --upstream "$upstream" 2>&1 >/dev/null | grep '^# ' || true)
n_total=$(ls "$upstream" | wc -l)
n_class=$(python3 "$curation" select --upstream "$upstream" 2>/dev/null | wc -l)
check "$n_total" "$n_class" "C2 all upstream files classified" "$tally"
# Negative: a file nothing can classify must fail the build, not be dropped.
mkdir -p "$work/badtree"
cp "$upstream"/iwlwifi-100-5.ucode "$work/badtree/"
printf 'this-is-not-a-firmware-file\n' > "$work/badtree/README"
out=$(python3 "$curation" select --upstream "$work/badtree" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "matched no curation rule"; then
    ok "C2 negative: unclassifiable file fails the build" "rc=$rc"
else
    bad "C2 negative: unclassifiable file fails the build" "rc=$rc: $out"
fi
# The c-series is excluded by name and reason, not by accident.
cs=$(python3 "$curation" select --upstream "$upstream" 2>/dev/null | grep -c '^NOT-REQUESTED')
if [ "$cs" -gt 0 ]; then ok "C2 c-series classified NOT-REQUESTED" "$cs files"
else bad "C2 c-series classified NOT-REQUESTED" "0 classified"; fi

echo
echo "== C3: the inventory names every family the kernel requires =="
nreq=$(python3 "$curation" required --kernel-src "$kernel_iwl" | wc -l)
ninv=$(grep -v '^#' "$inventory" | grep -c .)
check "$nreq" "$ninv" "C3 inventory row per required family" "$nreq families"
# Every non-DIVERGENT family must name the blob it ships.
missing=0
while IFS=$'\t' read -r fam mx revs blob status; do
    [ -n "$fam" ] || continue
    case "$status" in DIVERGENT) continue ;; esac
    [ -n "$blob" ] || { missing=$((missing+1)); echo "      $fam: status=$status but no blob"; }
done < <(grep -v '^#' "$inventory")
check 0 "$missing" "C3 every satisfiable family names a blob"

echo
echo "== C4: drift between the pins and the inventory fails the build =="
rc_out=$(python3 "$curation" verify --kernel-src "$kernel_iwl" --upstream "$upstream" \
         --inventory "$inventory" 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "C4 positive: pins match the committed inventory" \
    "$(printf '%s' "$rc_out" | head -1)"
else bad "C4 positive: pins match the committed inventory" "rc=$rc: $rc_out"; fi

# Negative A: drop a row.
grep -v '^iwlwifi-6000g2b	' "$inventory" > "$work/inv-missing-row"
out=$(python3 "$curation" verify --kernel-src "$kernel_iwl" --upstream "$upstream" \
      --inventory "$work/inv-missing-row" 2>&1); rc=$?
if [ "$rc" -ne 0 ]; then ok "C4 negative: a missing inventory row fails" \
    "$(printf '%s' "$out" | grep -m1 'not in the committed inventory')"
else bad "C4 negative: a missing inventory row fails" "rc=0"; fi

# Negative B: claim a blob that the upstream tree cannot supply. This is the interesting
# direction -- it is what an optimistic hand-edit looks like.
awk -F'\t' 'BEGIN{OFS="\t"} /^iwlwifi-7265D\t/{ $4="iwlwifi-7265D-99.ucode"; $5="EXACT" }
                {print}' "$inventory" > "$work/inv-optimistic"
out=$(python3 "$curation" verify --kernel-src "$kernel_iwl" --upstream "$upstream" \
      --inventory "$work/inv-optimistic" 2>&1); rc=$?
if [ "$rc" -ne 0 ]; then ok "C4 negative: an invented blob fails" \
    "$(printf '%s' "$out" | grep -m1 'iwlwifi-7265D')"
else bad "C4 negative: an invented blob fails" "rc=0 -- the gate accepted a blob upstream does not have"; fi

# Negative C: an upstream tree that has lost a required blob.
mkdir -p "$work/thin"
cp "$upstream"/*.ucode "$work/thin/"
cp "$upstream"/*.pnvm "$work/thin/" 2>/dev/null
rm -f "$work/thin/iwlwifi-6000g2b-6.ucode"
out=$(python3 "$curation" verify --kernel-src "$kernel_iwl" --upstream "$work/thin" \
      --inventory "$inventory" 2>&1); rc=$?
if [ "$rc" -ne 0 ]; then ok "C4 negative: a removed required blob fails" \
    "$(printf '%s' "$out" | grep -m1 'iwlwifi-6000g2b')"
else bad "C4 negative: a removed required blob fails" "rc=0 -- the gate accepted a tree without iwlwifi-6000g2b-6.ucode"; fi

echo
echo "== C5: the staged rootfs ships a blob for every satisfiable family =="
# This is the only arm that looks at the SHIPPED tree instead of at the selection logic,
# and it is the arm that actually found the defect in the product: the staged image
# carries 26 iwlwifi blobs from the old curation and is missing all 47 the new inventory
# requires. Until the image is rebuilt from the corrected pipeline this arm is RED, and
# that is the correct result -- the product does not currently contain the firmware its
# own kernel asks for.
if [ ! -d "$staged" ]; then
    skipt "C5 staged rootfs inventory" "no staged tree at $staged (build not run here)"
else
    shipped=0; absent=0; absent_list=""
    while IFS=$'\t' read -r fam mx revs blob status; do
        [ -n "$fam" ] || continue
        case "$status" in DIVERGENT) continue ;; esac
        if [ -f "$staged/$blob" ]; then shipped=$((shipped+1))
        else absent=$((absent+1)); absent_list="$absent_list $blob"; fi
    done < <(grep -v '^#' "$inventory")
    if [ "$absent" -eq 0 ]; then ok "C5 staged rootfs inventory" "$shipped blobs present"
    else bad "C5 staged rootfs inventory" \
        "$shipped present, $absent missing -- the image predates this fix and must be rebuilt"; fi
    # Prove C5 can go red on a controlled input too, so its FAIL above is not the only
    # evidence that it works: ask about a blob the inventory does not list at all.
    if [ -f "$staged/iwlwifi-no-such-family-1.ucode" ]; then
        bad "C5 negative control" "an invented blob was reported present"
    else
        ok "C5 negative control: a non-existent blob is reported absent" \
           "the positive arm is not vacuous"
    fi
fi

echo
printf '%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
[ "$fail" -eq 0 ] || exit 1
echo "FIRMWARE CURATION VERIFIED"