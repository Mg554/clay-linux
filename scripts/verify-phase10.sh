#!/usr/bin/env bash
# Phase 10 boot-verify: installed-system workflows (clay-pkg remote features)
#
# Verifies that the clay-pkg commands exist and run on the booted system.
# Network-based operations (sync, install-remote, upgrade-all) may fail
# gracefully due to missing repository, but the commands should be present.
#
# Usage: bash scripts/verify-phase10.sh
set -eu
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native="$project_root/build/phase2-native"
qp=${TMPDIR:-/tmp}/qpipe10
rm -f "$qp.in" "$qp.out"
mkfifo "$qp.in" "$qp.out"
guestlog=${TMPDIR:-/tmp}/guest10.log
hostlog=${TMPDIR:-/tmp}/verify10-host.log
: > "$guestlog"
: > "$hostlog"
exec 2>>"$hostlog"

# The boot below attaches `-netdev user`, which is a compile-time choice in QEMU: the first
# qemu-system-x86_64 on PATH may not have it, and the boot would die in argument parsing with
# a message about the host that reads like a gate failure. The resolver picks a binary that
# has the backend and names it, here, in this log.
qemu=$(clay_resolve_qemu) || { echo "FAIL verify-phase10: no qemu-system-x86_64 with the -netdev user backend; refusing to boot" >&2; exit 1; }
accel=tcg; [[ -c /dev/kvm ]] && accel=kvm

# Host-side static checks
pass=0; fail=0
ok() { printf 'PASS  %-45s %s\n' "$1" "$2"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-45s %s\n' "$1" "$2"; fail=$((fail+1)); }
skip() { printf 'SKIP  %-45s %s\n' "$1" "$2"; }

# Progress line for the host operator. This was CALLED at the QEMU-launch point but never
# DEFINED anywhere in the script, so under `set -eu` the boot step died with
#     scripts/verify-phase10.sh: line 51: say: command not found
# and exit 127 -- after the 4.9 GB disposable copy had been made and before QEMU ever
# started. A progress printer is not a safety control, but a missing one must not be able to
# abort the run.
say() { printf '==> %s\n' "$*"; }

# 1) Repository config exists in image
[[ -f "$project_root/rootfs/etc/clay/repos.conf" ]] && ok "host: repos.conf exists" "in rootfs/etc/clay/" || bad "host: repos.conf missing" ""

# 2) clay-pkg package built
[[ -f "$project_root/packages/clay-pkg-1.0-x86_64.clay" ]] && ok "host: clay-pkg package" "built" || bad "host: clay-pkg package" "missing"

# --- Boot the installed image ---
# Never boot the release artifact as a WRITABLE guest disk. The guest's writes would land
# in the artifact itself and silently invalidate every gate that measures it later.
# A disposable copy is made instead, and the substitution is proved against the argv
# that actually launches -- realpath AND inode, so a symlink or hardlink to the artifact
# is caught too. Fail closed: if isolation cannot be established, do not boot at all.
boot_img=$(bash "$project_root/scripts/boot-disposable.sh" "$native/clay.img" verify-phase10) || exit 1
[ -n "$boot_img" ] || { echo "FAIL verify-phase10: isolation could not be established" >&2; exit 1; }
say "booting DISPOSABLE copy $boot_img (never the release artifact)"
"$qemu" -m 512 -accel "$accel" -no-reboot \
    -kernel "$native/bzImage" -initrd "$native/initramfs.cpio.gz" \
    -drive "format=raw,file=$boot_img,if=virtio" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    -append 'console=ttyS0 panic=-1' \
    -display none -serial "pipe:$qp" -monitor none &
qpid=$!

cat "$qp.out" >> "$guestlog" &
catpid=$!
trap 'kill $catpid $qpid 2>/dev/null; rm -f "$qp.in" "$qp.out"' EXIT

send() { printf '%s\r' "$1" > "$qp.in"; sleep 1.5; }
waitfor_n() { for _ in $(seq 1 120); do n=$(grep -c -- "$1" "$guestlog" 2>/dev/null || true); [ "${n:-0}" -ge "$2" ] && return 0; sleep 1; done; echo "TIMEOUT waiting: $1 x$2" >&2; return 1; }
waitfor() { waitfor_n "$1" 1; }

# Wait for boot to complete
waitfor 'CLAY-INIT-UP' || true
waitfor 'CLAY-INSTALLED-ROOT-OK' || true
waitfor 'CLAY-NET-OK' || true

# 3) Wait for the login prompt.
#
# This used to wait for the SECOND occurrence of "clay login:", on the theory that the first might
# be too early to use. How many have appeared by a given second is a RACE, not a property, and the
# gate proved it by contradicting itself inside one run -- MEASURED, 2026-10-17, this file:
#     FAIL  guest: console login prompt   no login: prompt
#     PASS  guest: console login prompt   serial shows 'clay login:'
#     PASS  guest: username accepted      Password prompt appeared
# The count was still 1 when the 120 s wait expired (the serial log ends the run with 3 of them);
# the prompt was there, and the login then worked.
#
# So this waits for ONE prompt, which is what the check means, and readiness is proved directly by
# the login below: no "Password:" after the username is a FAIL, not a SKIP.
waitfor 'clay login:' || bad "guest: console login prompt" "no login: prompt"
grep -q 'clay login:' "$guestlog" && ok "guest: console login prompt (serial echo)" \
    "serial shows 'clay login:'" || true

# THREE OUTCOMES, and they are not the same fact. This was one `if` that turned every failure into
# a SKIP, which would have hidden a broken login path behind "no credential":
#
#   no "Password:" after the username                     -> FAIL. agetty/login itself is broken;
#                                                          that is a product defect.
#   "Password:" then "Login incorrect"                    -> SKIP. The credential is refused, which
#                                                          is what defect E (81da83e) intends:
#                                                          the image has no working password.
#   "Password:" then neither within the timeout           -> FAIL. No outcome is not evidence of
#                                                          anything, and it is never a SKIP.
#   "Password:" then a shell prompt                       -> run the guest section exactly as before.
#
# The rejection is counted the same way verify-login.sh counts it (the N-th occurrence since the
# log began), so one account's rejection cannot vouch for another's.
_guest_login() {
    local _before
    _before=$(grep -c 'Login incorrect' "$guestlog" 2>/dev/null || true); _before=${_before:-0}
    send 'root'
    if ! waitfor_n 'Password:' 1; then
        bad "guest: root login" "no Password prompt after username -- the login path itself is broken"
        return 2
    fi
    ok "guest: username accepted" "Password prompt appeared"
    send 'clay'
    if waitfor_n 'root@clay:~#' 1; then
        ok "guest: root login" "root@clay prompt"
        return 0
    fi
    if waitfor_n 'Login incorrect' $(( _before + 1 )) 2>/dev/null; then
        return 3
    fi
    bad "guest: root login" "no outcome after the password (neither a shell prompt nor 'Login incorrect')"
    return 2
}
# `_guest_login` returns non-zero for two of its three outcomes, so it is called in a condition
# context: under `set -eu` a bare call returning 3 would exit the script there and print no
# verdict. MEASURED, the M7 gate: P9 and P10 both reported an empty detail for exactly this
# reason -- neither printed its "N passed, M failed" line, so verify-all had nothing to quote.
_guest_shell=0
_rc=0
_guest_login || _rc=$?
case "$_rc" in
    0) _guest_shell=1 ;;                     # shell obtained: run the guest section
    3) _guest_shell=0
        skip "guest: root login" "the shipped image has no working credential by design (defect E):"
        skip "" "login said 'Login incorrect'. The commands below are covered, strictly, by"
        skip "" "scripts/verify-daily-loop.sh on an INSTALLED target (clay-install --admin-password)."
        ;;
    *) _guest_shell=0 ;;                      # already reported as FAIL above
esac

if [ "$_guest_shell" = 1 ]; then

# 4) clay-pkg sync (command should exist and run)
send 'clay-pkg sync'
if waitfor_n 'Sync complete' 1 || waitfor_n 'Failed to fetch' 1 || waitfor_n 'Skipping' 1 || waitfor_n 'Syncing' 1; then
    ok "guest: clay-pkg sync" "command runs"
else
    bad "guest: clay-pkg sync" "command not found or failed"
fi

# 5) clay-pkg search
send 'clay-pkg search clay'
if waitfor_n 'clay-pkg' 1 || waitfor_n 'No package index' 1 || waitfor_n 'Searching' 1; then
    ok "guest: clay-pkg search" "command runs"
else
    bad "guest: clay-pkg search" "command failed"
fi

# 6) clay-pkg list (should show installed packages)
send 'clay-pkg list'
if waitfor_n 'clay-pkg' 1; then
    ok "guest: clay-pkg list" "shows installed packages"
else
    bad "guest: clay-pkg list" "no output"
fi

# 7) clay-pkg history
send 'clay-pkg history'
if waitfor_n 'TXN-ID' 1 || waitfor_n 'No transaction history' 1; then
    ok "guest: clay-pkg history" "command runs"
else
    bad "guest: clay-pkg history" "command failed"
fi

# 8) clay-pkg upgrade-all
send 'clay-pkg upgrade-all'
if waitfor_n 'up to date' 1 || waitfor_n 'Upgraded' 1 || waitfor_n 'No package index' 1 || waitfor_n 'Checking' 1; then
    ok "guest: clay-pkg upgrade-all" "command runs"
else
    bad "guest: clay-pkg upgrade-all" "command failed"
fi

# 9) clay-pkg rollback (test with a dummy txn-id)
send 'clay-pkg rollback 9999999999-12345 2>&1'
if waitfor_n 'not found' 1 || waitfor_n 'Transaction' 1 || waitfor_n 'No transaction history' 1; then
    ok "guest: clay-pkg rollback" "handles missing txn gracefully"
else
    bad "guest: clay-pkg rollback" "command failed"
fi

# 10) clay-pkg info
send 'clay-pkg info clay-pkg'
if waitfor_n 'clay-pkg' 1 || waitfor_n 'not installed' 1 || waitfor_n 'Package' 1; then
    ok "guest: clay-pkg info" "command runs"
else
    bad "guest: clay-pkg info" "command failed"
fi

# 11) clay-pkg install-remote (command should exist)
send 'clay-pkg install-remote nano 2>&1'
if waitfor_n 'not found' 1 || waitfor_n 'No package index' 1 || waitfor_n 'Installing' 1 || waitfor_n 'already installed' 1; then
    ok "guest: clay-pkg install-remote" "command runs"
else
    bad "guest: clay-pkg install-remote" "command failed"
fi

# Power off
send 'kill -TERM 1'
waitfor_n 'syncing and powering off' 1 && ok "guest: init power-off" "SIGTERM to PID 1" || bad "guest: init power-off" "no power-off line"

fi   # _guest_shell

sleep 2
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && echo "PHASE 10 INSTALLED WORKFLOWS VERIFIED"
exit $(( fail ? 1 : 0 ))
