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

cat > "$rootfs/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
EOF

cat > "$rootfs/etc/group" <<'EOF'
root:x:0:
bin:x:1:
daemon:x:2:
sys:x:3:
adm:x:4:
tty:x:5:
disk:x:6:
lp:x:7:
mem:x:8:
kmem:x:9:
wheel:x:10:
cdrom:x:11:
dialout:x:18:
video:x:39:
audio:x:63:
usb:x:43:
utmp:x:22:
users:x:100:
nogroup:x:65534:
EOF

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
export LANG=C
umask 022
EOF

cat > "$rootfs/etc/hostname" <<'EOF'
clay
EOF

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

# pseudo-filesystems for the real root: sanity mounts (clay-init already
# mounted these; on the legacy PID-1 path they are needed). /dev via
# devtmpfs so console/random/tty* are real devices.
mount -t proc     proc     /proc 2>/dev/null || true
mount -t sysfs    sysfs    /sys  2>/dev/null || true
mount -t devtmpfs devtmpfs /dev  2>/dev/null || true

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

for f in passwd group nsswitch.conf hosts fstab resolv.conf ld.so.conf profile \
         hostname rc.boot udhcpc/default.script mtab; do
    # -e alone fails for dangling symlinks (mtab -> proc/mounts has no target
    # until /proc is mounted inside the guest); accept the link itself too.
    [[ -e "$rootfs/etc/$f" || -L "$rootfs/etc/$f" ]] || fail "missing /etc/$f"
done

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