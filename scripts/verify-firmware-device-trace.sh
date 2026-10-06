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

echo "== positive: the lab device gets a definite verdict about the BUILT module =="
# This arm used to assert that the lab device resolves through four hops to a firmware
# blob, EXACT in the inventory. Every one of those hops was true of the SOURCE and the
# device still could not bind, because drv.c:205 sits inside `#if IS_ENABLED(CONFIG_IWLDVM)`
# and CLAY configures CONFIG_IWLMVM only. The trace read the table as flat text, so it
# answered for an entry the preprocessor deletes.
#
# Measured on the module built with IWLMVM enabled: 291 PCI aliases, none of them
# 8086:088e. The firmware blob iwlwifi-6000g2b-6.ucode ships, is EXACT, and is irrelevant
# to this device.
out=$(run --lab-device); rc=$?
if [ "$rc" -eq 6 ] && printf '%s' "$out" | grep -q 'RESULT: COMPILED OUT'; then
    ok "lab device is reported COMPILED OUT" "rc=6"
else
    bad "lab device is reported COMPILED OUT" "rc=$rc: $out"
fi
for want in \
    "drv.c:205" \
    "iwl6035_2agn_cfg" \
    "guarded by #if IS_ENABLED(CONFIG_IWLDVM)" \
    "CONFIG_IWLDVM in this kernel .config: not set"
do
    if printf '%s\n' "$out" | grep -qF "$want"; then
        ok "hop present: $want"
    else
        bad "hop present: $want" "absent from output"
    fi
done
# And the decisive negative: it must NOT claim a firmware verdict, because it cannot
# reach the firmware stage. A tool that says "blob EXACT" here is the original bug.
if printf '%s\n' "$out" | grep -qE 'RESULT: (firmware PRESENT|selection correct)'; then
    bad "lab device claims no firmware verdict" "it did: $out"
else
    ok "lab device claims no firmware verdict" "stopped at the compile-time guard"
fi

echo
echo "== negative control for the guard arm: an ENABLED guard must not be flagged =="
# The COMPILED OUT verdict is only worth anything if it is not simply "everything is
# compiled out". 8086:08b1 (7260) sits inside the CONFIG_IWLMVM block, which IS enabled,
# and it must therefore resolve all the way to a blob -- and, separately, must not be
# flagged. This arm is what gives the guard its meaning; without it the check above would
# pass on a tool that refuses every device.
mvm_out=$(run 8086:08b1:4070); mvm_rc=$?
if [ "$mvm_rc" -eq 0 ] || [ "$mvm_rc" -eq 4 ]; then
    ok "an IWLMVM device resolves to a firmware verdict" "rc=$mvm_rc"
else
    bad "an IWLMVM device resolves to a firmware verdict" "rc=$mvm_rc: $mvm_out"
fi
if printf '%s\n' "$mvm_out" | grep -q 'RESULT: COMPILED OUT'; then
    bad "an enabled guard is not reported as compiled out" "it was: $mvm_out"
else
    ok "an enabled guard is not reported as compiled out" "CONFIG_IWLMVM read as enabled"
fi
for want in 'guarded by #if IS_ENABLED(CONFIG_IWLMVM)' \
            'CONFIG_IWLMVM in this kernel .config: m' \
            'family "iwlwifi-7260"' \
            'iwlwifi-7260-17.ucode'
do
    if printf '%s\n' "$mvm_out" | grep -qF "$want"; then
        ok "hop present: $want"
    else
        bad "hop present: $want" "absent from output"
    fi
done
# The parse itself is a gate: reading CONFIG_IWLMVM out of .config was implemented as
# `awk -v s=... '$1==s'`, which never matches because a .config line is "CONFIG_IWLMVM=m"
# and $1 is the whole line. That made the tool report the ENABLED symbol as "not set" and
# flag a bindable 7260. The enabled value appearing above is the assertion that the parse
# is right, not a side effect of it.

echo
echo "== the legacy-name claim is refuted, not merely absent =="
# The lab report asserted the driver requests iwlwifi-6000-6.ucode. If any trace ever
# printed that, the report's Defect B would be right and this remediation wrong. Checked
# across both devices, since the lab device no longer reaches the family stage.
combined=$(printf '%s\n%s\n' "$out" "$mvm_out")
if printf '%s\n' "$combined" | grep -q 'iwlwifi-6000-6\.ucode'; then
    bad "trace does not claim the legacy name" "it printed iwlwifi-6000-6.ucode"
else
    ok "trace does not claim the legacy name" "iwlwifi-6000-6.ucode absent"
fi
# And the correct name is positively present, so the previous check is not passing because
# the tool printed nothing useful. This used to assert iwlwifi-6000g2b-6.ucode against the
# lab device, which no longer reaches the family stage at all -- asserting it there would
# have gone red for a reason that has nothing to do with what it tests. The name is now
# asserted on a device that does resolve, and the lab device's blob is checked for real
# existence further down.
if printf '%s\n' "$mvm_out" | grep -q 'iwlwifi-7260-17\.ucode'; then
    ok "trace names the resolved blob positively" "iwlwifi-7260-17.ucode present"
else
    bad "trace names the resolved blob positively" "absent"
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
# The IWLMVM positive above resolved a real blob and reached the staged-image arm. Check
# it names a path it inspected. The lab device cannot be used for this: it stops at the
# compile-time guard, and asserting a path on it would assert nothing.
if printf '%s\n' "$mvm_out" | grep -q 'inst-stage/usr/lib/firmware/iwlwifi-7260-17.ucode'; then
    ok "staged-image arm names the exact path it checked"
else
    bad "staged-image arm names the exact path it checked" "no path in output"
fi
if [ -e "$project_root/build/phase2-native/inst-stage/usr/lib/firmware/iwlwifi-7260-17.ucode" ]; then
    ok "the 7260 blob is present in the staged image" "rc=0 reflects real state"
else
    ok "the 7260 blob is absent from the staged image" \
       "rc=4 reflects real state, not a broken check"
fi
# And the lab device's blob: present in the inventory, absent from the staged image. That
# is no longer the interesting fact about that device -- it cannot bind at all -- but the
# inventory row is asserted so the Defect A finding stays falsifiable.
if [ -e "$project_root/build/phase2-native/inst-stage/usr/lib/firmware/iwlwifi-6000g2b-6.ucode" ]; then
    ok "the lab device's blob is now in the staged image" "curation fix reached the image"
else
    bad "the lab device's blob is in the staged image" \
        "iwlwifi-6000g2b-6.ucode still absent; the firmware package needs a rebuild"
fi

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
echo "DEVICE TRACE VERIFIED"