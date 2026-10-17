#!/usr/bin/env bash
# Phase 2, milestone 2: minimal, functional /etc for the target rootfs.
# Config files are embedded here so the state is fully reproducible.
#
# Run from any directory (after scripts/init-rootfs.sh):
#   bash scripts/init-etc.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sysroot="$project_root/toolchain"
bwrap=$(command -v bwrap) || { echo 'ERROR: bwrap not found' >&2; exit 1; }
tgt="x86_64-clay-linux-gnu"

[[ -d "$rootfs/usr" ]] || { echo 'ERROR: run scripts/init-rootfs.sh first' >&2; exit 1; }

# Phase 8: real accounts — root + the first non-root user "clay" (uid/
# gid 1000, wheel).
#
# NEITHER ACCOUNT HAS A PASSWORD. Both are locked in /etc/shadow (see the comment there);
# the administrator credential is set by clay-install on the installed root. A release
# configuration must not ship a working credential, and this repository used to publish
# one in plain sight. See docs/privilege-model.md.
# GECOS keeps the historical one-word pattern.
cat > "$rootfs/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
clay:x:1000:1000:clay:/home/clay:/bin/sh
EOF

# /etc/group. Note the member lists: from Phase 14 Step 3 the desktop session no
# longer runs as root, so `clay` is in the three device groups it needs. The
# numbers are the conventional ones (input 104, video 39, audio 63) so that
# anything which hardcodes them -- a udev rule, a third-party package -- agrees
# with /etc/group instead of silently creating a second, different group.
#
#   input  the seatd socket. seatd runs as root and OPENS the input devices on
#          the compositor's behalf, passing the fd across, so the session needs
#          no device access at all -- but it must be able to *connect* to
#          /run/seatd.sock, and connecting to a unix socket requires WRITE
#          permission on the socket inode. seatd creates it mode 0770 owned by
#          (-u uid, -g gid), so `input` membership is what grants exactly that
#          and nothing more. Making the socket world-writable instead would hand
#          every local user the keyboard and mouse.
#   video  the DRM render/card nodes, which wlroots opens through libseat but
#          which udev still has to hand out to the right group.
#   audio  /dev/snd/*. PipeWire is the one component that does NOT go through
#          seatd: libasound opens the PCM nodes itself, so this is the one place
#          the unprivileged session genuinely needs real device permissions.
#   tty    /dev/ptmx. Added in Phase 16 Step 2, and it is the one that has to be
#          named, because the device does not look like it needs a group.
#
# The kernel mounts devpts with ptmxmode=666, so /dev/ptmx reads as world-writable and
# the obvious conclusion is that PTY allocation needs no privileges at all. That is true
# of the MODE and false here, because devtmpfs creates the node itself:
#
#     devpts on /dev/pts type devpts (rw,relatime,gid=5,mode=620,ptmxmode=666)
#     crw--w---- 1 root tty 5, 2 /dev/ptmx
#
# gid=5 is tty, and devtmpfs applies it to the node, so the effective mode is 0620
# root:tty and the ptmxmode in the mount options governs only the pts slave
# multiplexer inside /dev/pts. Membership of tty is therefore what decides whether a
# process can open /dev/ptmx.
#
# The cost of getting this wrong is total and silent for the whole desktop: foot dies
# with "err: terminal.c:1195: failed to open PTY: Permission denied", and so does
# `script`, and so does anything else that wants a pseudo-terminal. Nothing crashes, the
# compositor runs, swaybar runs, and a terminal simply never opens. It was found in
# Phase 16 Step 2 by running the terminal emulator, which is the only way to find it.
cat > "$rootfs/etc/group" <<'EOF'
root:x:0:
bin:x:1:
daemon:x:2:
sys:x:3:
adm:x:4:
tty:x:5:clay
disk:x:6:
lp:x:7:
mem:x:8:
kmem:x:9:
wheel:x:10:clay
cdrom:x:11:
dialout:x:18:
video:x:39:clay
audio:x:63:clay
usb:x:43:
input:x:104:clay
utmp:x:22:
users:x:100:
render:x:993:clay
clay:x:1000:
nogroup:x:65534:
EOF

# /etc/shadow — the password database. Mode 600 and root-owned in the image
# (mke2fs inside the chroot userns records everything as root), so the clay
# user cannot read it; setuid login/passwd (euid 0) can.
#
# BOTH ACCOUNTS ARE LOCKED. This is the remediation for the credential finding, and the
# previous contents of this file were the finding:
#
#     root:$6$CLAYSALT$H2IoN1ax...
#     clay:$6$CLAYUSR1$sQC49fru...
#
# Two different hashes, two different salts -- so the security audit's "shared root
# password" was imprecise -- but BOTH derived from the plaintext "clay", published in this
# project's own documentation together with the openssl passwd invocation that produced
# them. Anyone who read the repository had the credential for every CLAY system built from
# it. A published plaintext is not a weak configuration, it is the absence of one.
#
# A LOCKED ACCOUNT IS NOT A MISSING PASSWORD, and the difference is the whole point:
#
#     `!`      an impossible hash. `login` refuses it, and so does `passwd -u`, so the
#              account cannot be reached by guessing, by an empty password, or by any
#              tool that tries to unlock it.
#     (empty)  an EMPTY hash field, which on most shadow implementations means "no
#              password required" -- i.e. the account is WIDE OPEN. Writing an empty field
#              while intending to disable the account is one of the oldest ways to produce
#              an authentication bypass, and `!` exists precisely to avoid it.
#
# VERIFIED rather than asserted: scripts/verify-privilege-model.sh re-derives a hash for
# each documented password and checks that neither stored value matches, so a future edit
# that reintroduces a real hash fails the build instead of shipping.
#
# The administrator credential is set by clay-install on the INSTALLED root, never here.
# The image is a medium, not a system: it must not carry a way in.
cat > "$rootfs/etc/shadow" <<'EOF'
root:!:20719:0:99999:7:::
clay:!:20719:0:99999:7:::
EOF
chmod 600 "$rootfs/etc/shadow"

# /etc/gshadow — group passwords/administrators (seeded `*` = locked; the
# wheel entry carries clay). useradd/groupadd update this alongside /etc/group.
cat > "$rootfs/etc/gshadow" <<'EOF'
root:*::
bin:*::
daemon:*::
sys:*::
adm:*::
tty:*::
disk:*::
lp:*::
mem:*::
kmem:*::
wheel:*::clay
cdrom:*::
dialout:*::
video:*::
audio:*::
usb:*::
utmp:*::
users:*::
clay:*::
nogroup:*::
EOF
chmod 600 "$rootfs/etc/gshadow"

cat > "$rootfs/etc/nsswitch.conf" <<'EOF'
passwd: files
group: files
shadow: files
hosts: files dns
networks: files dns
protocols: files
services: files
ethers: files
rpc: files
EOF

cat > "$rootfs/etc/hosts" <<'EOF'
127.0.0.1   localhost
::1         localhost ip6-localhost ip6-loopback
EOF

cat > "$rootfs/etc/fstab" <<'EOF'
# CLAY fstab — mounts for chroot/QEMU bring-up
proc      /proc   proc      nosuid,noexec,nodev 0 0
sysfs     /sys    sysfs     nosuid,noexec,nodev 0 0
devtmpfs  /dev    devtmpfs  nosuid              0 0
devpts    /dev/pts devpts   gid=5,mode=620      0 0
tmpfs     /dev/shm tmpfs    nosuid,nodev        0 0
tmpfs     /run    tmpfs     nosuid,nodev,mode=755 0 0
EOF

cat > "$rootfs/etc/resolv.conf" <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

cat > "$rootfs/etc/ld.so.conf" <<'EOF'
/usr/lib64
/usr/lib
EOF

cat > "$rootfs/etc/profile" <<'EOF'
# CLAY system profile
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"
export PS1='\u@\h:\w\$ '
# UTF-8 locale. mkunion.sh compiles en_US.UTF-8 and C.UTF-8 into glibc's
# LOCALEDIR, which for CLAY is $libdir/locale = /usr/lib64/locale (merged-usr,
# libdir=/usr/lib64 -- NOT the conventional /usr/lib/locale). Without it
# setlocale() can only return the built-in "C" locale, and a graphical session
# needs a real UTF-8 one (foot refuses to start under "C": "'C' is not a UTF-8
# locale, and failed to find a fallback"). Fall back to C.UTF-8 if en_US is
# somehow absent, so the session still has UTF-8 semantics rather than silently
# degrading to ASCII. Both live in the same locale-archive, so testing for the
# uncompiled archive is not enough -- probe for the loader's own view instead.
if locale -a 2>/dev/null | grep -qx "en_US.utf8"; then
    export LANG=en_US.UTF-8
else
    export LANG=C.UTF-8
fi
export LC_ALL=$LANG
umask 022
EOF

cat > "$rootfs/etc/hostname" <<'EOF'
clay
EOF

# --- Phase 8: shadow-utils configuration ---------------------------------------
# login.defs — account policy for shadow (login/su/useradd/passwd...). Minimals
# mirror the seeded shadow rows; CREATE_HOME + USERGROUPS_ENAB make useradd
# give new users a home and a matching default group.
cat > "$rootfs/etc/login.defs" <<'EOF'
# CLAY login.defs (shadow 4.20.2) — accounts policy
MAIL_DIR        /var/mail
PASS_MAX_DAYS   99999
PASS_MIN_DAYS   0
PASS_WARN_AGE   7
UID_MIN         1000
UID_MAX         60000
SYS_UID_MIN     201
SYS_UID_MAX     999
GID_MIN         1000
GID_MAX         60000
SYS_GID_MIN     201
SYS_GID_MAX     999
CREATE_HOME     yes
USERGROUPS_ENAB yes
ENCRYPT_METHOD  SHA512
EOF

# shells — the valid shells login(1) accepts for interactive users.
cat > "$rootfs/etc/shells" <<'EOF'
/bin/sh
EOF

# securetty — which ttys root may log in on. The QEMU serial console (ttyS0)
# is the dev path in this phase; the built-in console + tty1 are conventional.
cat > "$rootfs/etc/securetty" <<'EOF'
console
ttyS0
tty1
tty2
tty3
EOF

# default/useradd — defaults when adding users (mirrors login.defs ranges).
mkdir -p "$rootfs/etc/default"
cat > "$rootfs/etc/default/useradd" <<'EOF'
GROUP=100
HOME=/home
INACTIVE=-1
EXPIRE=
SHELL=/bin/sh
SKEL=/etc/skel
CREATE_MAIL_SPOOL=no
EOF

# issue — printed by agetty above the "login:" prompt.
#
# DERIVED from rootfs/usr/lib/os-release, not written as a literal. It was a literal
# ("CLAY Linux (Phase 8 accounts)") and nothing kept the two in step: this script writes it on
# every run, so a later edit to rootfs/etc/issue was silently reverted by the next
# verify-chroot-tools.sh or chroot-pass1-native.sh. One source, and a build that cannot find it
# stops rather than shipping a stale banner.
_osp="$rootfs/usr/lib/os-release"
if [ ! -f "$_osp" ]; then
    echo "FATAL: $_osp is missing; /etc/issue is derived from it and there is one source" >&2
    exit 1
fi
_pretty=$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' "$_osp" | head -1)
[ -n "$_pretty" ] || { echo "FATAL: no PRETTY_NAME in $_osp" >&2; exit 1; }
printf '%s\n' "$_pretty" > "$rootfs/etc/issue"

# --- first non-root user's home -------------------------------------------------
# The image is built root-owned (mke2fs runs inside the chroot userns, where
# every staged file is uid 0). /home/clay lands root-owned with mode 700; a
# boot-time fixup in rc.boot re-assigns it to uid/gid 1000 (see rc.boot).
mkdir -p "$rootfs/home/clay"
cat > "$rootfs/home/clay/.profile" <<'EOF'
# seeded default profile for the clay user
export PS1='\u@\h:\w\$ '
EOF
chmod 700 "$rootfs/home/clay"

# udhcpc lease handler (busybox): configures the interface + resolv.conf from
# the DHCP lease. Called by udhcpc with: deconfig|bound|renew|nak.
mkdir -p "$rootfs/etc/udhcpc"
cat > "$rootfs/etc/udhcpc/default.script" <<'EOF'
#!/bin/sh
# udhcpc lease handler — arguments: deconfig|bound|renew|nak
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[ -n "${1:-}" ] || { echo "udhcpc: must be called from udhcpc" >&2; exit 1; }
IFACE=${interface:-eth0}
case "$1" in
  deconfig)
    ip addr flush dev "$IFACE" 2>/dev/null || true
    ;;
  renew|bound)
    ifconfig "$IFACE" "$ip" netmask "$mask" broadcast "$broadcast" up
    [ -n "${router:-}" ] \
        && ip route add default via "$router" dev "$IFACE" 2>/dev/null || true
    if [ -n "${dns:-}" ]; then
        : > /etc/resolv.conf
        for d in $dns; do echo "nameserver $d" >> /etc/resolv.conf; done
    fi
    ;;
esac
exit 0
EOF
chmod +x "$rootfs/etc/udhcpc/default.script"

# rc.boot — boot script for the INSTALLED system. Run BY clay-init (Phase 6
# real init) as a child after it mounts proc/sys/dev and sets the hostname:
# identity + network bring-up (lo + DHCP), then returns — PID 1 spawns the
# console shell itself. Legacy fallback: the initramfs switch_roots straight
# into this script on images without /sbin/init; as PID 1 it takes the
# console shell over instead.
cat > "$rootfs/etc/rc.boot" <<'EOF'
#!/bin/sh
# rc.boot — boot logic for the installed CLAY system (child of clay-init,
# or legacy PID-1 fallback on images without /sbin/init).
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
echo CLAY-INSTALLED-ROOT-OK

# Phase 8: the image ships root-owned (the chroot userns build maps every
# staged file to uid 0). The system is real now, so give each named user
# their home back, per the numeric ids in /etc/passwd (chown by number:
# no NSS ordering dependency, and this runs as root before any login).
awk -F: '$3 >= 1000 { print $1, $3, $4 }' /etc/passwd | while read -r u u1 g; do
    [ -d "/home/$u" ] && chown -R "$u1:$g" "/home/$u"
done

# pseudo-filesystems for the real root: sanity mounts (clay-init already
# mounted these; on the legacy PID-1 path they are needed). /dev via
# devtmpfs so console/random/tty* are real devices.
mount -t proc     proc     /proc 2>/dev/null || true
mount -t sysfs    sysfs    /sys  2>/dev/null || true
mount -t devtmpfs devtmpfs /dev  2>/dev/null || true

# /dev/pts and /dev/shm MUST be mounted here, after the devtmpfs remount above,
# and not by clay-init. A devpts superblock mounted before the remount belongs
# to the previous devtmpfs instance: its ptmx device registers against a /dev
# that is no longer mounted, so /dev/pts/ptmx is never created and every
# openpt() fails with ENXIO ("out of pty devices") even though /dev/ptmx exists
# and /proc/mounts still lists devpts. init itself needs neither, so doing this
# in rc.boot is both correct and free.
#
# Do not pass newinstance: this kernel lacks CONFIG_DEVPTS_MULTIPLE_INSTANCES,
# so there is exactly one devpts superblock and asking for another detaches
# ptmx from the one that is actually mounted.
mkdir -p /dev/pts /dev/shm
mount -t devpts devpts /dev/pts -o gid=5,mode=620,ptmxmode=0666 2>/dev/null || true
# /dev/shm: POSIX shm_open() target, and wlroots allocates a shm file per DRM
# format for the dmabuf table -- without it wlroots logs "Failed to allocate shm
# file for format table" and sway then segfaults during renderer setup. Half of
# RAM, floored at 16 MiB so a small VM still fits one 1024x768 frame.
shm_mb=$(awk '/^MemTotal:/{printf "%d", $2/1024/2; exit}' /proc/meminfo 2>/dev/null)
[ -n "$shm_mb" ] || shm_mb=64
[ "$shm_mb" -ge 16 ] 2>/dev/null || shm_mb=16
mount -t tmpfs -o "size=${shm_mb}m,mode=1777,nosuid,nodev" tmpfs /dev/shm 2>/dev/null || true

# --- udev --------------------------------------------------------------------
# Started here because PipeWire's ALSA backend is otherwise blind to hardware.
# spa/plugins/alsa/alsa-udev.c enumerates sound devices through libudev and
# discards any that lack the SOUND_INITIALIZED property, which is written by
# udevd's rules and by nothing else. Device NODES come from devtmpfs; this is
# about the PROPERTIES the audio stack reads. Verified below rather than assumed,
# because the failure mode with udevd missing is completely silent: ALSA shows a
# working card, PipeWire shows none.
if [ -x /usr/lib/systemd/systemd-udevd ] && [ -x /usr/bin/udevadm ]; then
    mkdir -p /run/udev
    /usr/lib/systemd/systemd-udevd --daemon >/dev/null 2>&1
    # Replay 'add' for everything already present (devtmpfs created the nodes
    # before udevd started), then wait for the queue to drain. Bounded, because
    # a hang here would be indistinguishable from a missing udevd.
    udevadm trigger --action=add >/dev/null 2>&1
    udevadm settle --timeout=15 >/dev/null 2>&1
    if [ -d /run/udev/data ] && [ -n "$(ls -A /run/udev/data 2>/dev/null)" ]; then
        echo CLAY-UDEV-OK
    else
        echo "WARN: udevd started but /run/udev/data is empty (PipeWire will not see sound cards)"
    fi
else
    echo "NOTE: udevd not installed -- PipeWire will not enumerate ALSA hardware"
fi

# /etc/machine-id -- the D-Bus bus derives its identity from this, and
# dbus-broker-launch will not start without it. Generated on FIRST BOOT rather
# than baked into the image: a machine-id in the image is identical on every
# machine cloned from it, and D-Bus treats a duplicate id as two machines being
# the same host. /var/lib/dbus/machine-id is the historical location; keep the
# two in step the way dbus/machine-id-setup does.
if [ ! -s /etc/machine-id ]; then
    if [ -x /usr/bin/dbus-uuidgen ]; then
        /usr/bin/dbus-uuidgen > /etc/machine-id 2>/dev/null || true
    fi
    if [ -s /etc/machine-id ]; then
        mkdir -p /var/lib/dbus
        cp -f /etc/machine-id /var/lib/dbus/machine-id
        chmod 444 /var/lib/dbus/machine-id
        echo CLAY-MACHINEID-OK
    else
        echo "WARN: could not generate /etc/machine-id (dbus-uuidgen missing?)"
    fi
fi

hostname "$(cat /etc/hostname 2>/dev/null || echo clay)"

ip link set lo up
ip link set eth0 up

# DHCP (QEMU user net serves 10.0.2.0/24). Bounded retries so a dead NIC
# never hangs boot; the lease handler writes /etc/resolv.conf.
udhcpc -i eth0 -s /etc/udhcpc/default.script -q -t 5 -T 1 \
    >/dev/null 2>&1 || true

if ip -4 addr show eth0 | grep -q 'inet '; then
    ip -4 addr show eth0 | grep 'inet '
    echo CLAY-NET-OK
else
    echo CLAY-NET-FAIL
fi

# --- system D-Bus bus (Phase 14) ----------------------------------------------
# Started here, before the console login, so that anything later in the session
# finds a bus already present. clay-busd creates the socket and hands it to
# dbus-broker-launch using systemd's LISTEN_FDS convention; the launcher is what
# parses /usr/share/dbus-1/system.conf and turns it into a broker policy.
#
# Not fatal on failure: a machine with no bus is degraded, not unbootable, and
# this script's own console output is how a failure gets reported.
if [ -x /usr/bin/clay-busd ] && [ -s /etc/machine-id ]; then
    mkdir -p /run/dbus
    /usr/bin/clay-busd --scope=system \
        --address=unix:path=/run/dbus/system_bus_socket \
        --config=/usr/share/dbus-1/system.conf >/dev/null 2>&1 &
    # Wait for the socket instead of sleeping blindly: the bus is usable the
    # moment the launcher has bound it.
    i=0
    while [ "$i" -lt 50 ]; do
        [ -S /run/dbus/system_bus_socket ] && break
        i=$((i + 1))
        sleep 1
    done
    if [ -S /run/dbus/system_bus_socket ]; then
        if DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket \
            dbus-send --system --print-reply --reply-timeout=3000 \
                --dest=org.freedesktop.DBus /org/freedesktop/DBus \
                org.freedesktop.DBus.GetId >/dev/null 2>&1
        then
            echo CLAY-SYSTEM-BUS-OK
        else
            echo "WARN: system bus socket exists but is not answering"
        fi
    else
        echo "WARN: system bus did not create its socket"
    fi
else
    echo "NOTE: clay-busd or /etc/machine-id missing -- no system bus"
fi

# Phase 6: as clay-init's CHILD, just return — PID 1 spawns the console
# shell. Legacy path (exec'd directly as PID 1): hand straight to the shell.
if [ "$$" -eq 1 ]; then exec /bin/sh; fi
exit 0
EOF
chmod +x "$rootfs/etc/rc.boot"

# /etc/mtab must resolve ABSOLUTE: a "proc/mounts" target would resolve
# relative to /etc/ → /etc/proc/mounts, which never exists. busymount/df
# open /etc/mtab and expect the kernel's live table.
ln -sfn /proc/mounts "$rootfs/etc/mtab"

# --- verification ------------------------------------------------------------
ok=1
fail() { printf 'FAIL %s\n' "$1" >&2; ok=0; }

for f in passwd group shadow gshadow nsswitch.conf hosts fstab resolv.conf \
         ld.so.conf profile login.defs shells securetty default/useradd issue \
         hostname rc.boot udhcpc/default.script mtab; do
    [[ -e "$rootfs/etc/$f" || -L "$rootfs/etc/$f" ]] || fail "missing /etc/$f"
done
[[ -f "$rootfs/home/clay/.profile" ]] || fail "missing /home/clay/.profile"

# Functional test: lookup root+nobody via CLAY's glibc NSS (proves passwd +
# nsswitch.conf are parsed by the target libc, inside the bwrap rootfs).
cat > "$rootfs/usr/bin/nss-smoke.c" <<'EOF'
#include <pwd.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    struct passwd *p = getpwnam("root");
    if (!p || strcmp(p->pw_name, "root") || p->pw_uid != 0) { puts("NSS-FAIL"); return 1; }
    p = getpwnam("nobody");
    if (p) { puts("NSS-SURPRISE"); return 1; }
    puts("NSS-SMOKE-OK");
    return 0;
}
EOF
"$sysroot/bin/$tgt-gcc" "$rootfs/usr/bin/nss-smoke.c" -o "$rootfs/usr/bin/nss-smoke"
rm -f "$rootfs/usr/bin/nss-smoke.c"

out=$("$bwrap" --unshare-user --uid 0 --gid 0 \
        --ro-bind "$rootfs" / --proc /proc --dev /dev --chdir / \
        /usr/bin/nss-smoke 2>&1) || { printf '%s\n' "$out" >&2; fail 'bwrap nss run'; }
printf '%s\n' "$out"
[[ "$out" == NSS-SMOKE-OK ]] || fail "nss smoke output mismatch: $out"

[[ "$ok" -eq 1 ]] || exit 1
printf 'PASS: minimal /etc installed in rootfs; NSS account lookup works via CLAY glibc.\n'
exit 0