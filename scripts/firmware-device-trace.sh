#!/usr/bin/env bash
# Resolve a PCI device ID through CLAY's pinned iwlwifi source to the firmware blob the
# driver will request, and check that blob against what the payload ships.
#
# Why this exists as a separate tool from firmware-curation.py: that tool answers
# "which families does the kernel want" for the WHOLE matrix. This one answers "what
# happens to THIS device", which is a different question and the one an operator or a
# hardware lab actually has. The lab report's Defect B section chained
#
#     8086:088e / 8086:4060
#       -> drv.c:205  IWL_PCI_DEVICE(0x088E, 0x4060, iwl6035_2agn_cfg)
#       -> cfg/6000.c  .name = "Intel(R) Centrino(R) Advanced-N 6235 AGN"
#       -> "the driver REQUESTS iwlwifi-6000-6.ucode"
#
# and that last step was wrong. iwl6035_2agn_cfg names IWL_DEVICE_6035, whose
# .fw_name_pre is IWL6030_FW_PRE = "iwlwifi-6000g2b" -- not IWL6000_FW_PRE. A chain
# asserted in prose is not evidence, so this walks the source and prints every hop.
#
# Usage:
#   scripts/firmware-device-trace.sh <vendor:device>[:<subdevice>]
#   scripts/firmware-device-trace.sh --lab-device
#
# Only the SUBSYSTEM DEVICE is matched, never the subsystem vendor. IWL_PCI_DEVICE expands
# to
#     .vendor = PCI_VENDOR_ID_INTEL, .device = (dev),
#     .subvendor = PCI_ANY_ID,       .subdevice = (subdev),
# so the table carries no subvendor to match against. Accepting one and comparing it
# would be inventing a constraint the driver does not have: 8086:088e:8086:4060 would
# fail to resolve on the subvendor field and the tool would report "unknown device" for
# the device it was written to trace. The subsystem pair the caller has (8086:4060) is
# checked against .subdevice alone, and the driver-side .subvendor is printed so the
# fact it is PCI_ANY_ID is visible rather than assumed.
#
# Reference: docs/testing-principles.md 1 (assert the contract), 4 (classify honestly).
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
iwl="$project_root/build/phase2-native/linux-6.12.110/drivers/net/wireless/intel/iwlwifi"
inv="$project_root/docs/firmware-inventory.tsv"
staged="$project_root/build/phase2-native/inst-stage/usr/lib/firmware"

[ -d "$iwl" ] || { echo "FAIL: no kernel source at $iwl" >&2; exit 1; }

if [ "${1:-}" = "--lab-device" ]; then
    # The device in docs/hardware-validation-lab-report.md 1: 8086:088e, subsystem
    # 8086:4060. The subsystem VENDOR is dropped here on purpose -- see the header.
    id="8086:088e:4060"
    echo "# lab device from the hardware lab report (subsystem vendor 8086 not matched;"
    echo "#  IWL_PCI_DEVICE sets .subvendor = PCI_ANY_ID)"
else
    id="${1:-}"
fi
[ -n "$id" ] || { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

IFS=: read -r ven dev sub_dev <<< "$id"

say() { printf '%s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

say "device: $id"

# --- hop 1: the PCI id table ------------------------------------------------------------
# Matched on vendor and device, with the subsystem pair when one was given. The table is
# IWL_PCI_DEVICE(dev, subdev, cfg), whose first two fields are .vendor = PCI_VENDOR_ID_INTEL
# and .device = (dev) -- so the SUBSYSTEM id is the second argument and is compared here
# against a literal, never against PCI_ANY_ID by accident.
row=$(python3 - "$iwl" "$dev" "${sub_dev:-}" <<'PY'
import re, sys
iwl, dev, sdev = sys.argv[1], sys.argv[2], (sys.argv[3] or "")
src = open(iwl + "/pcie/drv.c", encoding="utf-8").read()
pat = re.compile(r"\{\s*IWL_PCI_DEVICE\(\s*(0x[0-9A-Fa-f]+)\s*,\s*(0x[0-9A-Fa-f]+|PCI_ANY_ID)\s*,\s*(\w+)\s*\)\s*\}")
best = None
for m in pat.finditer(src):
    d, s, cfg = m.group(1), m.group(2), m.group(3)
    if int(d, 16) != int(dev, 16):
        continue
    # A subsystem device given by the caller must match the table exactly; PCI_ANY_ID
    # matches anything. Without this, asking about a subdevice the table does not list
    # would resolve to a device that does not exist, which is the shape of a plausible
    # wrong answer -- and `best =` takes the LAST match, so a loose match would silently
    # win over an exact one.
    if sdev and s != "PCI_ANY_ID" and int(s, 16) != int(sdev, 16):
        continue
    best = (m.start(), d, s, cfg)
if best:
    line = src[:best[0]].count("\n") + 1
    print("%d\t%s\t%s\t%s" % (line, best[1], best[2], best[3]))
PY
) || die "could not read the PCI id table"
[ -n "$row" ] || die "no IWL_PCI_DEVICE entry matches device $dev${sub_dev:+ subdevice $sub_dev}"
IFS=$'\t' read -r line dhex shex cfg <<< "$row"
say "  1. drv.c:$line  IWL_PCI_DEVICE($dhex, $shex, $cfg)"
say "     .vendor = PCI_VENDOR_ID_INTEL ($ven), .subvendor = PCI_ANY_ID"

# --- honest UNKNOWN for the runtime-resolved devices -------------------------------------
# 69 of the entries name a `struct iwl_cfg_trans_params`, not an `struct iwl_cfg`. Those
# are the AX210-and-later families (BZ/GL/SC/DR/BR/MA/SO), where the transport is chosen
# from the PCI id and the `iwl_cfg` that carries the firmware family is selected later at
# runtime by matching mac_type / rf_type / mac_step / rf_id / cdb / jacket against
# `iwl_dev_info_table[]` (pcie/drv.c:565). None of those are knowable from a PCI id alone.
#
# The honest answer is UNKNOWN, not a guess from the family stem and not a crash with an
# empty prefix. An earlier version of this tool printed "family """ and then died on a
# missing inventory row, which reads as a broken device rather than an unanswerable
# question.
if [ -z "${cfg##*trans_cfg}" ]; then
    say "  2. $cfg is a struct iwl_cfg_trans_params, not an struct iwl_cfg"
    say "     RESULT: UNKNOWN."
    say "     This device selects its transport from the PCI id and its iwl_cfg at runtime,"
    say "     by matching mac_type/rf_type/mac_step/rf_id/cdb/jacket against"
    say "     iwl_dev_info_table[] (pcie/drv.c:565). The firmware family is therefore not"
    say "     derivable from a PCI id, and this tool will not guess one."
    say "     The family-level answer for these chips is in the inventory: every family"
    say "     the driver declares is listed, with its status."
    exit 5
fi

# --- hop 2: the cfg, and the family + api bounds it implies -------------------------------
fam=$(python3 - "$iwl" "$cfg" <<'PY'
import re, sys
iwl, cfg = sys.argv[1], sys.argv[2]
import os
for fn in sorted(os.listdir(iwl + "/cfg")):
    if not fn.endswith(".c"):
        continue
    raw = open(iwl + "/cfg/" + fn, encoding="utf-8").read()
    lines, buf = [], ""
    for l in raw.splitlines():
        if l.endswith("\\"):
            buf += l[:-1]; continue
        lines.append(buf + l); buf = ""
    nums = {m.group(1): int(m.group(2))
            for m in re.finditer(r"^#define\s+(\w+)\s+(\d+)\s*$", "\n".join(lines), re.M)}
    pres = {m.group(1).removesuffix("_FW_PRE"): m.group(2)
            for m in re.finditer(r'^#define\s+(\w+)_FW_PRE\s+"([^"]+)"', "\n".join(lines), re.M)}
    devs = {}
    for text in lines:
        mm = re.match(r"#define\s+(IWL_DEVICE_[A-Z0-9_]+)\b(.*)$", text)
        if not mm: continue
        b = mm.group(2)
        pre = hi = lo = None
        for f in re.finditer(r"\.fw_name_pre\s*=\s*(\w+)", b):
            pre = pres.get(f.group(1).removesuffix("_FW_PRE"))
        for f in re.finditer(r"\.ucode_api_max\s*=\s*(\w+)", b):
            hi = nums.get(f.group(1))
        for f in re.finditer(r"\.ucode_api_min\s*=\s*(\w+)", b):
            lo = nums.get(f.group(1))
        if pre is None or hi is None or lo is None:
            for inner in re.findall(r"\b(IWL_DEVICE_[A-Z0-9_]+)\b", b):
                d = devs.get(inner)
                if d:
                    pre = pre or d[0]; hi = d[1] if hi is None else hi; lo = d[2] if lo is None else lo
        devs[mm.group(1)] = (pre, hi, lo)
    src = "\n".join(lines)
    for m in re.finditer(r"const struct iwl_cfg\s+%s\s*=\s*\{" % re.escape(cfg), src):
        i = m.end(); depth = 1
        while i < len(src) and depth:
            depth += (src[i] == "{") - (src[i] == "}")
            i += 1
        body = src[m.end():i]
        nm = re.search(r'\.name\s*=\s*"([^"]+)"', body)
        pre = None
        pf = re.search(r"\.fw_name_pre\s*=\s*(\w+)", body)
        if pf: pre = pres.get(pf.group(1).removesuffix("_FW_PRE"))
        macros = re.findall(r"\b(IWL_DEVICE_[A-Z0-9_]+)\b", body)
        hi = lo = None
        for k in macros:
            d = devs.get(k)
            if d:
                pre = pre or d[0]
                if d[1] is not None: hi = d[1] if hi is None else max(hi, d[1])
                if d[2] is not None: lo = d[2] if lo is None else min(lo, d[2])
        stem = None
        mf = re.search(r'\.fw_name_mac\s*=\s*"([^"]+)"', body)
        if mf: stem = "iwlwifi-%s-" % mf.group(1)
        if pre is None and stem is None:
            continue
        print("%s\t%s\t%s\t%s\t%s" % (fn, nm.group(1) if nm else "?", pre or "-", hi if hi is not None else "-", lo if lo is not None else "-"))
        if stem: print("MAC\t%s" % stem)
        break
PY
)
macstem=$(printf '%s\n' "$fam" | awk -F'\t' '$1=="MAC"{print $2}')
fam=$(printf '%s\n' "$fam" | grep -v '^MAC' | head -1)
IFS=$'\t' read -r cfgfile name pre hi lo <<< "$fam"
say "  2. cfg/$cfgfile  $cfg"
say "     .name = \"$name\""

# --- hop 3: the name the driver will construct -------------------------------------------
if [ "$pre" != "-" ]; then
    stem=$pre
    say "  3. family \"$stem\"  ucode_api_max=$hi ucode_api_min=$lo"
    note="fixed .fw_name_pre"
elif [ -n "$macstem" ]; then
    stem=$macstem
    say "  3. family composed at runtime from .fw_name_mac=\"$macstem\""
    say "     iwl_drv_get_fwname_pre() (iwl-drv.c:170) builds \"iwlwifi-%s-%c0-%s%s-%c0\" from"
    say "     mac_step / RF type / CDB / rf_step, so the exact name depends on hardware"
    say "     this source cannot know. Listing every name the driver enumerates for \"$macstem\":"
    for p in $(grep '^iwlwifi-' "$inv" | cut -f1 | grep -- "^$macstem" || true); do
        say "       $p"
    done
    note="runtime-composed"
    hi=$(grep -P "^$macstem" "$inv" 2>/dev/null | head -1 | cut -f2)
    lo=$(grep -P "^$macstem" "$inv" 2>/dev/null | head -1 | cut -f3)
else
    die "$cfg resolves to neither a firmware family nor a MAC stem"
fi

# --- hop 4: what the inventory says, and whether the payload has it ----------------------
say "  4. requested name: ${stem}-<api>.ucode for api in [$lo, $hi]  ($note)"
row=$(grep -P "^\Q$stem\E\t" "$inv" | head -1 || true)
[ -n "$row" ] || die "no inventory row for $stem"
IFS=$'\t' read -r fam2 mx revs blob status <<< "$row"
say "     inventory: api_max=$mx upstream=[$revs] shipped=${blob} status=${status}"

case "$status" in
    DIVERGENT)
        say "RESULT: this device CANNOT load firmware from this payload."
        say "        No blob exists upstream under the name this kernel requests."
        say "        Wi-Fi on this device is unsupported by this kernel/firmware pin pair."
        exit 3 ;;
    TOO-OLD|FALLBACK-UNPROVEN)
        die "inventory status $status for $stem -- a real defect, not a device verdict" ;;
esac

say "     driver would request ${stem}-${mx}.ucode first"
[ "$blob" = "${stem}-${mx}.ucode" ] \
    && say "     payload ships exactly that: ${blob}" \
    || say "     payload ships ${blob} -- below api_max but >= api_min ($lo),"
say "     so iwl_request_firmware()'s retry path accepts it."

if [ -d "$staged" ]; then
    if [ -f "$staged/$blob" ]; then
        say "RESULT: firmware PRESENT in the staged image ($staged/$blob)"
        exit 0
    fi
    say "RESULT: firmware ABSENT from the staged image ($staged/$blob)"
    say "        The selection is correct; the image predates it and must be rebuilt."
    exit 4
fi
say "RESULT: selection correct; no staged image to check at $staged (UNKNOWN for the product)"
exit 0