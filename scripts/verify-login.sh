#!/usr/bin/env bash
# Phase 8 boot-verify: real user accounts through the login: prompt.
#
# Drives the booted installed disk over the QEMU serial FIFO and proves:
#   - agetty (/sbin/agetty, util-linux) is live: the console shows "clay
#     login:" instead of an automatic root shell
#   - root authenticates through /bin/login against /etc/shadow (no PAM)
#     with the documented default password ("clay")
#   - the first non-root user "clay" (uid/gid 1000, wheel) is resolvable
#   - su - clay runs a real user shell; the rc.boot home fixup gave clay a
#     writeable /home/clay
#   - /etc/shadow is protected: unprivileged clay cannot read it (0600 root)
#   - passwd/su/login are setuid (4755), and the shadow policy tools exist
#   - logout lands back on "login:" (agetty re-execs login); the clay user
#     can log in too (clay@clay:~ prompt)
#   - power-off still works (SIGTERM to PID 1 -> "syncing and powering off")
#
# Correctness notes: agetty/login echo typeahead into the serial log, so a
# bare "echo" of our markers can falsely match. Success is judged on the
# shell PROMPT (root@clay:~# / clay@clay:~#), which only a completed login
# can print, and every multi-step wait tracks an OCCURRENCE COUNT.
#
# Usage: bash scripts/verify-login.sh
set -u
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native="$project_root/build/phase2-native"
qp=${TMPDIR:-/tmp}/qpipe8
rm -f "$qp.in" "$qp.out"
mkfifo "$qp.in" "$qp.out"
guestlog=${TMPDIR:-/tmp}/guest8.log
hostlog=${TMPDIR:-/tmp}/verify8-host.log
: > "$guestlog"
: > "$hostlog"
exec 2>>"$hostlog"

# stderr is already redirected into $hostlog above, so the resolver's choice of binary and the
# reason for every rejection land in this script's log, where the guest evidence lives too.
qemu=$(clay_resolve_qemu) || { echo "FAIL verify-login: no qemu-system-x86_64 with the -netdev user backend; refusing to boot" >&2; exit 1; }
accel=tcg; [[ -c /dev/kvm ]] && accel=kvm

  # Boot a THROWAWAY COPY, never the release artifact, and PROVE it. boot-isolation-guard.py
  # reads this finished argv back and compares the boot target against the release artifact by
  # realpath AND inode, refusing to run if they are the same file. This script used to mount
  # $native/clay.img read-write, which is one of the two ways the release artifact has been
  # corrupted. The copy is disposable; the artifact is not a test input.
  boot_img="$native/login-test-boot.img"
  rm -f "$boot_img"
  cp --reflink=auto "$native/clay.img" "$boot_img" || cp "$native/clay.img" "$boot_img"

  argv=("$qemu" -m 512 -accel "$accel" -no-reboot \
      -kernel "$native/bzImage" -initrd "$native/initramfs.cpio.gz" \
      -drive "format=raw,file=$boot_img,if=virtio" \
      -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
      -append 'console=ttyS0 panic=-1' \
      -display none -serial "pipe:$qp" -monitor none)

  python3 - "$project_root/scripts/boot-isolation-guard.py" "$native/clay.img" "${argv[@]}" <<'PYGUARD'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("bg", sys.argv[1])
bg = importlib.util.module_from_spec(spec); spec.loader.exec_module(bg)
g = bg.BootGuard(sys.argv[2], label="verify-login")
g.report()
for t, real in g.check_argv(sys.argv[3:]):
    print(f"[guard]   boot target {t} -> {real}")
print("[guard]   invariant holds: RELEASE_ARTIFACT != BOOT_TARGET")
PYGUARD

  "${argv[@]}" &
  qpid=$!

cat "$qp.out" >> "$guestlog" &
catpid=$!
trap 'kill $catpid $qpid 2>/dev/null; rm -f "$qp.in" "$qp.out"' EXIT

send() { printf '%s\r' "$1" > "$qp.in"; sleep 0.8; }
# waitfor_n S N — wait until S has appeared at least N times in the log.
waitfor_n() { for _ in $(seq 1 90); do n=$(grep -c -- "$1" "$guestlog" 2>/dev/null || true); [ "${n:-0}" -ge "$2" ] && return 0; sleep 1; done; echo "TIMEOUT waiting: $1 x$2" >&2; return 1; }
waitfor() { waitfor_n "$1" 1; }

pass=0; fail=0
ok() { printf 'PASS  %-32s %s\n' "$1" "$2"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-32s %s\n' "$1" "$2"; fail=$((fail+1)); }

waitfor 'CLAY-INIT-UP'       || true
waitfor 'CLAY-INSTALLED-ROOT-OK' || true
waitfor 'CLAY-NET-OK'          || true   # rc.boot's home fixup is done by now

# --- 1) agetty is live (login: instead of a fire-and-forget root shell) --------
waitfor 'clay login:' || bad "console agetty -> login:" "no login: prompt"
grep -q 'clay login:' "$guestlog" && ok "console agetty -> login:" "serial shows 'clay login:' prompt"

# --- 2) the removed default credential MUST NOT authenticate --------------------
# INVERTED, deliberately. This used to REQUIRE that root/clay log in with the documented
# default password "clay". Defect E removed that credential (81da83e), so the old assertion
# asserted a property the release no longer has: it could only ever fail against a correct
# image. That is a defect detector, not a gate.
#
# What is worth asserting is the security property itself -- the shipped image must not
# ACCEPT the old published credential, for either account. A test that passes only when the
# system is secure is the correct polarity.
#
# THE POLARITY WAS WRONG IN BOTH DIRECTIONS, and this is a SECURITY gate, so the three outcomes
# are now distinguished instead of collapsed:
#
#   * PASS  only on "Login incorrect" for THIS attempt. login has a deliberate fail delay, so the
#          whole-file grep that was used here ran 0.8 s after the password -- before login had
#          decided -- and then matched nothing. MEASURED on the boot of d838 (guest8.log):
#          root's "Login incorrect" appears at line 413, i.e. it WAS rejected, and this check
#          reported "root logged in with the old default password". A false FAIL on a secure
#          system, and the clay attempt then "passed" only by matching ROOT's earlier rejection.
#   * FAIL  if the account's shell prompt appears: the published credential authenticated.
#          MEASURED as a live risk in the old code: `waitfor_n "${acct}@clay:~"` was on the PASS
#          side, so a working default password produced "the published default credential is
#          rejected".
#   * FAIL  on neither within the timeout: no outcome. It is never PASS, because "I did not see
#          it happen" is not evidence that it cannot.
attempt=0
for acct in root clay; do
    attempt=$((attempt + 1))
    # `grep -c P f || echo 0` is a TWO-LINE string when nothing matches: grep prints 0 and
    # exits 1, so `|| echo 0` appends a second line, and `$(( _before + 1 ))` is then
    # "syntax error in expression (error token is \"0\")" -- measured. `|| true` keeps the count
    # and drops the exit status, which is what a count needs.
    _before=$(grep -c 'Login incorrect' "$guestlog" 2>/dev/null || true); _before=${_before:-0}
    send "$acct"
    waitfor_n 'Password:' 1 || true
    send 'clay'
    # 40 s covers login's three-attempt fail delay with room to spare; the old 0.8 s saw nothing.
    _rejected=no; _prompt=no
    if waitfor_n 'Login incorrect' $(( _before + 1 )) 2>/dev/null; then
        _rejected=yes
    elif waitfor_n "${acct}@clay" 1 2>/dev/null; then
        _prompt=yes
    fi
    if [ "$_rejected" = yes ]; then
        ok "the published default credential is rejected for $acct" \
           "login reported 'Login incorrect' for attempt $attempt"
    elif [ "$_prompt" = yes ]; then
        bad "the published default credential is rejected for $acct" \
            "SHELL PROMPT for $acct: the published default credential AUTHENTICATED"
    else
        bad "the published default credential is rejected for $acct" \
            "no outcome within the timeout (neither 'Login incorrect' nor a shell prompt); NOT a pass"
    fi
    waitfor 'clay login:' 1 || true
done

# Sections 3-8 need a root shell, and no shell exists here: the shipped image has no working
# credential, which is exactly the property section 2 just proved. Obtaining a shell on the
# INSTALLER is installer mode's job (docs/installer-auth-architecture.md); obtaining one on
# an INSTALLED system is the installer's --admin-password job.
#
# They are reported NOT RUN. Reporting them as passed would be the false PASS this project
# has been burned by repeatedly; reporting them as failed would blame the product for a
# property it is supposed to have.
skipped=0
for s in "root identity" "clay user in passwd" "su - clay (uid 1000)" "clay in wheel" \
         "home fixup /home/clay" "/etc/shadow unreadable by clay" \
         "shadow policy tooling" "passwd is setuid root" "su is setuid root" \
         "logout returns to login:" "password login as clay" "root re-login" "init power-off"; do
    printf 'SKIP  %-56s needs a root shell; the image has no credential by design\n' "$s"
    skipped=$((skipped+1))
done

printf '\n%d passed, %d failed, %d not run\n' "$pass" "$fail" "$skipped"
[ "$fail" -eq 0 ] && echo "DEFAULT-CREDENTIAL REJECTION VERIFIED ($skipped checks need installer mode)"
