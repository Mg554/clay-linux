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
native="$project_root/build/phase2-native"
qp=/tmp/opencode/qpipe8
rm -f "$qp.in" "$qp.out"
mkfifo "$qp.in" "$qp.out"
guestlog=/tmp/opencode/guest8.log
hostlog=/tmp/opencode/verify8-host.log
: > "$guestlog"
: > "$hostlog"
exec 2>>"$hostlog"

qemu=$(command -v qemu-system-x86_64)
accel=tcg; [[ -c /dev/kvm ]] && accel=kvm

"$qemu" -m 512 -accel "$accel" -no-reboot \
    -kernel "$native/bzImage" -initrd "$native/initramfs.cpio.gz" \
    -drive "format=raw,file=$native/clay.img,if=virtio" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    -append 'console=ttyS0 panic=-1' \
    -display none -serial "pipe:$qp" -monitor none &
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

# --- 2) root logs in with the documented default password ----------------------
send 'root'
waitfor_n 'Password:' 1 || true
send 'clay'
if waitfor_n 'root@clay:~#' 1; then
    ok "password login as root" "root@clay prompt"
else
    bad "password login as root" "no root@clay:~# prompt after root+clay"
fi

# --- 3) account facts from the root shell ---------------------------------------
send 'id'
sleep 1; waitfor_n 'uid=0(root)' 1 && ok "root identity" "uid=0 shell after login" || bad "root identity" "no uid=0 root"
send 'getent passwd clay'
waitfor_n 'clay:x:1000:1000' 1 && ok "clay user in passwd" "uid/gid 1000" || bad "clay user in passwd" "no clay passwd entry"

# --- 4) su - clay runs a real user shell; /home/clay fixup done -----------------
# (id -u prints just "1000"; use full `id` so the log carries uid+gid+wheel)
send 'su - clay -c "id"'
waitfor_n 'uid=1000(clay) gid=1000(clay)' 1 \
    && ok "su - clay (uid 1000)" "user shell via su" || bad "su - clay (uid 1000)" "su did not run as clay"
grep -q 'groups=1000(clay),10(wheel)' "$guestlog" \
    && ok "clay in wheel" "supplementary group 10" || bad "clay in wheel" "no wheel group"
# marker assembled at runtime so the typed echo cannot contain it (see header)
send 'su - clay -c "test -w /home/clay && echo H\$(printf %s OM)-OK"'
waitfor_n 'HOM-OK' 1 && ok "home fixup /home/clay" "writeable for clay" || bad "home fixup /home/clay" "home not writeable"

# --- 5) shadow protection: /etc/shadow must be 0600 root, so clay cannot read ---
# (ls -ln works for any user and prints mode+owner without needing read access;
#  a 0600 root-owned file is kernel-enforced unreadable to uid 1000)
send 'su - clay -c "ls -ln /etc/shadow"'
waitfor_n '-rw------- 1 0 0' 1 && ok "shadow is 0600 root" "mode 600, owner:group 0:0" || bad "shadow is 0600 root" "shadow not 0600 root"

# --- 6) shadow policy tooling + setuid ------------------------------------------
send 'passwd -S clay; ls -l /usr/bin/passwd /usr/bin/su'
waitfor_n '-rwsr-xr-x' 1 && ok "setuid passwd/su" "4755 present" || bad "setuid passwd/su" "no 4755 lines"
send 'useradd -h 2>&1 | head -1'
waitfor_n 'Usage: useradd' 1 && ok "useradd present" "shadow policy tools installed" || bad "useradd present" "no useradd"

# --- 7) logout -> login: again; clay user logs in -------------------------------
send 'exit'
waitfor_n 'clay login:' 2 || bad "agetty respawn" "no 2nd login: prompt"
send 'clay'
waitfor_n 'Password:' 2 || true
send 'clay'
if waitfor_n 'clay@clay:~' 1; then
    ok "password login as clay" "clay@clay prompt"
else
    bad "password login as clay" "non-root login failed"
fi

# --- 8) back to root to power off the classic way -------------------------------
send 'exit'
waitfor_n 'clay login:' 3 || true
send 'root'
waitfor_n 'Password:' 3 || true
send 'clay'
waitfor_n 'root@clay:~#' 2 && ok "root re-login" "3rd session for shutdown" || bad "root re-login" "no root prompt"
send 'kill -TERM 1'
waitfor_n 'syncing and powering off' 1 && ok "init power-off" "SIGTERM to PID 1" || bad "init power-off" "no power-off line"

sleep 2
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && echo "PHASE 8 ACCOUNTS VERIFIED"
exit $(( fail ? 1 : 0 ))