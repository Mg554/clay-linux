#!/usr/bin/env bash
# Establish WHERE PCI alias metadata is lost, and check a module tree against what the
# driver sources declare.
#
# The reported defect: iwlwifi.ko, rtw88_pci.ko and rtw89_pci.ko carry zero PCI aliases
# while ath10k_pci.ko carries 9.
#
# ROOT CAUSE, and it is not what the report assumed for all three modules.
#
#   iwlwifi.ko     REAL DEFECT. scripts/chroot-build-kernel.sh passed
#                  `--module IWL_MVM`; the Kconfig symbol is IWLMVM
#                  (drivers/net/wireless/intel/iwlwifi/Kconfig:74). scripts/config wrote
#                  CONFIG_IWL_MVM=m, olddefconfig discarded it because no Kconfig claims
#                  that name, and the build succeeded. With neither CONFIG_IWLDVM nor
#                  CONFIG_IWLMVM set, every device block in pcie/drv.c is inside
#                  `#if IS_ENABLED(...)`, so iwl_hw_card_ids[] contains only its `{0}`
#                  terminator. modpost is then CORRECT to emit no aliases: there is
#                  nothing to alias. Measured on the shipped tree:
#
#                      cfg/*.o built              0
#                      mvm/*.o built              0
#                      iwl_hw_card_ids[]          40 bytes = 1 entry (the terminator)
#                      .config                    "# WARNING: iwlwifi is useless without
#                                                    IWLDVM or IWLMVM"  <- the kernel
#                                                    says this in the config file
#
#   rtw88_pci.ko   NOT A DEFECT. rtw88's parent module has no id table by design; the
#   rtw89_pci.ko   table lives in the per-chip files (rtw8821ce.c, rtw8852be.c, ...),
#                  each of which registers its own pci_driver with module_pci_driver().
#                  Those modules DO carry aliases. Calling the parent defective reports a
#                  Makefile structure as a bug.
#
# SCOPE. This is not the module-loader defect, which is closed as PASS. rc.boot
# explicitly modprobes every driver, and the PCI core matches already-enumerated devices
# against a driver that registers later, so a device present at boot binds. What a missing
# alias prevents is the PCI core calling request_module() for a device that appears
# LATER -- hotplug, resume, a radio enabled after the modprobe loop. Module load and
# modalias-driven binding are different paths and are reported separately.
#
# Reference: docs/testing-principles.md 3.2 (demonstrate the failure), 4 (classify
# honestly), 5 (simulated vs physical).
#
# Usage: bash scripts/verify-pci-aliases.sh [--module-tree DIR]
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
ksrc="$project_root/build/phase2-native/linux-6.12.110"
modroot="$project_root/build/phase2-native/modroot"
tree=""
while [ $# -gt 0 ]; do
    case "$1" in
        --module-tree) tree=${2:-}; shift 2 ;;
        *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
done
[ -n "$tree" ] || tree=$(ls -d "$modroot"/lib/modules/*/ 2>/dev/null | head -1)
tree=${tree%/}

pass=0; fail=0; skip=0
ok()   { printf 'PASS  %-56s %s\n' "$1" "${2:-}"; pass=$((pass+1)); }
bad()  { printf 'FAIL  %-56s %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
skipt(){ printf 'SKIP  %-56s %s\n' "$1" "${2:-}"; skip=$((skip+1)); }
say()  { printf '%s\n' "$*"; }
die()  { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

aliases_of() { modinfo -F alias "$1" 2>/dev/null | grep -c '^pci:'; }
table_bytes() {
    readelf -sW "$1" 2>/dev/null \
        | awk '/__mod_pci__.*_device_table/{print $3; exit}'
}

echo "== inputs =="
[ -d "$ksrc" ] || die "no kernel source at $ksrc"
say "  kernel source : $ksrc"
say "  module tree   : ${tree:-<none>}"

echo
echo "== A. positive control: alias reading works at all =="
# Without this, "0 aliases" is indistinguishable from "modinfo cannot read aliases" --
# testing-principles 4.1, the trap this project has already paid for once. Established
# here rather than inherited from the previous report.
ctrl=0
if [ -n "$tree" ] && [ -d "$tree" ]; then
    for c in ath10k_pci ath11k_pci mt7921e; do
        f=$(find "$tree" -name "$c.ko" | head -1)
        [ -n "$f" ] || continue
        n=$(aliases_of "$f")
        if [ "$n" -gt 0 ]; then ok "positive control: $c.ko reports $n aliases" ""; ctrl=1
        fi
    done
fi
[ "$ctrl" -eq 1 ] || bad "positive control: some module reports aliases" \
    "none did -- every zero below would be uninterpretable"

# The negative direction of the same control: a module with no PCI driver must report
# zero. If it reported >0, the counting is picking up something else entirely.
nc=$(find "$tree" -name 'xt_state.ko' -o -name 'br_netfilter.ko' 2>/dev/null | head -1)
if [ -n "$nc" ]; then
    n=$(aliases_of "$nc")
    if [ "$n" -eq 0 ]; then ok "negative control: a non-PCI module reports 0 aliases" "$(basename "$nc")"
    else bad "negative control: a non-PCI module reports 0 aliases" "$(basename "$nc")=$n"; fi
else
    skipt "negative control: a non-PCI module reports 0 aliases" "no such module in the tree"
fi

echo
echo "== B. rtw88_pci / rtw89_pci: no defect, and the exemption is asserted =="
# Reading the Makefile and the per-chip sources before calling this a bug.
for pair in "rtw88:rtw8821ce" "rtw88:rtw8822be" "rtw88:rtw8723de" "rtw88:rtw8822ce" \
            "rtw89:rtw8852be" "rtw89:rtw8922ae" "rtw89:rtw8852ce"; do
    d=${pair%%:*}; chip=${pair##*:}
    src=$(find "$ksrc/drivers/net/wireless/realtek/$d" -name "$chip.c" 2>/dev/null | head -1)
    [ -n "$src" ] || { skipt "$chip declares a PCI id table" "no source"; continue; }
    if grep -q 'MODULE_DEVICE_TABLE(pci,' "$src"; then
        ok "$chip declares its own PCI id table" ""
    else
        bad "$chip declares its own PCI id table" "no MODULE_DEVICE_TABLE(pci)"
    fi
done
for p in rtw88/pci.c rtw89/pci.c; do
    src="$ksrc/drivers/net/wireless/realtek/$p"
    [ -f "$src" ] || continue
    if grep -q 'MODULE_DEVICE_TABLE(pci,' "$src"; then
        bad "$p has no PCI id table (by design)" "it DOES -- the exemption is invalid"
    else
        ok "$p has no PCI id table (by design)" "aliases belong to the per-chip modules"
    fi
done
# The consequence, measured: the per-chip modules in the tree DO carry aliases.
if [ -n "$tree" ] && [ -d "$tree" ]; then
    for chip in rtw88_8821ce rtw88_8822ce rtw89_8852be; do
        f=$(find "$tree" -name "$chip.ko" | head -1)
        [ -n "$f" ] || continue
        n=$(aliases_of "$f")
        if [ "$n" -gt 0 ]; then ok "per-chip $chip.ko carries aliases" "$n"
        else bad "per-chip $chip.ko carries aliases" "0 -- the design argument does not hold"; fi
    done
fi

echo
echo "== C. iwlwifi: the id table is EMPTY, and that is the defect =="
obj="$ksrc/drivers/net/wireless/intel/iwlwifi/pcie/drv.o"
[ -f "$obj" ] || die "no pcie/drv.o under $ksrc -- the kernel has not been built here"

# C1. the declaration is in the source, so no compiler removed it.
if grep -q 'MODULE_DEVICE_TABLE(pci, iwl_hw_card_ids)' \
        "$ksrc/drivers/net/wireless/intel/iwlwifi/pcie/drv.c"; then
    ok "drv.c declares MODULE_DEVICE_TABLE(pci, iwl_hw_card_ids)"
else
    bad "drv.c declares MODULE_DEVICE_TABLE(pci, iwl_hw_card_ids)" "absent from the source"
fi

# C2. the symbol survives compilation, so nothing stripped it post-build.
if nm "$obj" 2>/dev/null | grep -q '__mod_pci__iwl_hw_card_ids_device_table'; then
    ok "the compiled object still carries the device table symbol"
else
    bad "the compiled object still carries the device table symbol" "absent"
fi

# C3. THE FINDING. One entry = the {0} terminator = an empty table.
sym=$(table_bytes "$obj")
say "      iwl_hw_card_ids[] = ${sym:-?} bytes = $(( ${sym:-0} / 40 )) entries"
if [ -n "$sym" ] && [ "$sym" -lt 400 ]; then
    bad "the device table is populated" \
        "$sym bytes = $(( sym / 40 )) entry = the {0} terminator only; the table is EMPTY"
else
    ok "the device table is populated" "$(( ${sym:-0} / 40 )) entries"
fi

# C4. the config explains it, and says so in the file itself.
cfg="$ksrc/.config"
if [ -f "$cfg" ]; then
    if grep -q '^# CONFIG_IWLMVM is not set' "$cfg" && grep -q '^# CONFIG_IWLDVM is not set' "$cfg"; then
        bad "CONFIG_IWLMVM is enabled" "both IWLMVM and IWLDVM are unset"
    elif grep -q '^CONFIG_IWLMVM=' "$cfg"; then
        ok "CONFIG_IWLMVM is enabled" "$(grep '^CONFIG_IWLMVM=' "$cfg")"
    else
        bad "CONFIG_IWLMVM is enabled" "not set in $cfg"
    fi
    # The kernel's own warning, which has been sitting in the config the whole time.
    if grep -q 'WARNING: iwlwifi is useless without IWLDVM or IWLMVM' "$cfg"; then
        ok "the kernel's own warning was present in .config" "it named this defect"
    else
        skipt "the kernel's own warning was present in .config" "not in this config"
    fi
    # And the misnamed symbol: if CONFIG_IWL_MVM is in the file at all, the script
    # requested a symbol that does not exist.
    if grep -q '^CONFIG_IWL_MVM=' "$cfg"; then
        bad "no phantom IWL_MVM symbol in .config" "CONFIG_IWL_MVM is present -- it is not a real symbol"
    else
        ok "no phantom IWL_MVM symbol in .config" "olddefconfig discarded it, silently"
    fi
else
    skipt "CONFIG_IWLMVM state" "no .config under $ksrc"
fi

# C5. and no cfg/*.o was built, which is the same fact one layer up.
nc=$(find "$ksrc/drivers/net/wireless/intel/iwlwifi/cfg" -name \*.o 2>/dev/null | wc -l)
if [ "$nc" -gt 0 ]; then ok "iwlwifi cfg/*.o were compiled" "$nc objects"
else bad "iwlwifi cfg/*.o were compiled" "0 -- the whole opmode layer is missing"; fi

echo
echo "== D. modpost is not at fault: it emits nothing because there is nothing =="
# Separates "modpost lost the aliases" from "the table was already empty". It has to be
# demonstrated rather than asserted, because "modpost did it wrong" is the obvious
# suspect and would send someone to patch the kernel build system.
modpost="$ksrc/scripts/mod/modpost"
if [ -x "$modpost" ] && [ -f "$obj" ]; then
    w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
    mkdir -p "$w/ath" "$w/iwl"
    cp "$obj" "$w/iwl/drv.o"
    cp "$ksrc/drivers/net/wireless/ath/ath10k/pci.o" "$w/ath/" 2>/dev/null
    # ONE OBJECT PER INVOCATION. Passing both produced no .mod.c files at all: modpost
    # resolves module exports across the whole input set, and two unrelated wireless
    # drivers exported into one namespace collide, so it exits before writing either
    # file. The first run of this check reported "0 aliases for both" from that, which
    # reads exactly like "modpost is broken" and would have sent the investigation at
    # the wrong layer. Verified: the same two objects run separately give 9 and 0.
    ( cd "$w/ath" && "$modpost" -M -E -w -o ../s1.out pci.o ) >"$w/log-ath" 2>&1 || true
    ( cd "$w/iwl" && "$modpost" -M -E -w -o ../s2.out drv.o ) >"$w/log-iwl" 2>&1 || true
    nath=$(grep -c MODULE_ALIAS "$w/ath/pci.mod.c" 2>/dev/null || echo 0)
    niwl=$(grep -c MODULE_ALIAS "$w/iwl/drv.mod.c" 2>/dev/null || echo 0)
    say "      modpost: ath10k_pci -> $nath MODULE_ALIAS, iwlwifi drv.o -> $niwl MODULE_ALIAS"
    if [ "$nath" -gt 0 ]; then
        ok "modpost generates aliases for a known-good object" "$nath aliases"
    else
        bad "modpost generates aliases for a known-good object" "0 -- not reproducing upstream behaviour, so the iwlwifi zero proves nothing"
    fi
    if [ "$niwl" -eq 0 ]; then
        ok "modpost generates no aliases for the 1-entry iwlwifi table" \
           "correct: do_table() drops the terminator, so 1 entry yields 0 aliases"
    else
        bad "modpost generates no aliases for the 1-entry iwlwifi table" \
            "it produced $niwl -- so the table is NOT empty and the C3 finding is wrong"
    fi
else
    skipt "modpost reproduction" "modpost or object not available"
fi

echo
echo "== E. installed tree, checked against the sources =="
if [ -z "$tree" ] || [ ! -d "$tree" ]; then
    skipt "installed tree alias census" "no tree"
else
    # PER MODULE, not per directory, and that distinction took three attempts.
    #
    # rtw88's source directory holds seven files that declare PCI tables, one per chip,
    # each belonging to a DIFFERENT module. Asking the directory instead of the file
    # reported ten FAILs: rtw88_core, rtw88_8822c, rtw88_usb and a Qualcomm IPC module all
    # "declared" a table that belonged to a sibling. A false FAIL is worse than a missing
    # check -- it sends the investigation after something that is not broken.
    #
    # The module-to-source mapping comes from the driver Makefile, which is what actually
    # decides it: `obj-$(CONFIG_RTW88_8821CE) += rtw8821ce.o`. The symbol is the module name
    # uppercased, the object is the file. Deriving it by hand is what produced the earlier
    # mistakes, and the names differ in both directions:
    #
    #     rtw88_8821ce.ko  <- rtw8821ce.c     module name has a prefix the file lacks
    #     ath10k_pci.ko    <- pci.c           the file is named after the bus, not the module
    #
    # Also, the source directory comes from the path RELATIVE TO $tree/kernel/, which is
    # the root modules_install mirrors from. Slicing against $ksrc instead -- the two trees
    # share no path prefix -- yields a directory that does not exist, and the census then
    # reports "0 modules checked" and passes on that. Two earlier versions did exactly this.
    lost=0; checked=0
    while read -r ko; do
        mod=$(basename "$ko" .ko)
        n=$(aliases_of "$ko")
        rel=${ko#"$tree"/kernel/}
        # The module's constituent source files come from <module>.mod -- the file Kbuild
        # writes listing every .o that went into the module. That is the authoritative
        # mapping and it needs no parsing of the Makefile at all.
        #
        # Three earlier attempts each failed differently, all by inferring the mapping:
        # searching for "<modname>.c" (ath10k_pci.ko is built from pci.c);
        # matching a source DIRECTORY (rtw88's holds seven PCI tables belonging to seven
        # different modules); and reading `obj-$(CONFIG_X) += Y.o` from the Makefile, whose
        # Y is the MODULE's object, not a source file -- rtw88_8821ce.o has no .c beside it,
        # because the sources are rtw8821ce.o plus a `<module>-objs` line the first reading
        # ignored. Reading the .mod file sidesteps all of it, and it is the same file
        # depmod and modpost use.
        modfile="$ksrc/$(dirname "$rel")/${mod}.mod"
        [ -f "$modfile" ] || continue
        srcs=$(while read -r o; do
                   printf '%s\n' "$ksrc/${o%.o}.c"
               done < "$modfile" 2>/dev/null)
        decl=$(printf '%s\n' "$srcs" | while read -r c; do
                   [ -f "$c" ] && grep -l 'MODULE_DEVICE_TABLE(pci,' "$c" 2>/dev/null
               done | head -1)
        [ -n "$decl" ] || continue
        checked=$((checked+1))
        if [ "$n" -eq 0 ]; then
            bad "$mod.ko carries PCI aliases" \
                "0, and $(basename "$decl") declares a PCI id table"
            lost=$((lost+1))
        fi
    done < <(find "$tree" -path '*wireless*' -name '*.ko')
    say "      $checked wireless PCI driver module(s) with a declared table were checked"
    if [ "$checked" -eq 0 ]; then
        bad "the census actually checked something" "0 modules -- a vacuous pass"
    else
        ok "the census is not vacuous" "$checked modules"
    fi
fi

echo
echo "== F. negative control: the census can be made to fail on purpose =="
# A gate never seen red is not a gate.
if [ -n "$tree" ] && [ -d "$tree" ]; then
    ko=$(find "$tree" -name 'ath10k_pci.ko' | head -1)
    if [ -n "$ko" ]; then
        w=$(mktemp -d)
        objcopy --remove-section=.modinfo "$ko" "$w/stripped.ko" 2>/dev/null || cp "$ko" "$w/stripped.ko"
        n=$(aliases_of "$w/stripped.ko")
        if [ "$n" -eq 0 ]; then ok "negative control: alias removal is detected" "0 reported"
        else bad "negative control: alias removal is detected" "still $n"; fi
        rm -rf "$w"
    else
        skipt "negative control: alias removal is detected" "ath10k_pci.ko not in the tree"
    fi
else
    skipt "negative control: alias removal is detected" "no tree"
fi

echo
echo "== G. the fix is guarded, so the defect cannot return silently =="
# scripts/chroot-build-kernel.sh now asserts both the objects and the alias count. If
# either assertion is missing, the defect is one clean build away from returning and
# nothing will notice, because iwlwifi.ko still loads either way.
kb="$project_root/scripts/chroot-build-kernel.sh"
if grep -q -e '--module IWLMVM' "$kb"; then
    ok "the build script requests IWLMVM, the symbol that exists"
else
    bad "the build script requests IWLMVM" "not found -- the misnamed IWL_MVM may be back"
fi
# Looked for inside the scripts/config argument list only. A whole-file grep matches the
# explanatory comment that NAMES the old spelling in order to say why it was wrong -- so the
# first version of this check reported the fix was still present, which is the shape of a
# test that cannot pass.
# `-e --` so grep does not parse `--module` as an option list. Without it grep prints
# "stray \ before -" and matches nothing, which is a silent false result on a gate.
cfgline=$(sed -n '/\.\/scripts\/config /,/^[^ ]/p' "$kb" \
          | grep -oE -e '\-\-module +[A-Z0-9_]+' | tr ' ' '_' || true)
say "      module symbols requested: $(printf '%s' "$cfgline" | tr '\n' ' ')"
if printf '%s\n' "$cfgline" | grep -q 'IWL_MVM'; then
    bad "the misnamed IWL_MVM symbol is gone from scripts/config" "still requested"
else
    ok "the misnamed IWL_MVM symbol is gone from scripts/config" ""
fi
if printf '%s\n' "$cfgline" | grep -q 'IWLMVM'; then
    ok "IWLMVM is requested" ""
else
    bad "IWLMVM is requested" "absent from scripts/config"
fi
if grep -q 'check_objs drivers/net/wireless/intel/iwlwifi/cfg/6000.o' "$kb"; then
    ok "the build asserts iwlwifi cfg objects were compiled"
else
    bad "the build asserts iwlwifi cfg objects were compiled" "no such gate"
fi
if grep -q '_ck_alias' "$kb"; then
    ok "the build asserts a minimum alias count on iwlwifi.ko"
else
    bad "the build asserts a minimum alias count on iwlwifi.ko" "no such gate"
fi
# And the gate must not itself be broken: `bash -n` on the whole script.
if bash -n "$kb" 2>/dev/null; then ok "chroot-build-kernel.sh parses" ""
else bad "chroot-build-kernel.sh parses" "bash -n failed"; fi

echo
echo "== what this does and does not establish =="
cat <<'NOTE'
  Established:  that iwlwifi's PCI id table is empty because CONFIG_IWLMVM was never
                enabled (the symbol was misspelled), that modpost is behaving correctly,
                and that rtw88_pci/rtw89_pci are correct by design.
  NOT established: that any hardware binds. Nothing here loads a driver. Automatic
                binding is UNKNOWN until a radio is present -- see
                docs/hardware-validation-plan.md.
  NOT re-opened: the module-loader contract. 12/12 modules loading with their declared
                dependencies is still PASS and is unaffected by alias metadata.
NOTE

printf '%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
[ "$fail" -eq 0 ] || exit 1
echo "PCI ALIAS METADATA VERIFIED"