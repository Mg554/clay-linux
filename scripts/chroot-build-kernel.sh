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
# DISPLAY STACK. Until Phase 17 this kernel had no framebuffer at all: CONFIG_FB was not
# set, CONFIG_SYSFB_SIMPLEFB was not set, DRM_FBDEV_EMULATION was not set. That is not a
# cosmetic gap. It meant /dev/fb0 did not exist, so nothing could draw a picture on the
# screen, and every verification in Phases 12-16 ran with -display none and a serial
# console -- which is why a Wayland session could be proven to start (its IPC socket
# comes up) while nobody had ever seen a single pixel of the desktop.
#
# The kernel command line is console=ttyS0, so all kernel and init output goes to the
# serial line. A screenshot taken before this change shows SeaBIOS and then a blank screen
# for the whole boot: the machine was running fine and displaying nothing.
#
# Why these specific symbols:
#   FB                   the framebuffer core; without it there is no /dev/fbN
#   FRAMEBUFFER_CONSOLE  fbcon, so the text console can be drawn on the framebuffer
#   DRM_KMS              kernel modesetting. virtio-gpu display output is KMS, and
#                        wlroots (and therefore sway) needs KMS rather than fbdev
#   DRM_FBDEV_EMULATION  exposes a DRM card as /dev/fb0, so a framebuffer exists for
#                        anything that draws through fbdev -- the boot splash
#   SYSFB_SIMPLEFB       a linear framebuffer handed over by firmware or a loader
#   DRM_BOCHS            the Bochs VGA that QEMU -vga std presents. Chosen for the TEST
#                        path over virtio-gpu because a VGA device provides a
#                        framebuffer unconditionally, with no modeset dance, which is
#                        what makes a reproducible screenshot possible
#   DRM_VIRTIO_GPU_KMS   kept for sway, which is the real compositor path
#   VGA_CONSOLE          the classic text console on a VGA device
#
# FB_CONSOLE and KMS_FBDEV_EMULATION deliberately do not appear in .config as symbols of
# their own: they are promptless parents SELECTed by the symbols above. Passing --enable
# for them appears to do nothing, and then works anyway.
./scripts/config \
    --enable MODULES \
    --enable MODULE_UNLOAD \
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
    --enable FUSE_FS \
    --enable FB \
    --enable FRAMEBUFFER_CONSOLE \
    --enable DRM_KMS \
    --enable DRM_FBDEV_EMULATION \
    --enable SYSFB_SIMPLEFB \
    --enable DRM_BOCHS \
    --enable DRM_VIRTIO_GPU \
    --enable DRM_VIRTIO_GPU_KMS \
    --enable VGA_CONSOLE \
    --enable FIRMWARE_CLASS \
    --module IWLWIFI \
    --module IWL_MVM \
    --module MT7921E \
    --module MT76_CORE \
    --module MT7921_COMMON \
    --module ATH10K \
    --module ATH10K_PCI \
    --module RTW88 \
    --module RTW88_PCI \
    --module RTW88_CORE \
    --enable CFG80211 \
    --enable MAC80211 \
    --enable RFKILL \
    --module ATH11K \
    --module ATH11K_PCI \
    --module ATH12K \
    --module RTW89 \
    --module RTW89_CORE \
    --module RTW89_PCI \
    --module RTW89_8852B \
    --module RTW89_8852BE \
    --module RTW89_8852BT \
    --module RTW89_8852BTE \
    --module RTW89_8852C \
    --module RTW89_8852CE \
    --module RTW89_8922A \
    --module RTW89_8922AE \
    --module RTW88_8821CE \
    --module RTW88_8822BE \
    --module RTW88_8822CE \
    --module RTW88_8723DE \
    --module RTW88_8821AU \
    --module RTW88_8822BU \
    --module BT \
    --module BT_HCIBTUSB \
    --module BT_RFCOMM \
    --module BT_RFCOMM_TTY \
    --module BT_BNEP \
    --enable BT_HIDP
# Realtek and Bluetooth, added after the first attempt built neither.
#
# RTW88=y building zero objects is the parent-symbol trap: RTW88 is a tristate that selects
# RTW88_CORE and RTW88_PCI, and those in turn select the per-chip drivers. The symbols that
# actually compile code are RTW88_8821CE, _8822BE, _8822CE, _8723DE, _8821AU, _8822BU --
# read out of drivers/net/wireless/realtek/rtw88/Kconfig, not guessed from the chip names.
#
# Bluetooth needed three attempts, and the reason is worth recording because it is the same
# trap as RTW88 one level down.
#
#   attempt 1   --enable BTUSB                    -> no such symbol in 6.12. The driver was
#                                                     renamed: drivers/bluetooth/Makefile
#                                                     says obj-$(CONFIG_BT_HCIBTUSB) +=
#                                                     btusb.o. Enabling a symbol that does
#                                                     not exist is silent, not an error.
#   attempt 2   --enable BT_HCIBTUSB              -> still 0 objects. CONFIG_BT had been
#                                                     dropped from the list in the rewrite
#                                                     above, and BT_HCIBTUSB depends on it,
#                                                     so olddefconfig discarded the subtree
#                                                     with no diagnostic at all.
#   attempt 3   --enable BT too                   -> verified by object count.
#
# The general lesson, and it has now cost two rebuilds in this phase: a --enable of a symbol
# that is misnamed or unsatisfiable produces a build that succeeds and a .config that looks
# plausible, and only an object count under the tree catches it.
# recompute dependencies after the tweaks (defconfig->olddefconfig keeps our
# choices, resolves the rest)
make olddefconfig >> configure.log 2>&1

echo "== kernel: make -j (this is the long part) =="
make -j "$jobs" > make.log 2>&1
# headers_install is NOT needed for booting; the bzImage is the deliverable
cp -f arch/x86/boot/bzImage /build/bzImage
echo "kernel: $(file /build/bzImage)"

# Loadable modules. CONFIG_MODULES was off until Phase A2, when the wireless drivers had to
# be built in to keep them in the kernel -- which made every one of them probe during kernel
# init, BEFORE the root filesystem exists, and therefore unable to reach firmware that only
# lives on the rootfs. The workaround was to copy 43 MB of blobs into the initramfs.
#
# Building them as modules removes the constraint instead of paying against it: a module is
# loaded after switch_root, when /lib/modules is on a real mounted filesystem, so every
# family can use the full rootfs payload and the initramfs goes back to being an initramfs.
# kver is derived from the Makefile rather than hardcoded, because a hardcoded version
# directory that does not match uname -r produces modules the kernel silently refuses.
# No single quotes in this block: it lives inside a single-quoted driver string, and one
# quote silently terminates that string. The first version used sed with a quoted script and
# the build died at this line with "=: command not found", pointing at the assignment rather
# than at the quoting. grep/cut with double quotes does the same job.
_kv=$(grep -m1 "^VERSION = " Makefile | cut -d" " -f3)
_kp=$(grep -m1 "^PATCHLEVEL = " Makefile | cut -d" " -f3)
_ks=$(grep -m1 "^SUBLEVEL = " Makefile | cut -d" " -f3)
kver="$_kv.$_kp.$_ks"
echo "   kernel release from Makefile: $kver"
case "$kver" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "FAIL: could not derive the kernel release, got [$kver]" >&2; exit 1 ;;
esac
echo "== kernel modules (kver $kver) =="
rm -rf /build/modroot
make -j "$jobs" modules > make-modules.log 2>&1 || { echo "FAIL: make modules" >&2; tail -20 make-modules.log >&2; exit 1; }
make modules_install INSTALL_MOD_PATH=/build/modroot > modules-install.log 2>&1 \
  || { echo "FAIL: make modules_install" >&2; tail -20 modules-install.log >&2; exit 1; }
_nmod=$(find /build/modroot/lib/modules -name \*.ko\* | wc -l)
echo "   $_nmod module objects installed under /build/modroot/lib/modules/$kver"
[ "$_nmod" -gt 0 ] || { echo "FAIL: modules_install produced no .ko files" >&2; exit 1; }
# modules.dep is NOT generated here, and the reason is worth recording. There is no depmod in
# this chroot, and the busybox fallback pointed at /build/busybox-1.38.0/busybox, which does
# not exist yet at this point in the driver -- the busybox build runs AFTER the kernel. So the
# attempt failed and printed a warning claiming "modules will have no dependency index",
# which was both true and misleading: mkunion.sh regenerates the index on the host, where kmod
# is present, and gates on it. An index built for the wrong kernel release resolves nothing,
# which is why it is built at image assembly against the tree that will actually be shipped.
echo "   modules.dep will be generated by mkunion.sh on the host (kmod is present there)"
echo "$kver" > /build/kver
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
echo "CLAY BOOT: \$(uname -r) - \$(uname -m)"

# --- ISO / removable-media root --------------------------------------------------
# A raw disk image has a partition to mount. An ISO does not: the root filesystem is a
# FILE on the boot medium, and switch_root needs a mounted directory tree rather than an
# image, so on ISO media the root is loop-mounted. This is what makes a standalone ISO
# possible at all.
#
# It needs three kernel features that CLAY has as BUILT-IN rather than as modules, and
# that is not a detail: the initramfs has no module loading of any kind, so a modular
# kernel would need all three shipped inside it:
#     CONFIG_BLK_DEV_LOOP=y    losetup needs a device to attach to
#     CONFIG_EXT4_FS=y         the file is ext4 and the initramfs must read it
#     CONFIG_ISO9660_FS=y      the medium must be readable before anything else
#
# Tried AFTER the partition, so a real disk is never slowed or confused by this, and found
# by PATH on the medium rather than by filesystem label: /clay/rootfs.ext4 is
# unambiguous, whereas a label needs e2label to exist and the name to not collide with a
# partition.
#
# NOTE on the backslashes: this heredoc is UNQUOTED, so an unescaped \$m is expanded by
# the generating shell and reaches the initramfs as an empty string. That happened, and
# the symptom is silent -- an init that tests the empty string matches no device, never
# attempts the ISO root, and falls through to a healthy-looking shell. The escapes below
# are load-bearing. The heredoc cannot simply be quoted, because this whole driver lives
# inside a single-quoted shell string and a quote anywhere in it ends that string early.
for m in /dev/sr0 /dev/sr1 /dev/sda; do
    [ -b "\$m" ] || continue
    mkdir -p /media /newroot
    mount -t iso9660 -o ro "\$m" /media 2>/dev/null || continue
    if [ -f /media/clay/rootfs.ext4 ]; then
        rdev=\$(losetup -f --show /media/clay/rootfs.ext4 2>/dev/null)
        if [ -n "\$rdev" ] && mount -t ext4 "\$rdev" /newroot 2>/dev/null; then
            echo "CLAY-ROOT-ISO-OK (loop \$rdev from \$m)"
            if [ -x /newroot/sbin/init ]; then
                exec switch_root /newroot /sbin/init
            fi
            if [ -x /newroot/etc/rc.boot ]; then
                exec switch_root /newroot /etc/rc.boot
            fi
        fi
    fi
    umount /media 2>/dev/null || true
done

# Installed-system path (mkunion.sh GPT disk on virtio-blk): mount the real
# root partition (/dev/vda2) and move into it. switch_root re-parents
# /proc /sys /dev itself. Without a disk (plain -kernel/-initrd boot test)
# fall through to the shell.
if [ -e /dev/vda2 ]; then
    mkdir -p /newroot
    if mount -t ext4 /dev/vda2 /newroot; then
        echo CLAY-ROOT-MOUNT-OK
        # Real-installed path: clay-init (a static C PID 1, packaged as clay-init,
        # staged at /usr/sbin/init after the merged-usr fold). It mounts proc/sys/dev,
        # runs rc.boot for identity+network, and spawns the console shell itself.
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
# FIRMWARE IN THE INITRAMFS, and the reason is purely one of timing.
#
# Every wireless driver here is BUILT IN, because CONFIG_MODULES is off. Built-in drivers
# probe during kernel initialisation, which is BEFORE clay-init mounts the real root and
# switch_root happens. At that instant the only filesystem in existence is this initramfs.
# So firmware that is present and correct on the installed root is not merely late, it is
# invisible, and the kernel reports:
#
#     platform regulatory.0: Direct firmware load for regulatory.db failed with error -2
#     cfg80211: failed to load regulatory.db
#
# error -2 is ENOENT. Nothing is wrong with the file, the package or the path. That is what
# moving regulatory.db into the cpio fixed, and the same argument applies to every driver blob:
# a built-in driver asking for iwlwifi-8265-36.ucode at t=1.9s cannot see a file that only
# appears on the rootfs at t=6s.
#
# THE BUDGET IS A REAL CONSTRAINT, so it is stated rather than discovered. The full curated
# payload is 214 MB, of which 185 MB is irreducible blob data across six families. An initramfs
# decompresses into RAM and is never freed, so carrying all of it would cost a laptop a tenth
# of its memory before login. What is staged here is 41.5 MB in 78 files:
#
#     iwlwifi    12.3 MB  26 files   newest API revision per chip family, already curated
#     ath10k     12.1 MB  30 files   board*.bin and firmware*.bin only, no licence notices
#     rtw89      16.3 MB   8 files   base *_fw.bin, not the -1/-2 revision variants
#     rtw88       0.8 MB  12 files   whole family, it is small
#     regdb       0.0 MB   2 files   regulatory.db and regulatory.bin
#
# EXCLUDED, rootfs only, so a radio needing these will still fail to load firmware:
#     mediatek   70.4 MB 120 files
#     ath11k     70.2 MB  85 files
# Neither can be made to fit by trimming: each family alone is larger than the entire budget
# above. The honest alternatives are to accept it, to raise the budget knowingly, or to build
# the wireless drivers as modules so they bind after switch_root -- which is what every
# mainstream distribution does, and the only one of the three that removes the constraint
# rather than trading against it.
#
# NO APOSTROPHES in this block: it lives inside a single-quoted driver string, and one
# terminates that string and stops the script parsing with an error pointing nowhere useful.

fw_init=/build/initramfs/lib/firmware
rm -rf "$fw_init" /build/regdb /build/fwinit
mkdir -p "$fw_init" /build/regdb /build/fwinit

regdb_ver=2026.09.03
tar -xJf "/sources/wireless-regdb-${regdb_ver}.tar.xz" -C /build/regdb 2>/dev/null \
  || { echo "FAIL: cannot unpack wireless-regdb-${regdb_ver}.tar.xz from /sources" >&2; exit 1; }
_rdb=$(find /build/regdb -name regulatory.db | head -1)
[ -n "$_rdb" ] || { echo "FAIL: no regulatory.db in wireless-regdb-${regdb_ver}" >&2; exit 1; }
cp -f "$_rdb" "$fw_init/regulatory.db"
_rbin=$(find /build/regdb -name regulatory.bin | head -1)
[ -n "$_rbin" ] && cp -f "$_rbin" "$fw_init/regulatory.bin"

fw_ver=20260916
fw_tar=linux-firmware-${fw_ver}-subset.tar.xz
tar -xf "/sources/$fw_tar" -C /build/fwinit 2>/dev/null \
  || { echo "FAIL: cannot unpack $fw_tar from /sources" >&2; exit 1; }
_fwsrc=/build/fwinit/usr/lib/firmware
[ -d "$_fwsrc" ] || { echo "FAIL: no usr/lib/firmware in $fw_tar" >&2; exit 1; }

# iwlwifi: every curated blob, already reduced to the newest revision per chip family.
for _f in "$_fwsrc"/iwlwifi-*; do
    [ -f "$_f" ] && cp -p "$_f" "$fw_init/"
done
# rtw88: the whole family, it is under a megabyte.
cp -a "$_fwsrc/rtw88" "$fw_init/rtw88"
# rtw89: base blobs only. The -1/-2/-3 suffixed files are alternative revisions of the same
# blob, and carrying all of them doubled the cost of this family for no extra coverage.
mkdir -p "$fw_init/rtw89"
for _f in "$_fwsrc"/rtw89/*_fw.bin; do cp -p "$_f" "$fw_init/rtw89/"; done
# ath10k: board*.bin and firmware*.bin only. The tree also carries licence notices and
# documentation that a driver never opens.
mkdir -p "$fw_init/ath10k"
( cd "$_fwsrc/ath10k" && find . -type f \( -name 'board*.bin' -o -name 'firmware*.bin' \) \
    | while read -r _f; do
          mkdir -p "$fw_init/ath10k/$(dirname "$_f")"
          cp -p "$_f" "$fw_init/ath10k/$_f"
      done )

# The gate is a COUNT, because .config-style metadata has lied repeatedly in this project and
# because a silently empty firmware directory inside an initramfs is indistinguishable from a
# driver that is missing.
_init_n=$(find "$fw_init" -type f | wc -l)
_init_mb=$(du -sm "$fw_init" | cut -f1)
echo "   initramfs firmware: $_init_n files, $_init_mb MB (built-in drivers probe before the rootfs exists)"
for _need in iwlwifi-8265-36.ucode regulatory.db rtw88/rtw8822c_fw.bin rtw89/rtw8852b_fw.bin ath10k/QCA9377/hw1.0/board-2.bin; do
    [ -f "$fw_init/$_need" ] || { echo "FAIL: initramfs is missing $_need" >&2; exit 1; }
done

{ echo "dir /dev 0755 0 0"; echo "nod /dev/console 0600 0 0 c 5 1";
# /media is the ISO root mount point. The init also does mkdir -p on it, so this is
# belt-and-braces for the case where the init is later edited and the mkdir removed.
#
# No backticks and no quoted examples of one above: this is a shell script, backticks
# inside a # comment are STILL command-substituted, and quoting the word in a comment
# as an illustration has the side effect of running it.
for d in bin proc sys tmp root etc newroot media; do echo "dir /$d 0755 0 0"; done
  echo "dir /lib 0755 0 0"; echo "dir /lib/firmware 0755 0 0"
  echo "file /init /build/initramfs/init 0755 0 0"
  echo "file /bin/busybox /build/initramfs/bin/busybox 0755 0 0"; } > /tmp/cpio.list
(cd bin && ls | grep -v "^busybox$" | while read -r b; do
    echo "slink /bin/$b /bin/busybox 0777 0 0"; done) >> /tmp/cpio.list
# Emit the staged firmware as cpio entries. Walking the tree rather than listing names means a
# file added to the subset is carried automatically, and a name listed but never staged cannot
# be shipped by accident.
( cd /build/initramfs && find lib -type d | sort | while read -r d; do
    echo "dir /$d 0755 0 0"; done
  cd /build/initramfs && find lib -type f | sort | while read -r f; do
    echo "file /$f /build/initramfs/$f 0644 0 0"; done ) >> /tmp/cpio.list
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
# modules.dep is generated HERE, on the host, because this is the only place kmod exists.
# The chroot has no depmod and no kmod package, and the busybox fallback pointed at a busybox
# that is not in the module build path, so the in-chroot attempt failed and the kernel-modules
# package then correctly refused to build with "no modules.dep". An index built for the wrong
# kernel release resolves nothing, which is why it is built against this tree, here, where the
# release is known rather than typed in.
_kver=$(cat "$native_dir/kver" 2>/dev/null || true)
if [ -n "$_kver" ] && [ -d "$native_dir/modroot/lib/modules/$_kver" ]; then
    depmod -b "$native_dir/modroot" "$_kver" || { echo "FAIL: depmod failed" >&2; exit 1; }
    _ndep=$(wc -l < "$native_dir/modroot/lib/modules/$_kver/modules.dep" 2>/dev/null || echo 0)
    echo "   host depmod: modules.dep $_ndep entries for $_kver"
    [ "$_ndep" -gt 0 ] || { echo "FAIL: modules.dep is empty" >&2; exit 1; }
else
    echo "FAIL: no module tree at $native_dir/modroot/lib/modules/$_kver" >&2
    exit 1
fi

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
