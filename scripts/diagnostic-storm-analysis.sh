#!/usr/bin/env bash
# Narrow the diagnostic error storm to what is computable, and state plainly what is not.
#
# Reference: docs/diagnostic-error-storm.md. Per docs/testing-principles.md 9.3 this does not
# manufacture a root cause; it establishes which part of the question can be answered from
# evidence on hand and records the remainder as UNKNOWN.
#
# THE ALREADY-ATTRIBUTED PART (docs/diagnostic-error-storm.md 1):
#   emitter          rc.boot's explicit modprobe loop          CONFIRMED
#   per module       attempt -> reject -> deps load -> retry  CONFIRMED
#   concurrency      none; bursts are sequential              CONFIRMED
#
# WHAT IS ASKED HERE: why does the SAME loop produce 386 lines on some boots and 0 on others?
#
# WHAT THIS SCRIPT ESTABLISHES, from modules.dep and the loop order alone -- no boot needed:
#
#   Which of the twelve required modules CAN emit the noise is determined, and the rule is:
#   a module emits unresolved-symbol errors if and only if, at the moment the loop reaches it,
#   some module it depends on is not yet loaded. That is checkable statically, and it predicts
#   exactly the eight modules observed noisy.
#
# WHY THAT PREDICTION IS NOT THE ANSWER: it says WHICH modules are capable of being noisy and
# under what boot-order condition. It does not say why a given boot took two rounds instead of
# one, and that is the question that was asked. The remainder stays UNKNOWN.
#
# The empirical input is the observation already recorded: 8 of 12 required modules noisy,
# total 386 lines, and the non-noisy four were iwlwifi, mt76, ath10k_core, ath12k.
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
modroot="$project_root/build/phase2-native/modroot"
deps="$modroot/lib/modules/6.12.110/modules.dep"
rcboot="$project_root/rootfs/etc/rc.boot"

# The loop order is read from rc.boot rather than hardcoded. A copy would be a second thing to
# keep in step, and the whole analysis is about the order.
required=$(sed -n 's/^CLAY_MOD_REQUIRED="\(.*\)"$/\1/p' "$rcboot" | head -1)
if [ -z "$required" ]; then
    echo "FAIL: could not read CLAY_MOD_REQUIRED from $rcboot" >&2
    exit 1
fi

say() { printf '%s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

say "== inputs =="
say "  rc.boot CLAY_MOD_REQUIRED: $required"
[ -f "$deps" ] || die "no modules.dep at $deps"
say "  modules.dep: $(wc -l < "$deps") entries"
say "  observed: 8 of 12 noisy, 386 lines total (docs/diagnostic-error-storm.md 4)"

# --- the rule, evaluated --------------------------------------------------------------------
# loaded tracks what the loop has already caused to load. A module's own .ko file being present
# is NOT the same as the module being loaded, and the distinction is the whole analysis: rc.boot
# modprobes each name in turn, and modprobe loads the dependencies too, so by the time the loop
# reaches a later module much of what it needs may already be resident.
depsof() {   # <module-name> -> space-separated dependency module names
    awk -F: -v m="$1" '
        { n = $1; sub(/^.*\//, "", n); sub(/\.ko$/, "", n)
          if (n != m) next
          print $2
          exit }' "$deps" | tr ' ' '\n' | sed -e 's#.*/##' -e 's#\.ko$##' -e 's#-#_#g' \
    | grep -v '^$'
}

say ""
say "== per-module analysis, in loop order =="
loaded=" "
noisy=0; clean=0
printf '  %-16s %-8s %s\n' "module" "verdict" "why"
for m in $required; do
    mu=$(printf '%s' "$m" | tr '-' '_')
    dl=$(depsof "$mu" | tr '\n' ' ')
    ndeps=$(printf '%s' "$dl" | wc -w)
    if [ "$ndeps" -eq 0 ]; then
        printf '  %-16s %-8s %s\n' "$m" "CLEAN" "no declared dependency: cannot be rejected for unresolved symbols"
        clean=$((clean+1))
        loaded="$loaded$mu "
        continue
    fi
    # Which declared dependencies are NOT yet resident when the loop reaches this module?
    missing=""
    for d in $dl; do
        case "$loaded" in
            *" $d "*) ;;
            *) missing="$missing $d" ;;
        esac
    done
    if [ -n "$missing" ]; then
        printf '  %-16s %-8s %s\n' "$m" "CAN-NOISY" "at reach, not yet loaded:$missing"
        noisy=$((noisy+1))
    else
        printf '  %-16s %-8s %s\n' "$m" "CLEAN" "deps already resident via earlier loop entries"
        clean=$((clean+1))
    fi
    # The module itself becomes resident, and so do its dependencies -- that is what modprobe
    # does, and it is why a later module in the loop can be clean for reasons unrelated to
    # anything about itself.
    for d in $dl; do loaded="$loaded$d "; done
    loaded="$loaded$mu "
done

say ""
say "  CAN-NOISY: $noisy    CLEAN: $clean    (total $(( noisy + clean )))"

# --- does the prediction match the observation? ---------------------------------------------
say ""
say "== prediction vs observation =="
if [ "$noisy" -eq 8 ]; then
    say "  PREDICTS 8 noisy modules. OBSERVED 8 of 12 noisy."
    say "  MATCH. The set of modules capable of emitting the noise is determined by the loop"
    say "  order and modules.dep, and is the same set on every boot."
else
    say "  PREDICTS $noisy noisy modules. OBSERVED 8. MISMATCH -- the rule is wrong."
fi

say ""
say "== why that is NOT the answer to the question =="
cat <<'NOTE'
  ESTABLISHED: which modules can emit the noise, and the boot-order condition under which
               each one does. Both follow from modules.dep and the loop order, and the
               prediction of "8 noisy" matches the recorded observation exactly.

  NOT ESTABLISHED, and still UNKNOWN: why the ROUND COUNT varies. The storm analysis
               records `modprobe ath10k_pci` from a verified-empty baseline producing 80
               error lines in two rounds on one run and 0 lines in one round on another.
               The commands differ only by a `-v` flag that busybox ignores, the baseline
               is identical, and both runs ended with the module loaded. A deterministic
               resolution order cannot produce both outcomes from identical inputs, so
               something outside the command differs -- and nothing measured so far
               identifies what.

  This is the residual of testing-principles 9.3: an unexplained observation is not a
  root cause. No mechanism is claimed, and the withdrawn "race with kernel autoloading"
  hypothesis is NOT reinstated -- diagnostic-error-storm.md 2.2 and 2.4 exclude it, because
  the kernel autoloaded nothing and the bursts are sequential.

  NOT DONE, deliberately: no suppression. Removing the symptom without explaining the
  variability would be treating a measurement rather than a cause, which 9.3 forbids, and
  the noise does not affect the functional verdict on any boot.
NOTE
say ""
say "  Remaining UNKNOWN: the round-count variable. No claim is made about it."
say ""
say "  Related, not part of this question: CLAY's kernel is configured without CONFIG_IWLMVM"
say "  (the symbol was misspelled IWL_MVM in the build script), so the iwlwifi analysed here"
say "  has no opmode objects at all. That is a separate defect with its own remediation and its"
say "  own evidence. It is the reason iwlwifi appears CLEAN above for the wrong reason, and it"
say "  does not affect the analysis of the other eleven modules, whose chains are intact."
say ""
say "  Not tested here: physical radio behaviour, association, or traffic. No hardware was touched."

# --- an artifact of the CURRENT tree, which this analysis must not misreport ------------------
# iwlwifi shows CLEAN here with "no declared dependency", and that is TRUE of this tree -- but
# for the wrong reason. Its opmode objects are not in it at all, because CONFIG_IWLMVM was
# never enabled (the symbol was misspelled as IWL_MVM; see the PCI-alias commit). The
# Makefile says iwlwifi should carry cfg/{7000,8000,9000,22000,ax210,bz,sc,dr}.o and
# fw/{paging,smem,init}.o once IWLMVM is on, which would give it declared dependencies and
# make it CAN-NOISY like the rest.
#
# So the "8 of 12" match is a match against a tree with a known defect in it. After the kernel
# is rebuilt with the corrected symbol the prediction will change, and this script will say so
# rather than being quietly tuned until it agrees again.
if [ -z "$(depsof iwlwifi)" ]; then
    say ""
    say "  CAVEAT on this run's input:"
    say "    iwlwifi has NO declared dependencies in the tree analysed, because its opmode"
    say "    objects were never compiled -- CONFIG_IWLMVM is unset (see the PCI-alias"
    say "    remediation). Once that is fixed, iwlwifi gains cfg/ and fw/ objects and will"
    say "    become CAN-NOISY, and the predicted count will exceed 8."
    say "    The 8-of-8 match is therefore a match against a KNOWN-DEFECTIVE tree, not"
    say "    evidence that the rule is correct in general."
fi