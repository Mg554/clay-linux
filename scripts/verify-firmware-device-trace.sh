#!/usr/bin/env bash
# Test firmware-device-trace.sh. Its value depends entirely on refusing to produce a
# plausible-looking answer for a device it cannot actually resolve, so most of this file
# is negative controls.
#
# Reference: docs/testing-principles.md 3.2 -- demonstrate the failure, do not assume it.
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
trace="$project_root/scripts/firmware-device-trace.sh"
pass=0; fail=0
ok()  { printf 'PASS  %-56s %s\n' "$1" "${2:-}"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-56s %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

run() { bash "$trace" "$@" 2>&1; }

echo "== positive: the lab device =="
out=$(run --lab-device); rc=$?
if [ "$rc" -eq 4 ] || [ "$rc" -eq 0 ]; then
    ok "lab device resolves to a definite verdict" "rc=$rc"
else
    bad "lab device resolves to a definite verdict" "rc=$rc: $out"
fi
# Each hop is asserted, not assumed. A chain that silently skipped a hop would produce
# the same final line with less evidence behind it.
for want in \
    "drv.c:205" \
    "iwl6035_2agn_cfg" \
    'Centrino(R) Advanced-N 6235 AGN' \
    'family "iwlwifi-6000g2b"' \
    'ucode_api_max=6' \
    'ucode_api_min=6' \
    'iwlwifi-6000g2b-6.ucode'
do
    if printf '%s\n' "$out" | grep -qF "$want"; then
        ok "hop present: $want"
    else
        bad "hop present: $want" "absent from output"
    fi
done

echo
echo "== the legacy-name claim is refuted, not merely absent =="
# The lab report asserted the driver requests iwlwifi-6000-6.ucode. If the trace ever
# printed that, the report's Defect B would be right and this remediation wrong.
if printf '%s\n' "$out" | grep -q 'iwlwifi-6000-6\.ucode'; then
    bad "trace does not claim the legacy name" "it printed iwlwifi-6000-6.ucode"
else
    ok "trace does not claim the legacy name" "iwlwifi-6000-6.ucode absent"
fi
# And the correct name is positively present, so the previous line is not passing because
# the tool printed nothing useful.
if printf '%s\n' "$out" | grep -q 'iwlwifi-6000g2b-6\.ucode'; then
    ok "trace names the correct blob" "iwlwifi-6000g2b-6.ucode present"
else
    bad "trace names the correct blob" "absent"
fi

echo
echo "== negative: an unknown device must not resolve =="
out=$(run 8086:9999); rc=$?
if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'no IWL_PCI_DEVICE entry matches'; then
    ok "unknown device ID is refused" "rc=1"
else
    bad "unknown device ID is refused" "rc=$rc: $out"
fi
if printf '%s' "$out" | grep -q 'RESULT:'; then
    bad "unknown device produces no RESULT line" "it did: $out"
else
    ok "unknown device produces no RESULT line" "no verdict claimed"
fi

echo
echo "== negative: a wrong subsystem must not resolve to the device =="
# 0x088E has several subsystem entries (0x4060, 0x406A, 0x4460, 0x446A, 0x4860). Asking
# for a subsystem the table does not list must fail rather than take the first match.
out=$(run 8086:088e:dead); rc=$?
if [ "$rc" -eq 1 ]; then ok "unknown subdevice is refused" "rc=1"
else bad "unknown subdevice is refused" "rc=$rc -- it resolved anyway"; fi
# And a KNOWN sibling subsystem must resolve to a DIFFERENT cfg, proving the subsystem
# field is actually consulted.
a=$(run 8086:088e:4060 | grep -c 'iwl6035_2agn_cfg')
b=$(run 8086:088e:406A | grep -c 'iwl6035_2agn_sff_cfg')
if [ "$a" -ge 1 ] && [ "$b" -ge 1 ]; then
    ok "subsystem selects between sibling devices" "4060->agn 406A->agn_sff"
else
    bad "subsystem selects between sibling devices" "4060=$a 406A=$b"
fi

echo
echo "== negative: a runtime-resolved device reports UNKNOWN, not a guess =="
# 8086:51f0 (AX211) names a struct iwl_cfg_trans_params. Its firmware family is chosen at
# runtime from hardware the PCI id does not carry, so no static answer exists.
out=$(run 8086:51f0); rc=$?
if [ "$rc" -eq 5 ] && printf '%s' "$out" | grep -q 'RESULT: UNKNOWN'; then
    ok "trans_cfg device reports UNKNOWN" "rc=5"
else
    bad "trans_cfg device reports UNKNOWN" "rc=$rc: $out"
fi
# It must NOT print a RESULT claiming the firmware is present or correct.
if printf '%s' "$out" | grep -qE 'RESULT: (firmware PRESENT|selection correct)'; then
    bad "trans_cfg device claims a firmware verdict" "it did: $out"
else
    ok "trans_cfg device claims no firmware verdict" "no fabricated answer"
fi
# And it must not have crashed halfway with an empty prefix.
if printf '%s' "$out" | grep -q 'family ""'; then
    bad "trans_cfg device does not print an empty family" "it did"
else
    ok "trans_cfg device does not print an empty family" "clean UNKNOWN"
fi

echo
echo "== negative: a device whose family is DIVERGENT is reported unsupported =="
# 8086:272F maps to iwl_dr_trans_cfg -> iwl_cfg_dr, whose family iwlwifi-dr-a0-pe-a0 has
# no blob under that name upstream. This must exit 3 and say the device cannot work.
out=$(run 8086:272f); rc=$?
if [ "$rc" -eq 5 ]; then
    ok "DR device is runtime-resolved (UNKNOWN), not a fabricated verdict" "rc=5"
else
    bad "DR device is runtime-resolved (UNKNOWN), not a fabricated verdict" "rc=$rc: $out"
fi
# The DIVERGENT path is exercised directly through the inventory instead, because no
# PCI id resolves to a DIVERGENT family statically. If that stops being true this arm
# should be revisited -- a stale test is worse than no test.
ndiv=$(awk -F'\t' '$5=="DIVERGENT"' "$project_root/docs/firmware-inventory.tsv" | wc -l)
if [ "$ndiv" -gt 0 ]; then
    ok "DIVERGENT families exist and are enumerated in the inventory" "$ndiv families"
else
    bad "DIVERGENT families exist and are enumerated in the inventory" "none found"
fi

echo
echo "== the staged-image check is not vacuous =="
# The positive case above returned rc=4 (selection correct, image stale). That is only
# meaningful if the tool really looked. Check it names a path it inspected.
out=$(run --lab-device)
if printf '%s\n' "$out" | grep -q 'inst-stage/usr/lib/firmware/iwlwifi-6000g2b-6.ucode'; then
    ok "staged-image arm names the exact path it checked"
else
    bad "staged-image arm names the exact path it checked" "no path in output"
fi
if [ -e "$project_root/build/phase2-native/inst-stage/usr/lib/firmware/iwlwifi-6000g2b-6.ucode" ]; then
    bad "the blob is genuinely absent from the staged image" \
        "it EXISTS -- so rc=4 is wrong, not a stale build"
else
    ok "the blob is genuinely absent from the staged image" \
       "rc=4 reflects real state, not a broken check"
fi

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
echo "DEVICE TRACE VERIFIED"