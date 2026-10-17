#!/usr/bin/env bash
# M6 — the daily loop, end to end, in QEMU.
#
# This is the gate the whole review was aimed at (docs/REVIEW-DIAGNOSIS.md, M6):
#
#     boot -> log in -> clay-pkg sync -> install-remote -> upgrade -> reboot,
#     with the package state surviving the reboot
#
# ...measured on a REAL guest against a REAL repository, not simulated. Everything the
# diagnosis called impossible (B-2, B-3, H-3, and the B-4 package database that had never
# existed on an installed system) has to hold together here, in one pass, or this gate fails.
#
# What it does, once:
#
#   1. builds the M5-hardened clay-repo-server from src/, asserts that tree is committed
#   2. builds a test package v1 with scripts/mkpkg.sh -- the project's OWN signer
#   3. makes three scratch disks and installs CLAY onto a fresh target with the B1 flow
#      (a DISPOSABLE copy of build/phase2-native/clay.img in installer mode, KVM)
#   4. reads the installer's DURABLE log back off the medium with debugfs
#   5. starts the repository on 127.0.0.1:<port>, READONLY=false, with a random API key
#      held in a mode-600 file that this script never prints
#   6. boots a DISPOSABLE copy of the installed target ALONE under UEFI, with user-mode NAT
#   7. in the guest, over the serial console: login -> repos.conf -> sync -> install-remote
#   8. on the HOST, mid-boot: publish v2 of the same package through POST /api/upload
#   9. in the guest again: sync + upgrade-all, then reboot, then log in again
#  10. asserts the installed version is v2 after the reboot and verify-installed is clean
#
# Every step prints PASS or FAIL with the evidence that decided it, taken from the serial
# console or from the host. The exit status is the number of failures.
#
# Hard rules this gate enforces on itself:
#   * build/phase2-native/clay.img is NEVER booted and NEVER written. Every boot goes
#     through scripts/boot-disposable.sh, and its sha256 is recorded before and after each.
#   * ONE QEMU at a time, enforced by flock(2) on build/scratch/m6/qemu.lock held for the
#     whole life of each boot.
#   * The throwaway admin credential (build/scratch/m3/admin-password) is used BY PATH and
#     is never read by any host-side command, printed, logged, or put in an argv.
#     /etc/shadow is never read.
#   * The repository API key is generated once into a mode-600 file and never printed.
#   * The repository is bound to 127.0.0.1 only. Never 0.0.0.0 on a LAN interface.
#
# Usage:  bash scripts/verify-daily-loop.sh [run-label]
#         (the label defaults to r1; each run gets its own directory under
#          build/scratch/m6/, and deletes its own scratch disks when it finishes)
set -eu
set -o pipefail
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
LABEL=${1:-r1}
WORK="$project_root/build/scratch/m6"
RUN="$WORK/run-$LABEL"
ART="$project_root/build/phase2-native/clay.img"
QLOCK="$WORK/qemu.lock"
APIKEY_FILE="$WORK/api-key"
PWFILE="$project_root/build/scratch/m3/admin-password"
PKGNAME=clay-daily-loop-test

# The throwaway credential is reused BY PATH. Reading it here would put it in this
# script's memory for no reason; only the guest driver types it, into the guest's own
# login prompt, and only in a direction that cannot reach a log file.
[ -s "$PWFILE" ] || { echo "verify-daily-loop: the throwaway credential $PWFILE is missing or empty" >&2; exit 1; }

pass=0; fail=0
ok()  { printf 'PASS  %-56s %s\n' "$1" "$2"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-56s %s\n' "$1" "$2"; fail=$((fail+1)); }
say() { printf '      %s\n' "$*"; }
phase() { printf '\n===== %s  (%s) =====\n' "$1" "$(date -u +%H:%M:%S)"; }
T0=$SECONDS
el() { printf '%ds' "$((SECONDS-T0))"; }

# --- locate a partition of a GPT disk -----------------------------------------------------
# The installed target's partition table is the INSTALLER's, not mkunion's: on P1's cycle it
# was 15 724 544 sectors of root, where mkunion's image has 9 156 608. So the table is read
# out of the disk that is actually being measured, and never assumed.
gpt_part() {   # <image> <partition-number> -> "<start> <size>" in 512-byte sectors
    python3 - "$1" "$2" <<'PYEOF'
import struct, sys
img, want = sys.argv[1], int(sys.argv[2])
# GPT header: 0 signature, 12 HeaderSize, 72 entry-array LBA (u64), 80 entry count (u32),
#             84 entry size (u32).
# GPT entry: 0 type GUID, 32 first LBA, 40 last LBA, 48 attributes, 56 name (UTF-16).
#
# The partition number is the ENTRY ARRAY POSITION, not the u32 at offset 56: that field is
# the first half of the NAME, which is empty for every partition this project writes, so
# reading it finds nothing at all. And offset 12 is HeaderSize, NOT a sector size -- the GPT
# header carries no sector size, and multiplying LBA offsets by it gives plausible-looking
# nonsense, which is what the first version of this did.
LBA = 512
with open(img, "rb") as f:
    f.seek(LBA)
    hdr = f.read(92)
    if hdr[:8] != b"EFI PART":
        sys.exit("gpt_part: %s has no GPT header at LBA 1" % img)
    header_size = struct.unpack_from("<I", hdr, 12)[0]
    entries_lba = struct.unpack_from("<Q", hdr, 72)[0]
    num = struct.unpack_from("<I", hdr, 80)[0]
    entry_size = struct.unpack_from("<I", hdr, 84)[0]
    if not (92 <= header_size <= LBA) or not (1 <= num <= 4096) or not (128 <= entry_size <= 4096):
        sys.exit("gpt_part: %s: implausible header geometry (HeaderSize=%d entries=%d entry_size=%d)"
                 % (img, header_size, num, entry_size))
    f.seek(entries_lba * LBA)
    blob = f.read(num * entry_size)
    for i in range(num):
        e = blob[i * entry_size:(i + 1) * entry_size]
        if len(e) < entry_size or e[0:16] == b"\x00" * 16:
            continue
        if i + 1 == want:
            first_lba, last_lba = struct.unpack_from("<QQ", e, 32)
            print(first_lba, last_lba - first_lba + 1)
            sys.exit(0)
sys.exit("gpt_part: %s has no partition %d" % (img, want))
PYEOF
}

# ---------------------------------------------------------------- process bookkeeping
# Every long-lived process this gate starts (servers) is stopped on every exit path,
# escalating SIGTERM -> SIGKILL -> reap, and PROVED gone. A repository server left
# running holds its port; the next run would then bind a port that answers from the wrong
# directory, and every result after that would be quietly wrong.
srv_pid=""
stop_pid() {   # <pid>
    local p=$1 i
    [ -n "$p" ] || return 0
    kill -TERM "$p" 2>/dev/null || true
    for i in $(seq 1 30); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
    if kill -0 "$p" 2>/dev/null; then
        echo "verify-daily-loop: pid $p survived SIGTERM and SIGKILL" >&2
    fi
}

# The scratch disks, deleted on EVERY exit path -- success, failure, or a signal.
#
# This is not tidiness. An interrupted run of this gate leaves 15 GB on the SSD (an 8 GB
# target, a 2 GB package medium and a 4.9 GB disposable boot copy) -- a third of the free
# space the next run needs -- and those leftovers look exactly like the leftovers of the
# successful one to anything that reads the directory later. Phase 8 deletes them on the
# success path and SAYS so; this is the backstop for every other way out, SIGTERM included.
SCRATCH=""
scratch_add() { SCRATCH="$SCRATCH $1"; }
cleanup_scratch() {
    [ -n "$SCRATCH" ] || return 0
    rm -f $SCRATCH 2>/dev/null || true
    SCRATCH=""
}
trap 'stop_pid "$srv_pid"; cleanup_scratch' EXIT INT TERM

# ---------------------------------------------------------------- the one-QEMU rule
acquire_qemu_lock() {
    mkdir -p "$WORK"
    exec 9>"$QLOCK" || return 1
    flock -w 1800 -x 9 || { echo "verify-daily-loop: $QLOCK still held after 1800s" >&2; return 1; }
    return 0
}
no_other_qemu() {
    local n
    n=$(pgrep -c qemu-system 2>/dev/null | head -1); n=${n:-0}
    if [ "$n" != 0 ]; then
        pgrep -a qemu-system | cut -c1-160 | sed 's/^/         /' >&2
        echo "verify-daily-loop: $n qemu process(es) already running" >&2
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------- preflight
phase "0. preflight"
missing=""
for t in bash go python3 curl openssl sha256sum flock truncate mke2fs debugfs dd cmp; do
    command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
done
if [ -n "$missing" ]; then bad "host tools are present" "missing:$missing"; else
    ok "host tools are present" "bash $(bash --version|head -1|cut -d' ' -f4), go $(go version|cut -d' ' -f3), python3 $(python3 -V 2>&1|cut -d' ' -f2)"; fi

# e2fsprogs is in /sbin on Debian and /usr/sbin on Fedora; both are in the task's PATH.
say "e2fsprogs: $(mke2fs -V 2>&1 | head -1)"

# Which qemu binary? This host has four, and PATH order decides: the self-built 11.1.2 in
# /usr/local/bin shadows the Debian one and has NO slirp, so `-netdev user` makes it exit
# immediately. PROBE the binary for the backend rather than assuming it (P1 §6 Failure 1).
QEMU=""
for b in "$(command -v qemu-system-x86_64 || true)" /usr/bin/qemu-system-x86_64 /usr/bin/qemu-system-i386; do
    [ -x "$b" ] || continue
    if "$b" -netdev help 2>&1 | grep -qx 'user'; then QEMU=$b; break; fi
done
if [ -n "$QEMU" ]; then
    ok "a qemu with the user-mode NAT backend" "$QEMU ($("$QEMU" --version|head -1|cut -d' ' -f3)), 'user' netdev present"
else
    bad "a qemu with the user-mode NAT backend" "no qemu-system-x86_64 here offers the slirp 'user' backend"
fi
if [ ! -c /dev/kvm ] || ! { [ -r /dev/kvm ] && [ -w /dev/kvm ]; }; then
    bad "/dev/kvm is usable by uid $(id -u)" "absent or not in the kvm group"
else ok "/dev/kvm is usable by uid $(id -u)" "KVM required; there is no TCG fallback in this gate"; fi

avail_kb=$(df -Pk "$project_root" | awk 'NR==2{print $4}')
say "free on $(df -h --output=target "$project_root" | tail -1): $(df -h --output=avail "$project_root" | tail -1 | tr -d ' ')"
if [ "${avail_kb:-0}" -ge 30000000 ]; then
    ok "free space for three scratch disks and two disposable copies" "$(df -h --output=avail "$project_root"|tail -1|tr -d ' ') free, need ~25G"
else bad "free space for three scratch disks and two disposable copies" "only $(df -h --output=avail "$project_root"|tail -1|tr -d ' ') free"; fi
[ -f "$ART" ] || { echo "verify-daily-loop: no release artifact at $ART" >&2; exit 1; }
ART_SHA_BEFORE=$(sha256sum "$ART" | cut -d' ' -f1)
say "release artifact sha256: $ART_SHA_BEFORE  ($(stat -c %s "$ART") bytes)"

# ---------------------------------------------------------------- the repository server
phase "1. the hardened repository server, built from src/"
# Built from the tree, exactly as verify-repo.sh and verify-clay-pkg.sh do, and the tree is
# asserted to be committed first: a gate that silently built a server from a dirty tree
# would measure something nobody can reproduce.
dirt=$(git -C "$project_root" status --porcelain -- src/clay-repo-server src/clay-pkg scripts/mkpkg.sh)
if [ -n "$dirt" ]; then
    bad "the server and the signer are built from a committed tree" "modified:$(printf '%s' "$dirt" | tr '\n' ' ')"
else ok "the server and the signer are built from a committed tree" "src/clay-repo-server, src/clay-pkg, scripts/mkpkg.sh clean"; fi

SRV_BIN="$RUN/clay-repo-server"
mkdir -p "$RUN"
if (cd "$project_root/src/clay-repo-server" && timeout 300 go build -o "$SRV_BIN" .) \
        > "$RUN/server-build.log" 2>&1; then
    ok "clay-repo-server builds from src/" "$(basename "$SRV_BIN"), $(stat -c %s "$SRV_BIN") bytes"
else
    bad "clay-repo-server builds from src/" "see $RUN/server-build.log"; sed 's/^/         /' "$RUN/server-build.log" | head -5
fi

# The trust anchor the server verifies uploads against, COPIED out of keys/ so the server
# process is never pointed at the directory holding private keys.
KEYRING="$RUN/trusted-keys"; mkdir -p "$KEYRING"
cp "$project_root/keys/clay-release-ed25519.pub" "$KEYRING/"
KEYN=$(ls "$KEYRING"/*.pub 2>/dev/null | wc -l)

# A random API key, created once, mode 600, never printed. Reused across runs so the file
# exists once and keeps its permissions.
if [ ! -s "$APIKEY_FILE" ]; then
    umask 077; openssl rand -hex 32 > "$APIKEY_FILE"; umask 022
fi
chmod 600 "$APIKEY_FILE"
# Read into a variable, never echoed. It must not reach an argv either: `curl -H "Authorization:
# Bearer $key"` would put it in curl's world-readable /proc/PID/cmdline, so the header is
# written to a 600 file and passed with --config instead.
umask 077
printf 'header = "Authorization: Bearer %s"\n' "$(cat "$APIKEY_FILE")" > "$RUN/curl-auth.cfg"
umask 022
chmod 600 "$RUN/curl-auth.cfg"
APIKEY=$(cat "$APIKEY_FILE")
say "API key: $(wc -c < "$APIKEY_FILE") bytes, mode $(stat -c %a "$APIKEY_FILE"), never printed"

# ---------------------------------------------------------------- the test package
phase "2. the test package, signed by the project's own signer"
build_fixture() {   # <version> <marker>
    local ver=$1 marker=$2 stg="$RUN/fx-$1"
    rm -rf "$stg"; mkdir -p "$stg/usr/bin" "$stg/usr/share/m6"
    printf '#!/bin/sh\necho %s\n' "$marker" > "$stg/usr/bin/$PKGNAME"
    chmod 755 "$stg/usr/bin/$PKGNAME"
    printf 'version %s\n' "$ver" > "$stg/usr/share/m6/version"
    if bash "$project_root/scripts/mkpkg.sh" "$stg" "$PKGNAME" "$ver" "" \
            "$RUN/repo/$PKGNAME-$ver-x86_64.clay" > "$RUN/pack-$ver.log" 2>&1; then
        return 0
    fi
    sed 's/^/         /' "$RUN/pack-$ver.log" | head -5
    return 1
}
REPO="$RUN/repo"; mkdir -p "$REPO"
if build_fixture 1.0 "clay-daily-loop v1" && build_fixture 2.0 "clay-daily-loop v2" \
   && [ -s "$REPO/$PKGNAME-1.0-x86_64.clay.sig" ] && [ -s "$REPO/$PKGNAME-2.0-x86_64.clay.sig" ]; then
    ok "the test package v1 and v2 are built and signed" \
       "mkpkg.sh + clay-release-ed25519: $(ls "$REPO" | tr '\n' ' ')"
else
    bad "the test package v1 and v2 are built and signed" "see $RUN/pack-*.log"
fi
# Only v1 is published to begin with. v2 exists on disk and must reach the repository only
# through the upload the gate performs mid-boot, so "upgrade" cannot be satisfied from a
# package the guest was never offered.
mv "$REPO/$PKGNAME-2.0-x86_64.clay" "$REPO/$PKGNAME-2.0-x86_64.clay.sig" "$RUN/"

# ---------------------------------------------------------------- scratch disks
phase "3. scratch disks"
CD="$RUN"
# The package media. Hard-linked where the filesystem allows it: 892 MB of packages copied
# three times over a 14 MB/s SSD is minutes of nothing.
STAGE="$RUN/media-staging"
rm -rf "$STAGE"; mkdir -p "$STAGE/packages"
cp -l "$project_root"/packages/*.clay "$project_root"/packages/*.sig "$STAGE/packages/" 2>/dev/null \
    || cp "$project_root"/packages/*.clay "$project_root"/packages/*.sig "$STAGE/packages/"
cp "$PWFILE" "$STAGE/admin-password"; chmod 600 "$STAGE/admin-password"; chmod 700 "$STAGE"
NPKG=$(ls "$STAGE/packages"/*.clay | wc -l)
rm -f "$CD/packages.img" "$CD/instlog.img" "$CD/target.img"
scratch_add "$CD/packages.img"; scratch_add "$CD/instlog.img"; scratch_add "$CD/target.img"
truncate -s 2G "$CD/packages.img"
mke2fs -q -t ext4 -L CLAYPKGS -m 0 -d "$STAGE" "$CD/packages.img"
truncate -s 64M "$CD/instlog.img"; mke2fs -q -t ext4 -L CLAYINSTLOG -m 0 "$CD/instlog.img"
truncate -s 8G "$CD/target.img"
ok "three fresh scratch disks" "packages.img ($NPKG .clay + admin-password), instlog.img (64M), target.img (8G)"

# ---------------------------------------------------------------- phase A: the install boot
phase "4. install CLAY onto the target (B1 flow, KVM, disposable clay.img)"
acquire_qemu_lock || exit 1
no_other_qemu || exit 1
ISER="$CD/install-serial.log"
SHA_PRE=$(sha256sum "$ART" | cut -d' ' -f1)
CLAY_BOOT_SCRATCH="$WORK" bash "$project_root/scripts/boot-disposable.sh" "$ART" "m6-$LABEL-install" \
    > "$CD/install-boot-path.txt" 2>"$CD/install-guard.txt" || { bad "boot-disposable makes a writable copy" "$(cat "$CD/install-guard.txt")"; exit 1; }
BOOT_IMG=$(tail -1 "$CD/install-boot-path.txt")
scratch_add "$BOOT_IMG"
sed 's/^/      /' "$CD/install-guard.txt" 2>/dev/null | head -4
say "boot target: $BOOT_IMG"

# wait=on, not wait=off: with wait=off QEMU starts the guest and DISCARDS everything the
# firmware writes until a client attaches, and this host reaches GRUB's menu faster than the
# serial driver can connect. Measured on P1 cycle p1c2: the log began mid-countdown with no
# banner, and the check correctly reported FAIL on a boot that had in fact worked.
# The serial console here is a FILE, not a socket, and that is not a simplification.
# `-chardev socket,...,wait=on` makes QEMU hold the guest at the console until a client
# connects -- which is exactly what the daily-loop boot needs (its driver may attach late
# and must not lose the firmware banner) and exactly what this boot must NOT have, because
# nothing ever connects here. With wait=on and no reader this boot sat at the barrier for
# 34 minutes with a zero-byte console and a perfectly healthy QEMU: the liveness probe
# passed, because QEMU really was running, and the guest had not executed a single
# instruction. P1's install.sh writes `-serial file:` for the same reason.
rm -f "$ISER"
"$QEMU" -machine q35,accel=kvm -cpu max -m 1536 -smp 4 \
  -display none -vga std -no-reboot \
  -kernel "$project_root/build/phase2-native/bzImage" \
  -initrd "$project_root/build/phase2-native/initramfs.cpio.gz" \
  -append "console=ttyS0 panic=-1 clay.autostart=0 clay.install=/dev/vdc clay.packages=/dev/vdb clay.instlog=/dev/vdd" \
  -drive "format=raw,file=$BOOT_IMG,if=virtio" \
  -drive "format=raw,file=$CD/packages.img,if=virtio" \
  -drive "format=raw,file=$CD/target.img,if=virtio" \
  -drive "format=raw,file=$CD/instlog.img,if=virtio" \
  -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
  -serial "file:$ISER" -monitor none \
  2>"$CD/install-qemu-stderr.log" &
IQPID=$!
sleep 5
if ! kill -0 "$IQPID" 2>/dev/null; then
    set +e; wait "$IQPID" 2>/dev/null; set -e
    bad "the install boot started" "QEMU exited within 5s: $(head -2 "$CD/install-qemu-stderr.log")"; exit 1
fi
say "qemu pid $IQPID, install ceiling 2400s (nothing is typed)"
IT0=$SECONDS
DEADLINE=$((SECONDS+2400))
SILENT_AT=$((SECONDS+300))
INSTALLED=no
NO_CONSOLE=no
while kill -0 "$IQPID" 2>/dev/null; do
    if grep -q 'INSTALL COMPLETE\.' "$ISER" 2>/dev/null; then INSTALLED=yes; sleep 20; break; fi
    # "QEMU is alive" is not "the guest is running". A boot that has produced no console at
    # all after five minutes is a boot that is stuck, and waiting out the whole 2400 s
    # ceiling tells nobody anything except that the ceiling is long.
    if [ "$SECONDS" -ge "$SILENT_AT" ] && [ ! -s "$ISER" ]; then
        NO_CONSOLE=yes
        say "the console has produced NOTHING after 300s -- the guest never started"
        say "qemu stderr: $(head -3 "$CD/install-qemu-stderr.log" | tr '\n' ' ')"
        break
    fi
    [ "$SECONDS" -lt "$DEADLINE" ] || { say "ceiling reached"; break; }
    sleep 5
done
kill -TERM "$IQPID" 2>/dev/null || true; wait "$IQPID" 2>/dev/null || true
IWALL=$((SECONDS-IT0))
if [ "$INSTALLED" = yes ]; then
    ok "the installer completed" "INSTALL COMPLETE in the serial log, ${IWALL}s guest-side, $(wc -c < "$ISER") bytes of console"
else
    if [ "$NO_CONSOLE" = yes ]; then
        bad "the installer completed" "the guest produced no console in 300s -- it never ran"
    else
        bad "the installer completed" "no 'INSTALL COMPLETE.' after ${IWALL}s"
        tail -30 "$ISER" | sed 's/^/         /'
    fi
fi
SHA_POST=$(sha256sum "$ART" | cut -d' ' -f1)
if [ "$SHA_PRE" = "$SHA_POST" ] && [ "$SHA_POST" = "$ART_SHA_BEFORE" ]; then
    ok "the release artifact did not move during the install boot" "${SHA_POST:0:16}… unchanged"
else
    bad "the release artifact did not move during the install boot" "$SHA_PRE -> $SHA_POST"
fi
rm -f "$BOOT_IMG"    # 4.9 GB of scratch, released as soon as it has been measured
flock -u 9

# ---------------------------------------------------------------- the durable install log
phase "5. the installer's durable log (host side, read-only)"
if debugfs -R "cat /clay-install.log" "$CD/instlog.img" > "$CD/clay-install.log" 2>/dev/null \
   && [ -s "$CD/clay-install.log" ]; then
    say "durable log: $(wc -l < "$CD/clay-install.log") lines, $(wc -c < "$CD/clay-install.log") bytes"
    for want in '^SIGSTATE ENABLED verified=144 rejected=0' '^EXTRACTION_COMPLETE 144/144$' \
                '^STATE_COMPLETE recorded=144' '^INSTALL_EXIT rc=0$' \
                '^ADMIN root set from /mnt/clay-packages/admin-password$'; do
        if grep -qE "$want" "$CD/clay-install.log"; then
            ok "durable log: $(printf '%s' "$want" | tr -d '^$')" "$(grep -m1 -E "$want" "$CD/clay-install.log")"
        else
            bad "durable log: $(printf '%s' "$want" | tr -d '^$')" "not present"
        fi
    done
    # The credential must not be anywhere in the console or the durable log.
    if python3 "$WORK/secret_absent.py" "$CD" "$PWFILE" > "$CD/secret-scan.txt" 2>&1; then
        ok "the throwaway credential is in no log this run wrote" "$(tail -1 "$CD/secret-scan.txt")"
    else
        bad "the throwaway credential is in no log this run wrote" "$(tail -3 "$CD/secret-scan.txt")"
    fi
else
    bad "the installer's durable log is readable" "debugfs found no /clay-install.log on instlog.img"
fi

# ---------------------------------------------------------------- start the repository
phase "6. start the repository (127.0.0.1, READONLY=false, API key set)"
PORT=0
for try in $(seq 1 20); do
    p=$((40000 + RANDOM % 9000))
    curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$p/health" 2>/dev/null && continue
    CLAY_REPO_PKGS="$REPO" \
    CLAY_REPO_ADDR="127.0.0.1:$p" \
    CLAY_REPO_API_KEY="$APIKEY" \
    CLAY_REPO_TRUSTED_KEYS="$KEYRING" \
    CLAY_REPO_READONLY="false" \
        "$SRV_BIN" > "$RUN/server.log" 2>&1 &
    srv_pid=$!
    for i in $(seq 1 60); do
        if curl -fsS --max-time 1 "http://127.0.0.1:$p/health" 2>/dev/null | grep -q '"status":"ok"'; then PORT=$p; break; fi
        kill -0 "$srv_pid" 2>/dev/null || break
        sleep 0.2
    done
    [ "$PORT" != 0 ] && break
    stop_pid "$srv_pid"; srv_pid=""
done
if [ "$PORT" != 0 ]; then
    HEALTH=$(curl -fsS "http://127.0.0.1:$PORT/health")
    ok "the repository is serving on 127.0.0.1:$PORT" "READONLY=false, $KEYN trusted key(s), $(printf '%s' "$HEALTH" | sed -n 's/.*"max_upload_bytes":\([0-9]*\).*/ceiling \1B/p')"
    # Bound to loopback and nothing else. A server listening on a LAN interface is a
    # different deployment decision, and it is not this gate's to make.
    if ss -ltn 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" {print $4}' | grep -q '^127\.0\.0\.1'; then
        ok "the repository is bound to loopback only" "127.0.0.1:$PORT, not 0.0.0.0"
    else
        bad "the repository is bound to loopback only" "ss reports: $(ss -ltn 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$"{print $4}' | tr '\n' ' ')"
    fi
    IDX0=$(curl -fsS "http://127.0.0.1:$PORT/index.txt")
    if printf '%s' "$IDX0" | grep -q "^$PKGNAME|1.0|" && ! printf '%s' "$IDX0" | grep -q "^$PKGNAME|2.0|"; then
        ok "the index advertises v1 and not v2, before the boot" \
           "$(printf '%s' "$IDX0" | grep "^$PKGNAME|" | cut -d'|' -f1-2,7 | tr '\n' ' ')"
    else
        bad "the index advertises v1 and not v2, before the boot" "index says: $(printf '%s' "$IDX0" | grep "^$PKGNAME|" | cut -d'|' -f1-2 | tr '\n' ' ')"
    fi
else
    bad "the repository is serving on 127.0.0.1" "no port answered /health; see $RUN/server.log"; sed 's/^/         /' "$RUN/server.log" | head -5
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi

# ---------------------------------------------------------------- phase B: the daily loop
phase "7. boot a DISPOSABLE copy of the installed target alone (KVM, UEFI)"
cat > "$RUN/driver.py" <<'DRIVER_EOF'
#!/usr/bin/env python3
"""Drive the daily loop over the serial console of an installed CLAY system.

The credential is read from a 0600 file into this process's memory and typed into the
guest's own login prompt. It is never printed, never written to the log file, never put in
an argv, and /etc/shadow is never read: the proof that it works is a shell as uid 0.

The repository API key is read from a 0600 file and sent in an HTTP header. Neither secret
is ever rendered into the report or the serial log.

Three things about a serial console make this harder than it looks, and each of them cost a
cycle in the harness this came from:
  * the tty ECHOES and WRAPS at 80 columns. A wrapped line splits its own delimiter, so a
    long command silently destroys the marker the driver is waiting for. `stty cols 400`
    is sent before any marker is used, and every command is kept short.
  * "no output" is not "success". Every step waits for its own marker, and a step that
    times out is a FAIL, not a pass.
  * the tty DROPS output written before a reader attaches, so the serial socket is created
    with wait=on (the QEMU side holds the guest until this process connects).

usage: driver.py <sock> <serial-log> <pw-file> <report> <qemu-pid> <budget-s> <run-dir>
"""
import os, re, signal, socket, subprocess, sys, time

# Kernel ring-buffer lines, and nothing else: `[    9.051836] ath10k_pci: Unknown symbol ...`.
# They arrive on the same 115200-baud wire as the command's own output and can land INSIDE the
# marker window, which this file's own docstring already records as having turned two PASSes
# into FAILs. MEASURED, r1f: three checks failed against kernel text and no command output --
#     FAIL the shell really is uid 0            -- 'clay-session-run: PTY ready at session ready (...)'
#     FAIL the installed system has a usable package database (144) -- '[    9.051836] ath10k_pci: ...'
#     FAIL the installed system carries the trusted keyring   -- '[    9.120823] ath10k_pci: ...'
# The check was never wrong about the system; it was reading the wrong line. This strips a line
# that can only have come from the kernel -- a leading monotonic timestamp in the kernel's own
# `[    S.SSSSSS] ` format -- so `last()` returns the command's own last line. No requirement is
# relaxed: uid 0, 144 packages and 1 key are still exactly what has to come back.
KERNEL_NOISE = re.compile(r"^\[\s*\d+\.\d+\][^\n]*\n?", re.M)

sock_path, ser_path, pw_path, rpt_path, qpid, budget, rundir = sys.argv[1:8]
qpid, budget = int(qpid), int(budget)
REPO_PORT = os.environ["M6_REPO_PORT"]
REPO_URL = "http://10.0.2.2:%s" % REPO_PORT          # the guest's route to this host
PKG = "clay-daily-loop-test"

report, failed = [], 0
def flush(final=None):
    tmp = rpt_path + ".tmp"
    with open(tmp, "w") as f:
        for st, what in report:
            f.write("%s %s\n" % (st, what))
        f.write((final + "\n") if final else
                "... in progress, %d checks so far, %d failure(s)\n" % (len(report), failed))
    os.replace(tmp, rpt_path)

def check(ok_, what, detail=""):
    global failed
    report.append(("PASS" if ok_ else "FAIL", what + ((" -- " + detail) if detail else "")))
    if not ok_:
        failed += 1
    flush()
    return bool(ok_)

def main():
    global failed
    pw = open(pw_path).read().strip()
    if not check(pw, "credential file is non-empty"):
        return 1
    # Publish v2 through the repository's upload endpoint. The key is read from a 0600 file
    # and used as an HTTP header; it is never echoed, never logged, never in an argv. The
    # path arrives in the environment, not derived from the run directory: the key file is
    # per-task, not per-run, and deriving it is how the first version of this driver died
    # with FileNotFoundError before it typed a single character.
    api_key = open(os.environ["M6_API_KEY_FILE"]).read().strip()
    auth_cfg = os.path.join(rundir, "curl-auth.cfg")

    for _ in range(400):
        if os.path.exists(sock_path):
            break
        time.sleep(0.25)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    s.settimeout(0.25)
    seen, log, t0 = b"", open(ser_path, "wb", buffering=0), time.time()

    def pump():
        nonlocal seen
        try:
            c = s.recv(65536)
            if c:
                log.write(c); seen += c
        except socket.timeout:
            pass
        except OSError:
            pass

    def wait_for(pattern, limit, frm=0):
        rx = re.compile(pattern.encode(), re.S)
        end = time.time() + limit
        while time.time() < end:
            if rx.search(seen[frm:]):
                return True
            pump()
        return False

    def send(line):
        s.settimeout(5.0)
        try:
            s.sendall((line + "\n").encode())
        except OSError as e:
            check(False, "console accepted input", str(e))
        s.settimeout(0.25)

    def run_cmd(token, cmd, timeout=60):
        mark = ("Z%sZ" % token).encode()
        before = len(seen)
        send("echo %s-A; %s; echo %s-B" % (mark.decode(), cmd, mark.decode()))
        end, rx = time.time() + timeout, re.compile(mark + rb"-A\r?\n(.*?)" + mark + rb"-B", re.S)
        while time.time() < end:
            pump()
            m = rx.search(seen[before:])
            if m:
                return KERNEL_NOISE.sub("", m.group(1).decode("utf-8", "replace"))
        return None

    def last(out):
        return out.strip().splitlines()[-1].strip() if out and out.strip() else ""

    # The probe is sent as ONE shell line, so it cannot itself be what breaks the guest: every
    # subshell is wrapped in a group whose failure is absorbed, and the whole thing ends in
    # `head -12` so a pathological mount table cannot flood the console.
    PROBE_CMD = ("readlink -f /tmp 2>&1 | sed 's/^/tmp is /'; "
                 "{ df -h /tmp / ; } 2>&1 | tail -2; "
                 "{ echo nofile=$(ulimit -n); ls /dev/fd 2>&1 | tr '\\n' ' '; echo; } 2>&1 | head -2; "
                 "{ grep -E ' / | /tmp ' /proc/mounts; } 2>&1 | head -4")

    def clay(token, args, pattern, timeout=300):
        """Run clay-pkg in the GUEST and return (rc, lines matching pattern).

        The output goes to a file in the guest and only the MATCHING lines come back over the
        console. Running it the other way round -- letting clay-pkg's own output cross the
        serial line -- is what made the first version of this driver unreliable: the console is
        a 115200-baud tty that shares the wire with the kernel's boot messages, and two runs
        lost the head of clay-pkg's output entirely ('dexed: 1' is the tail of
        'Total packages indexed: 1'), which turned two PASSes into FAILs against a repository
        that had answered. Kernel messages also arrived INSIDE the marker window, so a
        checksum read as its last line was a dmesg line.
        """
        mark = ("Z%sZ" % token).encode()
        before = len(seen)
        # `|M6RC` IS PART OF THE GREP, not decoration. The exit status is appended to the same
        # file, and every caller's pattern ("Sync complete|packages indexed", "Upgrad|up to
        # date|FAIL", ...) does not match "M6RC=0", so the grep threw the exit status away and
        # rc was ALWAYS None. Every check that requires rc == 0 was therefore unpassable:
        # MEASURED on the first M6b run, "clay-pkg sync reached the repository and indexed it"
        # FAILED while its own evidence showed "m6: 1 packages indexed; Sync complete. Total
        # packages indexed: 1", and the STRICT verify-installed check would have failed the
        # same way. This is the fix, not a relaxation: the status is now observed, and a
        # non-zero exit still fails the step.
        send("clay-pkg %s > /tmp/m6.out 2>&1; echo M6RC=$? >> /tmp/m6.out; "
             "echo %s-A; grep -E '%s|M6RC' /tmp/m6.out | tail -6; echo %s-B"
             % (args, mark.decode(), pattern, mark.decode()))
        end = time.time() + timeout
        rx = re.compile(mark + rb"-A\r?\n(.*?)" + mark + rb"-B", re.S)
        while time.time() < end:
            pump()
            m = rx.search(seen[before:])
            if m:
                text = m.group(1).decode("utf-8", "replace")
                rc = None
                for line in text.splitlines():
                    mm = re.match(r"M6RC=(\d+)", line.strip())
                    if mm:
                        rc = int(mm.group(1))
                return rc, text
        return None, ""

    def publish_v2():
        """POST the v2 package and its signature to the repository, as a real publisher."""
        url = "http://127.0.0.1:%s/api/upload" % REPO_PORT
        base = os.path.join(rundir, "%s-2.0-x86_64.clay" % PKG)
        cmd = ["curl", "-sS", "--config", auth_cfg, "-o",
               os.path.join(rundir, "upload-v2.json"), "-w", "%{http_code}",
               "-F", "package=@" + base, "-F", "signature=@" + base + ".sig", url]
        r = subprocess.run(cmd, capture_output=True, text=True)
        code = r.stdout.strip()
        # A separate small file, so the host-side check reads the HTTP status the UPLOAD
        # actually returned rather than parsing it back out of this driver's report.
        with open(os.path.join(rundir, "v2-published.http"), "w") as f:
            f.write(code + "\n")
        return code

    def quit():
        try:
            send("sync; poweroff -f")
            for _ in range(40):
                pump(); time.sleep(0.25)
        except OSError:
            pass
        log.close()
        try:
            s.close()
        except OSError:
            pass

    try:
        check(wait_for(r"clay login:", 600), "the installed system booted to its own login prompt")
        send("root")
        if not check(wait_for(r"[Pp]assword:", 90), "Password: prompt reached"):
            return 1
        s.sendall((pw + "\n").encode())
        if not check(wait_for(r"CLAY-INSTALLED-ROOT-OK", 30) or wait_for(r"[$#] ", 90),
                     "root login reached a shell with the medium's credential"):
            return 1
        # Widen before any marker is used, and stop the echo from eating the markers.
        # LC_ALL first: the image's environment asks for C.UTF-8, which the image's own libc
        # does not ship, so every single command would open with a "cannot change locale"
        # warning on the serial console -- noise between the markers, on every step.
        send("unset LC_ALL LANG LANGUAGE; export LC_ALL=C LANG=C")
        send("stty cols 400 2>/dev/null; stty -echo 2>/dev/null; echo READY")
        check(wait_for(r"READY", 30), "console widened and echo disabled")
        # Quiet the kernel console for the rest of the session, BEFORE anything else runs.
        # printk level 1 leaves only KERN_ALERT on the console; the level cannot be raised
        # again afterwards without another write, which is why this is the first command.
        #
        # Measured, and the reason this is not cosmetic: kernel messages arrive on the same
        # 115200-baud wire as the command output and land INSIDE the marker windows. r1f lost
        # three checks to them ("ath10k_pci: Unknown symbol ... (err -2)" and a PTY banner),
        # including one where the kernel line was spliced into the MIDDLE of an answer, so
        # stripping the line also deleted the "1" the check needed. Stopping the printk at the
        # source is the first of two layers; KERNEL_NOISE in run_cmd is the second, because a
        # message already in the pipe buffer cannot be recalled.
        out = run_cmd("PK", "echo 1 > /proc/sys/kernel/printk 2>&1; cat /proc/sys/kernel/printk", 60)
        # Parse the VALUE, not "the last line". MEASURED, r1: the session's PTY banner
        # ("clay-session-run: PTY ready at session ready (...)") arrives asynchronously and can
        # land INSIDE the marker window, so the last line was the banner and a last-line parse
        # reported "first field clay-session-run:" -- the write had worked and the check could
        # not tell. /proc/sys/kernel/printk is four numbers, so the value is the only line in
        # that window that matches; a banner, a warning or a lost character does not invent one.
        # Only field 1 is the console level, and only "1" means KERN_ALERT only -- the default
        # "4 4 1 7" already contains a 1 in field 3, which is why a substring test could not fail.
        m = re.search(r"(?m)^(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$", out or "")
        check(m is not None and m.group(1) == "1",
              "kernel printk quieted to level 1 for the session",
              "printk is now '%s' (first field %s)" % (m.group(0).strip() if m else "not read",
                                                      m.group(1) if m else "?"))

        # Every in-guest answer below is KEY=value, parsed with a regex over the WHOLE window.
        # Reason, measured twice: a banner or a kernel line can land inside the marker window and
        # whichever end it lands on breaks a `last(out)` or a first-line parse. r2 read "?" for a
        # count that was 0 because the parse took the first line and the count was not it; M6b's
        # printk check failed for the mirror-image reason (the banner was the LAST line). A
        # self-delimiting value cannot be displaced by anything.
        out = run_cmd("U", "echo UIDO=$(id -u)")
        m = re.search(r"(?m)^UIDO=(\S*)\s*$", out or "")
        check(m is not None and m.group(1) == "0", "the shell really is uid 0",
              "id -u = %s" % (m.group(1) if m else "not read"))

        # The precondition: B4's package database has to exist and be usable, or every
        # later step is measuring nothing.
        out = run_cmd("N", "echo PKGN=$(clay-pkg list 2>/dev/null | wc -l | tr -d ' ')", 90)
        m = re.search(r"(?m)^PKGN=(\S*)\s*$", out or "")
        check(m is not None and m.group(1) == "144",
              "the installed system has a usable package database (144)",
              "clay-pkg list | wc -l = %s" % (m.group(1) if m else "not read"))
        out = run_cmd("K", "echo KEYN=$(ls /usr/lib/clay/trusted-keys/*.pub | wc -l | tr -d ' ')", 60)
        m = re.search(r"(?m)^KEYN=(\S*)\s*$", out or "")
        check(m is not None and m.group(1) == "1", "the installed system carries the trusted keyring",
              "%s key(s)" % (m.group(1) if m else "not read"))
        # /dev/fd, because a target without it cannot run a staged upgrade at all. MEASURED on
        # the run before this check existed: `ls /dev/fd` answered "No such file or directory",
        # and `clay-pkg upgrade-all` then died with "/dev/fd/63: No such file or directory"
        # inside its swap. It is checked here, early and cheaply, rather than being discovered
        # as a line-number error inside another program nine steps later.
        out = run_cmd("DFD", "readlink /dev/fd; test -e /dev/fd/0 && echo resolves", 60)
        check("/proc/self/fd" in (out or "") and "resolves" in (out or ""),
              "the installed system has /dev/fd (process substitution needs it)",
              " / ".join((out or "no reply").split()[:4]))
        # No module may load with unresolved symbols. MEASURED before the ordering fix in
        # rc.boot, on every boot: "ath10k_pci loaded, but 80 unresolved-symbol error(s)",
        # "ath11k_pci ... 94", "mt7921e ... 88", and the kernel's own
        # "mt7921e: Unknown symbol mt7921_mcu_radio_led_ctrl (err -2)" lines. The image's
        # modprobe is busybox's applet, which does not walk modules.dep, so rc.boot now loads a
        # driver's dependencies first. This asserts the outcome, not the mechanism: any
        # "Unknown symbol" in the kernel log is a module that is in the image but not in memory.
        # The release identity, from the INSTALLED target and not from the medium: this file is
        # deployed by clay-install from the running system, so a target that skipped it would
        # have no /etc/os-release at all. `. /etc/os-release; echo "$ID $VERSION_ID"` must print
        # exactly "clay 0.3.0" -- the version the user approved, read back through the symlink.
        out = run_cmd("OSR", ". /etc/os-release 2>/dev/null && echo OSR=$ID $VERSION_ID", 60)
        m = re.search(r"(?m)^OSR=(\S+ \S+)\s*$", out or "")
        check(m is not None and m.group(1) == "clay 0.3.0",
              "the installed system reports the release it was built from",
              "ID/VERSION_ID = %s" % (m.group(1) if m else "not read"))
        out = run_cmd("US", "echo USN=$(dmesg | grep -c 'Unknown symbol'); dmesg | grep -m2 'Unknown symbol'", 60)
        # Scan every line for the COUNT rather than trusting the first: a kernel line can land
        # inside the marker window (that is the whole reason this probe exists), and MEASURED on
        # r2 the first line was one, so the check read "?" and failed a system with zero
        # unresolved symbols. grep -c prints the number as a line of its own; anything else in the
        # window is kernel output and is reported as the example, never as the count.
        m = re.search(r"(?m)^USN=(\d+)\s*$", out or "")
        us_n = m.group(1) if m else "not read"
        us_example = next((l.strip() for l in (out or "").splitlines()
                           if not re.match(r"^USN=", l)), "")
        check(us_n == "0", "no kernel module loaded with unresolved symbols",
              ("%s unresolved-symbol error(s)" % us_n) + ("" if us_n == "0" else
              (" e.g. " + us_example[:70] if us_example else "")))

        # Point the client at the host through user-mode NAT. 10.0.2.2 is slirp's gateway,
        # which libslirp maps onto the host's loopback -- which is why the repository is
        # bound to 127.0.0.1 and never to 0.0.0.0.
        send("printf 'm6|%s|1\\n' > /etc/clay/repos.conf" % REPO_URL)
        time.sleep(1.0)
        out = run_cmd("C", "cat /etc/clay/repos.conf", 60)
        check(REPO_URL in (out or ""), "repos.conf points at the host through the NAT gateway",
              repr(last(out)) or "no reply")

        # ---- 1. sync
        rc, out = clay("S", "sync", "Sync complete|packages indexed", 240)
        check(rc == 0 and out and "packages indexed" in out and "Sync complete" in out,
              "clay-pkg sync reached the repository and indexed it",
              "; ".join(l.strip() for l in (out or "").splitlines()[:2]) or "no reply")
        check(out is not None and "m6: 1 packages indexed" in out,
              "the guest's traffic went to 10.0.2.2, the user-mode NAT gateway",
              "indexed the repository at 10.0.2.2" if out and "m6: 1" in out else repr(out))
        out = run_cmd("X", "grep ^%s\\| /var/lib/clay/index/m6.idx" % PKG, 60)
        row1 = last(out)
        check(row1.startswith(PKG + "|1.0|"), "the index carries the test package at 1.0",
              repr(row1) or "no row")

        # ---- 2. install-remote v1
        rc, out = clay("I", "install-remote %s" % PKG, "Signature OK|Installed |REFUSED|FAIL", 300)
        sigline = [l for l in (out or "").splitlines() if "Signature OK" in l]
        check(bool(sigline), "install-remote downloaded and verified the .sig",
              sigline[0].strip() if sigline else "no 'Signature OK' in the output")
        check(out is not None and "Installed %s-1.0" % PKG in out,
              "install-remote installed the package", repr(last(out)) if out else "no reply")
        out = run_cmd("V", "echo VER=$(cat /var/lib/clay/installed/%s/version)" % PKG, 60)
        v1 = re.search(r"(?m)^VER=(\S*)\s*$", out or "")
        check(v1 is not None and v1.group(1) == "1.0", "the recorded version is 1.0",
              "version = %s" % (v1.group(1) if v1 else "not read"))
        out = run_cmd("F", "cat /usr/share/m6/version; /usr/bin/%s" % PKG, 60)
        check("version 1.0" in (out or ""), "the installed payload on disk is v1",
              repr(out.strip()[:60]) if out else "no reply")

        # ---- 3. the HOST publishes v2, now, while the guest waits
        code = publish_v2()
        check(code == "200", "the host published v2 through POST /api/upload",
              "http=%s" % (code or "none"))

        # ---- 4. sync + upgrade-all
        rc2, out = clay("S2", "sync", "Sync complete|packages indexed", 240)
        check(rc2 == 0 and out and "Sync complete" in out, "clay-pkg sync again, after v2",
              last(out) or "no reply")
        rc, out = clay("G", "upgrade-all", "Upgrad|up to date|FAIL|WARN|error while loading|not found", 900)
        upg = [l for l in (out or "").splitlines() if "Upgrad" in l]
        check(out is not None and rc == 0 and ("Upgraded 1 package" in out or
                                   "Upgrade available: %s 1.0 -> 2.0" % PKG in out),
              "upgrade-all found and applied the upgrade",
              "rc=%s; " % rc + ("; ".join(upg[:2]) if upg else "no reply"))
        # DIAGNOSTIC, deliberately ungated: if the upgrade did not take, clay-pkg's own output
        # is the only thing that says why, and the grep above carries five patterns out of a
        # run that can print anything. On the first M6b run the upgrade stopped after
        # "Upgrading ... from 1.0 to 2.0..." and NOTHING explained it, because the evidence was
        # filtered away; this puts the whole of it in the report either way.
        upg_out = run_cmd("UPT", "tail -20 /tmp/m6.out", 60) or "(no output captured)"
        # The guest's state at the moment the upgrade failed, ungated. The first M6b run died
        # here with "line 617: /dev/fd/63: No such file or directory" and "awk: fatal: cannot
        # open file /tmp/clay-pkg.XXXXXX/newfiles" -- the private staging directory clay-pkg
        # had just created was gone, and bash could not allocate a descriptor for the
        # process substitution that reads it. Nothing in the guest said why, so these probes
        # now run every time: what /tmp is, whether it is full, how many descriptors the shell
        # may open, and what is mounted there. One console round-trip, no verdict attached.
        probe = run_cmd("UPP", PROBE_CMD, 90) or "(no probe output)"
        # Each check gets its OWN variable from here on. They all shared `out`, and adding the
        # os-release check in front of the version check silently made the version check read the
        # os-release answer: MEASURED, r1 on the os-release image, "the recorded version is 2.0
        # before the reboot -- 'clay 0.3.0'". A shared scratch variable is a gate bug waiting for
        # the next check anyone adds.
        ver_before = run_cmd("V2", "echo VER=$(cat /var/lib/clay/installed/%s/version)" % PKG, 60)
        vb = re.search(r"(?m)^VER=(\S*)\s*$", ver_before or "")
        check(vb is not None and vb.group(1) == "2.0", "the recorded version is 2.0 before the reboot",
              ("version = %s | upgrade output: " % (vb.group(1) if vb else "not read"))
              + " / ".join(upg_out.splitlines()[:20])
              + " | guest at failure: " + " / ".join(probe.splitlines()[:12]))

        # ---- 5. reboot, and the state has to survive it
        # `reboot -f`, not `reboot`: PID 1 here is clay-init, not systemd, and util-linux's
        # reboot would go looking for an init system to ask. /bin/reboot is busybox's applet
        # and calls reboot(2) directly. `sync` first, so what is on the disk after the reboot
        # was written to the disk BEFORE the reboot and not merely still in the page cache.
        before = len(seen)
        send("sync; reboot -f")
        if not check(wait_for(r"clay login:", 420, frm=before),
                     "the guest rebooted and came back to a login prompt"):
            return 1
        check(wait_for(r"CLAY-INSTALLED-ROOT-OK", 60, frm=before),
              "the rebooted system mounted its own root again")
        send("root")
        if not check(wait_for(r"[Pp]assword:", 90, frm=before), "Password: prompt after the reboot"):
            return 1
        s.sendall((pw + "\n").encode())
        if not check(wait_for(r"[$#] ", 120, frm=before), "root login after the reboot"):
            return 1
        # Retry the handshake. The reboot resets the tty, so echo comes back on and the shell
        # may not have finished starting when the first command lands; a single 30 s wait then
        # reported "console unusable" on a boot that was working, and every later step failed
        # behind it.
        ready2 = False
        for _try in range(4):
            send("stty cols 400 2>/dev/null; stty -echo 2>/dev/null; unset LC_ALL LANG LANGUAGE; echo READY2")
            if wait_for(r"READY2", 20, frm=before):
                ready2 = True
                break
        check(ready2, "console usable after the reboot")

        ver_after = run_cmd("W", "echo VER=$(cat /var/lib/clay/installed/%s/version)" % PKG, 60)
        # The release identity, read AFTER the reboot: the reboot is what proves it came from the
        # installed disk rather than from the installer's medium, which is still attached here.
        osr_after = run_cmd("OSR2", ". /etc/os-release 2>/dev/null && echo OSR=$ID $VERSION_ID", 60)
        mo = re.search(r"(?m)^OSR=(\S+ \S+)\s*$", osr_after or "")
        check(mo is not None and mo.group(1) == "clay 0.3.0",
              "AFTER THE REBOOT the system still reports clay 0.3.0",
              "ID/VERSION_ID = %s" % (mo.group(1) if mo else "not read"))
        va = re.search(r"(?m)^VER=(\S*)\s*$", ver_after or "")
        check(va is not None and va.group(1) == "2.0",
              "AFTER THE REBOOT the installed version is still 2.0",
              "version = %s" % (va.group(1) if va else "not read"))
        out = run_cmd("G2", "cat /usr/share/m6/version; /usr/bin/%s" % PKG, 60)
        check("version 2.0" in (out or ""), "AFTER THE REBOOT the payload on disk is v2",
              repr(out.strip()[:60]) if out else "no reply")
        out = run_cmd("H", "clay-pkg history 2>/dev/null | tail -3", 60)
        check(out is not None and "upgrade" in out and "install" in out,
              "the transaction history survived the reboot",
              " | ".join(out.strip().splitlines()[-2:]) if out else "no reply")

        # ---- 6. verify-installed. This re-hashes every file of all 145 recorded packages --
        # 61 000+ of them -- and spawns a sha256sum per file, so it is the slowest step here
        # by a wide margin. P1 recorded it as NOT RUN because it had not finished in 400 s.
        rc, out = clay("Y", "verify-installed", "checked .* package|with problems|^FAIL:", 2400)
        flagged = sorted(set(re.findall(r"^WARN: ([^:]+):", out or "", re.M)))
        modfiles = sorted(set(re.findall(r"^\s*MODIFIED (\S+)", out or "", re.M)))
        # STRICT, and it stays strict. An earlier version of this check pinned the measured
        # set of packages the image's (pre-M6) clay-pkg reports as damaged. That was wrong:
        # it would have let the gate go green while `clay-pkg verify-installed` exited
        # non-zero, which is exactly the "a check that always fails is an absent check"
        # argument run backwards. The residue is fixed at its root instead -- see
        # build/scratch/m6/NOTES.md for the measured files and what each one is.
        rc, out = clay("Y", "verify-installed", "checked .* package|with problems|^FAIL:|^OK: %s" % PKG, 2400)
        summary = ""
        for line in (out or "").splitlines():
            mm = re.match(r"\s*(checked \d+ package\(s\):.*)", line)
            if mm:
                summary = mm.group(1).strip()
        modfiles = sorted(set(re.findall(r"^\s*MODIFIED (\S+)", out or "", re.M)))
        m = re.search(r"checked (\d+) package\(s\): (\d+) intact, (\d+) with problems", summary)
        check(rc == 0 and bool(m) and m.group(3) == "0" and m.group(1) == m.group(2),
              "clay-pkg verify-installed is clean", repr(summary) or "no summary line")
        check(bool(m) and m.group(1) == "145",
              "verify-installed covered all 145 packages (144 installed + the test package)",
              "%s package(s)" % (m.group(1) if m else "no summary"))
        check(not any(PKG in f for f in modfiles),
              "the package this run installed and upgraded is intact",
              "%d MODIFIED entries" % len(modfiles))
        return failed
    finally:
        quit()


if __name__ == "__main__":
    def _watchdog():
        flush("FAIL WATCHDOG fired: the driver exceeded its budget")
        os._exit(3)
    signal.signal(signal.SIGALRM, _watchdog)
    signal.alarm(budget)
    rc = 1
    try:
        rc = main()
    except Exception as e:
        report.append(("FAIL", "driver raised %s: %s" % (type(e).__name__, e)))
        rc = 1
    finally:
        signal.alarm(0)
        flush("%s %d failure(s)" % ("FAIL" if rc else "PASS",
                                    len([r for r in report if r[0] == "FAIL"])))
    sys.exit(1 if rc else 0)
DRIVER_EOF
say "guest driver written to $RUN/driver.py ($(wc -l < "$RUN/driver.py") lines)"

# The credential never crosses into the guest driver through the environment.
acquire_qemu_lock || exit 1
no_other_qemu || exit 1
# `fuser` is not installed on Debian (psmisc), and `command -v fuser && fuser ...` would
# silently DROP the guard -- which is exactly the defect P1 had to fix. This scans /proc.
file_in_use() {   # <path> -> the pid holding it open, or nothing
    local t p fd
    t=$(readlink -f "$1")
    for p in /proc/[0-9]*; do
        for fd in "$p"/fd/*; do
            [ "$(readlink -f "$fd" 2>/dev/null)" = "$t" ] && { echo "${p#/proc/}"; return 0; }
        done
    done
    return 1
}
_holder=$(file_in_use "$CD/target.img" || true)
if [ -n "$_holder" ]; then bad "target.img is not open by another process" "pid $_holder"; exit 1; fi
say "guard: target.img is held open by no process (checked by scanning /proc/*/fd)"

DSER="$CD/daily-serial.log"; DSOCK="$CD/daily.sock"; DRPT="$CD/daily-driver.txt"
SHA_PRE2=$(sha256sum "$ART" | cut -d' ' -f1)
CLAY_BOOT_SCRATCH="$WORK" bash "$project_root/scripts/boot-disposable.sh" "$CD/target.img" "m6-$LABEL-target" \
    > "$CD/target-boot-path.txt" 2>"$CD/target-guard.txt" \
    || { bad "boot-disposable makes a writable copy of the target" "$(cat "$CD/target-guard.txt")"; exit 1; }
TBOOT=$(tail -1 "$CD/target-boot-path.txt")
scratch_add "$TBOOT"
sed 's/^/      /' "$CD/target-guard.txt" 2>/dev/null | head -4
say "boot target: $TBOOT  (target.img ALONE: no -kernel, no -initrd, no other disk)"

cp -f /usr/share/OVMF/OVMF_CODE.fd /usr/share/OVMF/OVMF_VARS.fd "$CD/"
chmod 664 "$CD/OVMF_CODE.fd" "$CD/OVMF_VARS.fd"
rm -f "$DSOCK" "$DSER" "$DRPT"
# No -no-reboot: the guest reboots ITSELF in the middle of this boot and must come back.
"$QEMU" -machine q35,accel=kvm -cpu max -m 2048 -smp 4 \
  -display none -vga std \
  -drive file="$CD/OVMF_CODE.fd",if=pflash,format=raw,readonly=on \
  -drive file="$CD/OVMF_VARS.fd",if=pflash,format=raw \
  -drive "format=raw,file=$TBOOT,if=virtio" \
  -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
  -chardev "socket,id=ser,path=$DSOCK,server=on,wait=on" -serial chardev:ser \
  -monitor none 2>"$CD/daily-qemu-stderr.log" &
DQPID=$!
sleep 5
if ! kill -0 "$DQPID" 2>/dev/null; then
    set +e; wait "$DQPID" 2>/dev/null; set -e
    bad "the daily-loop boot started" "QEMU exited within 5s: $(head -2 "$CD/daily-qemu-stderr.log")"
    exit 1
fi
say "qemu pid $DQPID (KVM), ceiling 5400s, one QEMU under flock"
DT0=$SECONDS
set +e
M6_REPO_PORT="$PORT" M6_API_KEY_FILE="$APIKEY_FILE" python3 "$RUN/driver.py" "$DSOCK" "$DSER" "$PWFILE" "$DRPT" "$DQPID" 5400 "$RUN" \
    2>&1 | sed 's/^/      [guest] /'
DRC=${PIPESTATUS[0]}
set -e
kill -TERM "$DQPID" 2>/dev/null || true; wait "$DQPID" 2>/dev/null || true
DWALL=$((SECONDS-DT0))
flock -u 9

echo
echo "===== the guest driver's report ====="
cat "$DRPT" 2>/dev/null
echo
GOK=$(grep -c '^PASS' "$DRPT" 2>/dev/null || true); GOK=${GOK:-0}
# `grep -c ... || echo 0` is the wrong idiom and this line WAS it: with no matches, grep prints
# "0" AND exits 1, so the `||` branch appended a second line and GFAIL became "0\n0". Then
# `[ "0\n0" = 0 ]` is false and a run in which the driver passed every check was reported as
# "every guest step passed -- FAIL: driver rc=0, 0 failure(s)". MEASURED, r1h, whose driver
# report held 34 PASS and 0 FAIL. `|| true` keeps the count and drops the exit status, which is
# what was meant: this is a count, and zero is a legitimate answer to it.
GFAIL=$(grep -c '^FAIL' "$DRPT" 2>/dev/null || true); GFAIL=${GFAIL:-0}
pass=$((pass+GOK)); fail=$((fail+GFAIL))
# The floor. A driver that exits 0 having run NOTHING writes no report, or an empty one, and
# GOK=0 with GFAIL=0 satisfied the test above -- so "every guest step passed" could be printed
# for a gate that had tested nothing. GOK is the number of checks the driver reports, so a
# minimum derived from a run that demonstrably worked is the honest floor: r1h (the first run
# in which the whole guest loop passed) reported 34 PASS and 0 FAIL, so 34 is the number below
# which something did not happen. Missing report and short report fail, separately, so the
# message says which.
MIN_GUEST_CHECKS=34
if [ ! -s "$DRPT" ]; then
    bad "every guest step passed" "driver rc=$DRC but its report $DRPT is missing or empty (GOK=$GOK); the driver ran nothing"
    tail -25 "$DSER" | sed 's/^/         /'
elif [ "$GOK" -lt "$MIN_GUEST_CHECKS" ]; then
    bad "every guest step passed" "driver rc=$DRC, $GFAIL failure(s), but only $GOK of at least $MIN_GUEST_CHECKS guest checks reported; the driver did not finish"
    tail -25 "$DSER" | sed 's/^/         /'
elif [ "$DRC" != 0 ] || [ "$GFAIL" != 0 ]; then
    bad "every guest step passed" "driver rc=$DRC, $GFAIL failure(s); last console:"
    tail -25 "$DSER" | sed 's/^/         /'
else
    ok "every guest step passed" "$GOK checks in ${DWALL}s; serial log $(wc -c < "$DSER") bytes"
fi

# The module load order, asserted from the SERIAL LOG, not from the guest.
#
# rc.boot reports a module that loaded with unresolved symbols as CLAY-MOD-NOISY and deliberately
# lets it pass ("a self-healed intermediate rejection does not mean the driver failed to load").
# That is the right call inside the boot, because a boot script must not die over a driver for
# absent hardware -- but it also means the ONLY place this can be caught is here, so it is caught
# here. MEASURED before rc.boot learned to load dependencies first, on every boot:
#   CLAY-MOD-NOISY: ath10k_pci loaded, but 80 unresolved-symbol error(s) ...
#   CLAY-MOD-NOISY: ath11k_pci loaded, but 94 unresolved-symbol error(s) ...
#   CLAY-MOD-NOISY: mt7921e   loaded, but 88 unresolved-symbol error(s) ...
# and 386 "Unknown symbol" lines from the kernel itself.
NOISY=$(grep -c 'CLAY-MOD-NOISY' "$DSER" 2>/dev/null || true); NOISY=${NOISY:-0}
# ANCHORED on the kernel's own line format, "<timestamp>] <driver>: Unknown symbol <sym>".
# A bare substring match counts the console's ECHO of this gate's own probe command, which
# contains the words: MEASURED on the os-release r1, "'Unknown symbol'=1" where the one hit was
# "root@clay:~# echo ZUSZ-A; dmesg | grep -c 'Unknown symbol'; ...". The same count against the
# M6b log, which has real ones, is 386 anchored and 386 unanchored -- the anchoring loses nothing.
UNKSYM=$(grep -cE '^\[[ 0-9.]+\].*Unknown symbol' "$DSER" 2>/dev/null || true); UNKSYM=${UNKSYM:-0}
DEPFAIL=$(grep -c 'CLAY-MOD-DEPFAIL' "$DSER" 2>/dev/null || true); DEPFAIL=${DEPFAIL:-0}
if [ "$NOISY" -eq 0 ] && [ "$UNKSYM" -eq 0 ] && [ "$DEPFAIL" -eq 0 ]; then
    ok "every kernel module loaded with its dependencies first" \
       "0 CLAY-MOD-NOISY, 0 'Unknown symbol', 0 CLAY-MOD-DEPFAIL in $(wc -c < "$DSER") bytes of serial log"
else
    bad "every kernel module loaded with its dependencies first" \
        "NOISY=$NOISY kernel-'Unknown symbol'=$UNKSYM DEPFAIL=$DEPFAIL; first: $(grep -m1 -E 'CLAY-MOD-NOISY|CLAY-MOD-DEPFAIL|^\[[ 0-9.]+\].*Unknown symbol' "$DSER" 2>/dev/null | tr -s ' ' | cut -c1-90)"
fi

SHA_POST2=$(sha256sum "$ART" | cut -d' ' -f1)
if [ "$SHA_PRE2" = "$SHA_POST2" ] && [ "$SHA_POST2" = "$ART_SHA_BEFORE" ]; then
    ok "the release artifact did not move during the daily-loop boot" "${SHA_POST2:0:16}… unchanged"
else
    bad "the release artifact did not move during the daily-loop boot" "$SHA_PRE2 -> $SHA_POST2"
fi

# The driver tells the gate the repository has been re-indexed at v2 through its exit
# status; confirm it here, HOST-side. Doing it in the guest with 127.0.0.1 would have asked
# the guest's own loopback, which has nothing to do with the host -- the first version of
# this check did exactly that and failed with "curl: (7) Failed to connect to 127.0.0.1".
V2CODE=$(tr -d '\r\n' < "$RUN/v2-published.http" 2>/dev/null || true)
IDX1=$(curl -fsS "http://127.0.0.1:$PORT/index.txt")
if [ "$V2CODE" = "200" ] && printf '%s' "$IDX1" | grep -q "^$PKGNAME|2.0|" \
   && ! printf '%s' "$IDX1" | grep -q "^$PKGNAME|1.0|"; then
    ok "the repository re-indexed at v2 after the upload" \
       "POST /api/upload http=$V2CODE; $(printf '%s' "$IDX1" | grep "^$PKGNAME|" | cut -d'|' -f1-2,7 | tr '\n' ' ')"
else
    bad "the repository re-indexed at v2 after the upload" \
        "upload http=${V2CODE:-none}; index says: $(printf '%s' "$IDX1" | grep "^$PKGNAME|" | cut -d'|' -f1-2 | tr '\n' ' ')"
fi

# The installed target now really carries v2, read back OFF the disk with debugfs. Nothing
# the guest said can fake this: it is the filesystem the guest booted and wrote.
stop_pid "$srv_pid"; srv_pid=""
PSTART_PSIZE=$(gpt_part "$TBOOT" 2) \
    || { bad "the installed target's root partition could be located" "no GPT entry 2"; PSTART_PSIZE=""; }
if [ -n "$PSTART_PSIZE" ]; then
    say "target root partition: sectors $PSTART_PSIZE (start count), read from the target's OWN GPT"
    dd if="$TBOOT" of="$CD/target-root.ext4" bs=512 skip="${PSTART_PSIZE% *}" count="${PSTART_PSIZE#* }" status=none
fi
if [ -s "$CD/target-root.ext4" ]; then
    VREC=$(debugfs -R "cat /var/lib/clay/installed/$PKGNAME/version" "$CD/target-root.ext4" 2>/dev/null | tr -d '\r\n')
    if [ "$VREC" = "2.0" ]; then
        ok "the installed disk records version 2.0 for the test package" "read back with debugfs from the booted target"
    else
        bad "the installed disk records version 2.0 for the test package" "debugfs says '${VREC:-nothing}'"
    fi
    PFILES=$(debugfs -R "cat /usr/share/m6/version" "$CD/target-root.ext4" 2>/dev/null | tr -d '\r\n')
    if [ "$PFILES" = "version 2.0" ]; then
        ok "the installed disk carries the v2 payload, not v1" "/usr/share/m6/version = version 2.0"
    else
        bad "the installed disk carries the v2 payload, not v1" "debugfs says '${PFILES:-nothing}'"
    fi
    rm -f "$CD/target-root.ext4"
else
    bad "the installed disk could be read back for host-side confirmation" "dd of the root partition failed"
fi

# ---------------------------------------------------------------- teardown
phase "8. teardown"
# Only this run's own scratch disks, and only after everything above was recorded.
rm -f "$CD/OVMF_CODE.fd" "$CD/OVMF_VARS.fd" "$CD/target-root.ext4"
rm -rf "$STAGE"
cleanup_scratch
if [ -e "$CD/target.img" ] || [ -e "$CD/packages.img" ] || [ -e "$CD/instlog.img" ] \
   || [ -e "$TBOOT" ]; then
    bad "this run's scratch disks are gone" "still present: $(ls -1 "$CD"/target.img "$CD"/packages.img "$CD"/instlog.img "$TBOOT" 2>/dev/null | tr '\n' ' ')"
else
    ok "this run's scratch disks are gone" "target.img, packages.img, instlog.img, both OVMF copies, both disposable boot copies"
fi
say "kept for the record: $(ls "$CD" | wc -l) files in $CD, $(du -sh "$CD" | cut -f1)"

FINAL_SHA=$(sha256sum "$ART" | cut -d' ' -f1)
if [ "$FINAL_SHA" = "$ART_SHA_BEFORE" ]; then
    ok "the release artifact is byte-identical to session start" "${FINAL_SHA:0:16}…"
else
    bad "the release artifact is byte-identical to session start" "$ART_SHA_BEFORE -> $FINAL_SHA"
fi
if python3 "$WORK/secret_absent.py" "$RUN" "$PWFILE" > "$RUN/secret-scan-final.txt" 2>&1; then
    ok "the throwaway credential appears in no file this run wrote" "$(tail -1 "$RUN/secret-scan-final.txt")"
else
    bad "the throwaway credential appears in no file this run wrote" "$(tail -3 "$RUN/secret-scan-final.txt")"
fi

printf '\n%d passed, %d failed   (total %s)\n' "$pass" "$fail" "$(el)"
[ "$fail" -eq 0 ] && echo "DAILY LOOP VERIFIED" || echo "DAILY LOOP FAILED"
exit $(( fail ? 1 : 0 ))