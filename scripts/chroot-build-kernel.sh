#!/usr/bin/env bash
# Phase 3: build the Linux kernel and the BusyBox initramfs INSIDE the CLAY
# chroot (native toolchain), producing:
#   build/phase2-native/bzImage         — kernel 6.12.110
#   build/phase2-native/initramfs.cpio.gz — busybox-based rootfs with /init
# Boot test happens on the HOST via scripts/run-qemu.sh (QEMU itself must run
# outside the chroot; the images it consumes live under build/phase2-native).
#
# Kernel config: defconfig minus debug/BTF, minus loadable modules (everything
# needed at boot built-in), minus the signed-regdb/keyring pair. That pair
# needs host openssl (extract-cert) and is pointless here (no wireless
# hardware, MODULES=n) — but neither --disable sticks on its own: the regdb
# symbol is invisible (prompt gated on CERTIFICATION_ONUS, itself gated on
# EXPERT) so olddefconfig forces its default y, and an explicitly y keyring
# is kept. The proven combination (verified host-side against olddefconfig)
# is EXPERT + CERTIFICATION_ONUS visible first, then disable both.
# Plus QEMU boot essentials (virtio, 8250 serial console, initramfs support).
# See the scripts/config lines below.
#
# Prereqs inside the chroot: pass-1 native gcc/binutils, pass-2 native glibc
# + temp tools, and bison/flex/bc/elfutils from chroot-pass2-native.sh.
#
# Run from any directory: bash scripts/chroot-build-kernel.sh [--initramfs-only]
# --initramfs-only skips the kernel rebuild (reuses /build/bzImage) and
# regenerates busybox + initramfs only — for iterating on /init.
if [[ "${1:-}" == --initramfs-only ]]; then skip_kernel=1; else skip_kernel=0; fi
set -eu
set -o pipefail
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
native_dir="$project_root/build/phase2-native"
log="$native_dir/kernel-build.log"

jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
binds="--ro-bind $sources /sources --bind $native_dir /build"

clay_run() {
    local out rc=0
    out=$(CLAY_BWRAP_BINDS="$binds" \
        bash "$project_root/scripts/chroot-clay.sh" /bin/sh -c "$1" 2>&1) || rc=$?
    printf '%s\n' "$out"
    return "$rc"
}

: > "$log"

# NOTE: everything below lives inside a SINGLE-QUOTED shell string (driver='...'),
# so an apostrophe anywhere in this body terminates it early and the remainder is
# executed as commands. Symptom: "hda-duplex: command not found" followed by a
# bogus syntax error at the closing fi. Write "QEMU" and never "QEMU's" in here.
driver='
set -e
export PATH=/usr/bin:/bin
export LC_ALL=C
export TAR_OPTIONS=--no-same-owner
jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
SKIP_KERNEL='"$skip_kernel"'

if [ "$SKIP_KERNEL" -eq 0 ]; then
echo "== kernel: unpack linux-6.12.110 =="
cd /build
rm -rf linux-6.12.110 && tar -xf /sources/linux-6.12.110.tar.xz
cd linux-6.12.110

echo "== kernel: defconfig + QEMU boot tuning =="
# Sound: defconfig gives CONFIG_SND_HDA=y and CONFIG_SND_HDA_INTEL=y but no
# codec drivers at all, and MODULES=n means nothing can be loaded later. The
# result is an HDA controller that loads and then immediately gives up --
# "snd_hda_intel 0000:00:04.0: Cannot probe codecs, giving up" -- so no ALSA
# card ever appears and the entire PipeWire stack has nothing to attach to. The
# codec drivers are what turn a controller into a card.
#
# These live in sound/pci/hda/ (they moved there from sound/hda/codecs/; looking
# for the old path is how one concludes 6.12 has no codecs at all, which is
# wrong). There is no SND_HDA_CODEC_GENERIC in 6.12 -- cgeneric was removed
# upstream -- but that is not a problem: the hda-duplex codec QEMU presents is a
# Realtek ALC888, so REALTEK (+ its ANALOG part) is what binds it. The rest cover
# the codecs real hardware actually ships, and together they are a few hundred KB.
#
# FUSE: defconfig does not set CONFIG_FUSE_FS, and without it there is no
# /dev/fuse, so every FUSE mount is impossible -- including the Document portal
# that xdg-desktop-portal unconditionally builds, and any future sandboxing of
# untrusted applications. It is one small built-in and it is the last piece
# needed for the portal stack to be functional rather than merely present.
make defconfig > configure.log 2>&1
./scripts/config \
    --disable MODULES \
    --disable DEBUG_INFO_BTF \
    --disable DEBUG_INFO_NONE \
    --enable EXPERT \
    --enable CFG80211_CERTIFICATION_ONUS \
    --disable CFG80211_REQUIRE_SIGNED_REGDB \
    --disable SYSTEM_TRUSTED_KEYRING \
    --enable VIRTIO \
    --enable VIRTIO_PCI \
    --enable VIRTIO_BLK \
    --enable BLK_DEV_INITRD \
    --enable RD_GZIP \
    --enable SERIAL_8250 \
    --enable SERIAL_8250_CONSOLE \
    --enable DEVTMPFS \
    --enable DEVTMPFS_MOUNT \
    --enable SND_HDA_CODEC_REALTEK \
    --enable SND_HDA_CODEC_ANALOG \
    --enable SND_HDA_CODEC_SIGMATEL \
    --enable SND_HDA_CODEC_HDMI \
    --enable SND_HDA_CODEC_CIRRUS \
    --enable SND_HDA_CODEC_SI3054 \
    --enable SND_HDA_CODEC_VIA \
    --enable SND_HDA_CODEC_CS8409 \
    --enable SND_HDA_CODEC_CONEXANT \
    --enable SND_HDA_CODEC_CMEDIA \
    --enable SND_HDA_CODEC_SENARYTECH \
    --enable SND_HDA_CODEC_CA0110 \
    --enable SND_HDA_CODEC_CA0132 \
    --enable SND_HDA_CODEC_CAX0132_DSP \
    --enable FUSE_FS
# recompute dependencies after the tweaks (defconfig->olddefconfig keeps our
# choices, resolves the rest)
make olddefconfig >> configure.log 2>&1

echo "== kernel: make -j (this is the long part) =="
make -j "$jobs" > make.log 2>&1
# headers_install is NOT needed for booting; the bzImage is the deliverable
cp -f arch/x86/boot/bzImage /build/bzImage
echo "kernel: $(file /build/bzImage)"
fi

echo "== busybox 1.38.0: static build for the initramfs =="
cd /build
rm -rf busybox-1.38.0 && bzip2 -dc /sources/busybox-1.38.0.tar.bz2 | tar -x
cd busybox-1.38.0
make defconfig > configure.log 2>&1
# static link against CLAY glibc (libc.a is installed in /usr/lib64)
sed -i "s/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/" .config
# tc applet uses CBQ UAPI (TCA_CBQ_*) removed from new kernels (6.12 headers
# lack it) — traffic control is not needed for an initramfs boot shell.
sed -i "s/^CONFIG_TC=y/# CONFIG_TC is not set/" .config
yes "" | make oldconfig > /dev/null 2>&1
make -j "$jobs" > make.log 2>&1
./busybox echo "busybox ok"

echo "== initramfs: /init + busybox tree =="
rm -rf /build/initramfs && mkdir -p /build/initramfs/{bin,dev,proc,sys,tmp,root,etc}
cp -f /build/busybox-1.38.0/busybox /build/initramfs/bin/
# Symlink farm: every applet name -> busybox (exit status is useless here —
# --install returns 0 even when links fail — so the cpio step verifying
# applet presence is the real gate; bin/sh must exist or /init cannot exec).
/build/initramfs/bin/busybox --install -s /build/initramfs/bin
[ -e /build/initramfs/bin/sh ] \
    || { echo "FATAL: busybox applet install produced no sh" >&2; exit 1; }
# NOTE on quoting geology: this heredoc lives inside the single-quoted
# driver='...' string, so a quoted delimiter (<<'EOF') would TERMINATE the
# outer string and arrive unquoted (we shipped expanded $() output for weeks
# before noticing). Unquoted <<EOF + escaped \$ is the correct combination:
# outer passes backslash-$ through literally, inner renders literal $.
cat > /build/initramfs/init <<EOF
#!/bin/sh
export PATH=/bin
mount -t proc     none /proc
mount -t sysfs    none /sys
mount -t devtmpfs none /dev 2>/dev/null || true
hostname clay
echo "CLAY BOOT: \$(uname -r) — \$(uname -m)"
# Installed-system path (mkunion.sh GPT disk on virtio-blk): mount the real
# root partition (/dev/vda2) and move into it. switch_root re-parents
# /proc /sys /dev itself. Without a disk (plain -kernel/-initrd boot test)
# fall through to the shell.
if [ -e /dev/vda2 ]; then
    mkdir -p /newroot
    if mount -t ext4 /dev/vda2 /newroot; then
        echo CLAY-ROOT-MOUNT-OK
        # Real-installed path: Phase 6 real init — clay-init (a static C
        # PID 1, packaged as clay-init, staged at /usr/sbin/init after the
        # merged-usr fold). It mounts proc/sys/dev, runs rc.boot for
        # identity+network, and spawns the console shell itself. Fall back
        # to rc.boot (pre-Phase-6 images) or a bare shell for old images.
        if [ -x /newroot/sbin/init ]; then
            exec switch_root /newroot /sbin/init
        fi
        if [ -x /newroot/etc/rc.boot ]; then
            exec switch_root /newroot /etc/rc.boot
        fi
        exec switch_root /newroot /bin/sh -c "echo CLAY-INSTALLED-ROOT-OK; exec /bin/sh"
    fi
    echo CLAY-ROOT-MOUNT-FAIL
fi
echo "CLAY-BOOT-SHELL-OK"
exec /bin/sh
EOF
chmod +x /build/initramfs/init
cd /build/initramfs
# cpio spec: device nodes (console) via gen_init_cpio — no privileges needed,
# which busybox cpio cannot do. Ship the busybox binary + every applet symlink.
{ echo "dir /dev 0755 0 0"; echo "nod /dev/console 0600 0 0 c 5 1";
  for d in bin proc sys tmp root etc newroot; do echo "dir /$d 0755 0 0"; done
  echo "file /init /build/initramfs/init 0755 0 0"
  echo "file /bin/busybox /build/initramfs/bin/busybox 0755 0 0"; } > /tmp/cpio.list
(cd bin && ls | grep -v "^busybox$" | while read -r b; do
    echo "slink /bin/$b /bin/busybox 0777 0 0"; done) >> /tmp/cpio.list
echo "== initramfs: cpio via kernel gen_init_cpio =="
cd /build/linux-6.12.110
make usr/gen_init_cpio > /dev/null 2>&1
usr/gen_init_cpio /tmp/cpio.list > /build/initramfs.cpio
gzip -9 < /build/initramfs.cpio > /build/initramfs.cpio.gz
ls -la /build/bzImage /build/initramfs.cpio.gz
echo "== kernel + initramfs built =="
'

echo "== running kernel+initramfs build inside the chroot =="
if ! clay_run "$driver" | tee "$log"; then
    echo "FAIL: kernel build driver failed — see $log" >&2
    exit 1
fi

# --- host-side verification ---------------------------------------------------
for f in bzImage initramfs.cpio.gz; do
    [[ -s "$native_dir/$f" ]] || { echo "FAIL: $f missing in $native_dir" >&2; exit 1; }
done
out=$(file "$native_dir/bzImage")
printf '%s\n' "$out"
# NOTE: match loosely — file(1) prints "boot executable, bzImage" (comma) on
# some versions, "boot executable bzImage" on others.
printf '%s\n' "$out" | grep -q 'Linux kernel x86 boot executable' \
    || { echo "FAIL: bzImage format unexpected" >&2; exit 1; }
echo "PASS: kernel + initramfs built inside the chroot; boot test: scripts/run-qemu.sh"
