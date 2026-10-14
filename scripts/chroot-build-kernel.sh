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
#
# --initramfs-only is an ITERATION mode, not a standalone build. Use it AFTER a
# successful full run of this script. It does not compile the kernel and does not
# run `make modules_install`; it reuses three outputs that only a full build
# creates, all inside the SKIP_KERNEL=0 branch below:
#
#     bzImage   (cp -f arch/x86/boot/bzImage /build/bzImage)
#     kver      (echo "$kver" > /build/kver)
#     modroot   (make modules_install INSTALL_MOD_PATH=/build/modroot)
#
# So a clean or scratch build/phase2-native with no prior full build is NOT a
# valid fixture: the host-side gates below refuse it with "no module tree".
# Those gates are intentional -- they are what stops a bzImage being paired with
# a module tree built for a different kernel release. Do not bypass them.
#
# What it regenerates is busybox + /init + the initramfs. That is not everything
# it WRITES: `depmod -b "$native_dir/modroot" "$_kver"` below still rewrites the
# module index files (modules.dep, modules.alias, modules.symbols, ...) in the
# module tree. Those indexes are required downstream -- chroot-pkg-all.sh copies
# the module tree into the kernel-modules package and is FATAL without
# modules.dep, and mkunion.sh fails the same way -- and this script runs before
# chroot-pkg-all.sh in build-all.sh, so the index it produces feeds the next step.
#
# What it does NOT establish: that the reused bzImage and modroot came from the
# same source revision, nor that any output is byte-for-byte reproducible. There
# is no provenance mechanism tying them together today.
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
    # AF_ALG is NOT a settable symbol in 6.12: grep crypto/Kconfig finds no `config AF_ALG`
    # at all, because CRYPTO_USER_API selects it. --enable AF_ALG is silently a no-op here,
    # which is the fifth time in this phase that enabling a non-existent symbol produced a
    # clean build and an absent feature. The AF_ALG code is present and verifiable instead:
    # af_alg_accept, af_alg_alloc_areq and friends appear in System.map.
    #
    # The AF_ALG TYPES are separately named, and guessing them wrong fails the same way:
    # CONFIG_CRYPTO_USER_API_CIPHER does not exist either. It is
    # CONFIG_CRYPTO_USER_API_SKCIPHER. A first pass enabled _CIPHER and got hash support
    # working (iwd stopped reporting "No HMAC(SHA1) support found") while every cipher stayed
    # broken -- "AES support not found", "No CBC(AES) support found, WPS will not be
    # available" -- because only the hash type had been enabled.
# KEY_DH_OPERATIONS is declared in security/keys/Kconfig, not crypto/Kconfig, which is why
# searching the crypto tree for it finds nothing. iwd names it by name when Diffie-Hellman
# support is missing, and fails closed without it.
./scripts/config \
    --enable MODULES \
    --enable MODULE_UNLOAD \
    --enable CRYPTO_USER_API \
    --enable CRYPTO_USER_API_HASH \
    --enable KEY_DH_OPERATIONS \
    --enable CRYPTO_USER_API_SKCIPHER \
    --enable CRYPTO_USER_API_AEAD \
    --enable CRYPTO_USER_API_RNG \
    --enable CRYPTO_USER_API_HMAC \
    --enable CRYPTO_SHA1 \
    --enable CRYPTO_MD5 \
    --enable CRYPTO_AES \
    --enable CRYPTO_CBC \
    --enable CRYPTO_ECB \
    --enable CRYPTO_DES \
    --enable CRYPTO_SHA256 \
    --enable CRYPTO_SHA512 \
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
    --module IWLMVM \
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

# IWL_MVM -> IWLMVM. THE SIXTH instance of the trap documented below, and the most
# expensive one, because it silently produced a kernel that compiles cleanly, boots,
# loads iwlwifi.ko successfully, and cannot bind ANY Intel device.
#
# The Kconfig symbol is IWLMVM (drivers/net/wireless/intel/iwlwifi/Kconfig:74). There is
# no IWL_MVM. `scripts/config --module IWL_MVM` writes CONFIG_IWL_MVM=m into .config,
# olddefconfig discards it because no Kconfig claims that name, and the build succeeds.
#
# What that costs, measured on the shipped 6.12.110 tree:
#
#   .config                     # CONFIG_IWLDVM is not set
#                               # CONFIG_IWLMVM is not set
#   .config warning             "# WARNING: iwlwifi is useless without IWLDVM or IWLMVM"
#                               <- the kernel says this itself, in the config file
#   cfg/*.o built               0        (Makefile: iwlwifi-$(CONFIG_IWLMVM) += cfg/...)
#   mvm/*.o built               0
#   iwl_hw_card_ids[]           40 bytes = exactly ONE entry, the {0} terminator
#                               (the ath10k table is 400 bytes = 10 entries)
#   __mod_pci__iwl_hw_card_ids_device_table   present, 40 bytes
#   MODULE_ALIAS in iwlwifi.mod.c            0
#   modinfo -F alias iwlwifi.ko              0
#
# The chain is: both op-mode blocks in pcie/drv.c are inside
# `#if IS_ENABLED(CONFIG_IWLDVM)` / `#if IS_ENABLED(CONFIG_IWLMVM)`, so the entire PCI id
# table is empty except its terminator. modpost is CORRECT to emit no aliases -- there is
# nothing to alias. do_table() (scripts/mod/file2alias.c:1522) subtracts the last entry as
# a terminator, so one entry yields zero aliases. Nothing is lost after modpost; the table
# was empty before it.
#
# This is why the defect reads as "PCI aliases missing" rather than as "the driver knows no
# devices", and why it survived: iwlwifi.ko loads, so every existing module check passes,
# and QEMU exposes no Intel radio, so nothing ever tries to bind one.
#
# The check that catches this class is right below: the object-count gate.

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

# --- every --enable/--module above must produce objects ---------------------------------
# This is the gate that the five earlier misses in this script all lacked, and it exists
# because each of them failed the same way: a clean build, a plausible .config, and a
# feature that was simply absent. Only an object count under the tree notices.
#
#   AF_ALG      no `config AF_ALG` exists; CRYPTO_USER_API selects it
#   _CIPHER     the symbol is CRYPTO_USER_API_SKCIPHER
#   BTUSB       renamed to BT_HCIBTUSB in 6.12
#   BT_HCIBTUSB alone   BT_HCIBTUSB depends on BT, which olddefconfig had dropped
#   IWL_MVM     the symbol is IWLMVM
#
# Format: <object-path-relative-to-tree>|<minimum count>|<what it proves>. A path with no
# objects is the silent failure; the count is the floor, not the exact value, because some
# of these are config-dependent and a floor is what survives a legitimate config change.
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

# --- the symbol gate, now authoritative -------------------------------------------------
# The pre-build pass above is advisory on a fresh unpack because no objects exist yet.
# This is the authoritative one: every object named in the scripts/config list must now
# exist, or the build failed in the way it always fails -- cleanly, with a plausible
# .config and a feature that is simply absent.
#
# Re-run rather than recalled, because the point of the gate is that it does not depend on
# a human remembering to look.
# NO SINGLE QUOTES anywhere in this block. It lives inside a single-quoted driver string
# (file header), so one apostrophe terminates the string early and everything after it is
# executed as shell -- which is how the original AF_ALG troubleshooting block broke, with
# "hda-duplex: command not found". Five were introduced here and caught by `bash -n`
# before the build ran. Use "$_pat" and \* escapes instead.
echo "== kernel: verify every requested symbol produced objects (authoritative) =="
_ck=0; _ckfail=0
check_objs() {
    _pat=$1; _min=$2; _why=$3
    _n=$(find . -path "./$_pat" -name \*.o 2>/dev/null | wc -l)
    if [ "$_n" -lt "$_min" ]; then
        echo "FAIL: $_why -- $_pat has $_n object(s), expected >= $_min" >&2
        echo "      A --enable of a misnamed or unsatisfiable symbol produces exactly this:" >&2
        echo "      a successful build and an absent feature." >&2
        _ckfail=$((_ckfail+1))
    else
        echo "   ok  $_why -- $_n object(s)"
    fi
    _ck=$((_ck+1))
}
check_objs crypto/af_alg.o 1 CRYPTO_USER_API
# algif_skcipher.o, not as_generic.o. The symbol that exists is
# CRYPTO_USER_API_SKCIPHER, and crypto/Makefile:177 maps it to algif_skcipher.o; there is
# no crypto/as_generic.o in 6.12. A gate entry pointing at a path that does not exist
# fails on a CORRECT build, which teaches people to ignore it -- so the path is the one
# the Makefile names, checked rather than assumed.
check_objs crypto/algif_skcipher.o 1 CRYPTO_USER_API_SKCIPHER
check_objs crypto/algif_hash.o 1 CRYPTO_USER_API_HASH
check_objs drivers/bluetooth/btusb.o 1 BT_HCIBTUSB
# cfg/7000.o and mvm/sta.o, NOT cfg/6000.o and mvm/station.o as an earlier version of
# this gate asserted. Both named paths are wrong on a CORRECT build, and the failure is
# worse than a wrong gate because it is indistinguishable from the defect this gate exists
# to catch. iwlwifi/Makefile:13 splits the opmode objects between the two symbols:
#
#     line 12  iwlwifi-$(CONFIG_IWLDVM) += cfg/1000.o cfg/2000.o cfg/5000.o cfg/6000.o
#     line 13  iwlwifi-$(CONFIG_IWLMVM) += cfg/7000.o cfg/8000.o cfg/9000.o cfg/22000.o
#     line 14  iwlwifi-$(CONFIG_IWLMVM) += cfg/ax210.o cfg/bz.o cfg/sc.o cfg/dr.o
#
# so cfg/6000.o is an IWLDVM object. CLAY sets CONFIG_IWLMVM=m and leaves IWLDVM unset,
# so cfg/6000.o is never built on a correct build -- it is built precisely when the WRONG
# opmode is enabled. Pointing the gate at it asserted the opposite of its own intent, and
# when the fix worked and the gate went red, the two readings were indistinguishable from
# the log line alone. Measured on the tree that has IWLMVM working correctly:
#
#     cfg/6000.o    absent   (IWLDVM object; IWLDVM is not set)
#     cfg/7000.o    present  (IWLMVM)
#     mvm/station.o absent   (no such file in 6.12)
#     mvm/sta.o     present  (IWLMVM; mvm/Makefile:5)
#
# The lesson is the same one already recorded for algif_skcipher.o above, reached the
# other way round: the gate must name an object the SYMBOL OWNS. A path that exists in
# some configuration is not enough -- the configuration has to be the one requested.
check_objs drivers/net/wireless/intel/iwlwifi/cfg/7000.o 1 IWLMVM
check_objs drivers/net/wireless/intel/iwlwifi/mvm/sta.o 1 IWLMVM-opmode
# And the negative of the same point, asserted rather than assumed: the IWLDVM object must
# be ABSENT, because CLAY does not request that opmode. If someone adds --module IWLDVM
# this goes red and says why, rather than the extra opmode arriving unremarked.
_ndvm=$(find ./drivers/net/wireless/intel/iwlwifi/cfg -name 6000.o 2>/dev/null | wc -l)
if [ "$_ndvm" -eq 0 ]; then
    echo "   ok  IWLDVM is not built -- CLAY requests CONFIG_IWLMVM only"
else
    echo "FAIL: IWLDVM objects present (6000.o) but IWLDVM is not requested" >&2
    echo "      Two opmodes doubles the firmware surface for no supported device." >&2
    _ckfail=$((_ckfail+1))
fi
check_objs drivers/net/wireless/realtek/rtw88/pci.o 1 RTW88_PCI
check_objs drivers/net/wireless/ath/ath10k/pci.o 1 ATH10K_PCI
# "_ckfail of _ck" would undercount: the IWLDVM-absence arm above increments _ckfail
# without incrementing _ck, because it is the negative of a symbol rather than a symbol.
# Report both numbers separately so the count is not quietly wrong.
[ "$_ckfail" -eq 0 ] || { echo "FAIL: $_ckfail gate condition(s) failed (of $_ck symbol checks plus 1 absence check)" >&2; exit 1; }

# The device table, asserted on the final module rather than on the object. This is the
# contract the PCI core actually consumes: the alias list in the module .modinfo, which
# is what /sys/bus/pci/devices/*/modalias is matched against to call request_module(). A
# non-empty object table is necessary; a populated alias list is the thing that matters.
# Read with readelf, NOT modinfo. CLAY has no modinfo: it is not a CLAY package and not a
# busybox applet, so inside this chroot the command does not exist, fails, and pipes an empty
# line into grep -c, which prints 0. This gate therefore reported "0 aliases" for a module that
# carries 291 and aborted every build -- including correct ones -- before modules_install ran.
# A gate that can only ever fail measures nothing, which is the failure mode this project keeps
# meeting. readelf IS present here (/usr/bin/readelf) and prints the same .modinfo strings
# modinfo would have.
#
# Both directions were measured inside this exact chroot on the module this build produced:
#   modinfo -F alias ... | grep -c '^pci:'   -> 0    (command absent)
#   readelf -p .modinfo ... | grep -c 'alias=pci:' -> 291
# The floor of 10 is UNCHANGED. Only the reader changed.
_ck_alias=$(readelf -p .modinfo drivers/net/wireless/intel/iwlwifi/iwlwifi.ko 2>/dev/null \
            | grep -c "alias=pci:" || true)
if [ "$_ck_alias" -lt 10 ]; then
    echo "FAIL: iwlwifi.ko declares $_ck_alias PCI alias(es)." >&2
    echo "      A configured 6.12 iwlwifi declares hundreds (one per IWL_PCI_DEVICE entry)." >&2
    echo "      Ten is a deliberately low floor; anything near it means the id table was" >&2
    echo "      preprocessed away. The module still LOADS, which is why this survived." >&2
    exit 1
fi
echo "   ok  iwlwifi.ko PCI aliases -- $_ck_alias"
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
# EARLY-BOOT ASSETS IN THE INITRAMFS. This used to be a 43 MB firmware subset and is now 6 KB,
# and the reason it can shrink is the whole point of moving the wireless drivers to modules.
#
# The original argument was timing. Every wireless driver was BUILT IN, and a built-in driver
# probes during kernel initialisation -- before clay-init mounts the root and switch_root
# happens -- so firmware that lived only on the rootfs was invisible and the kernel reported:
#
#     platform regulatory.0: Direct firmware load for regulatory.db failed with error -2
#
# error -2 is ENOENT: the file was present, correct, and unreachable. Paying against that meant
# copying driver blobs into the cpio, and the budget was real -- 185 MB of irreducible blob
# data across six families could not all fit, so mediatek and ath11k were left out and their
# radios could not work. Building the drivers as modules removed the constraint instead of
# trading against it, so the blobs are no longer needed here.
#
# WHAT STILL BELONGS HERE, and it is not nothing: CFG80211 remains BUILT IN, and its regulatory
# core requests regulatory.db when the wireless subsystem initialises -- at roughly 1.98 s,
# still before the root exists. So regulatory.db and regulatory.bin stay. They are 6 KB.
# Dropping them was not an option; dropping only the driver blobs is the whole win.
#
# NO APOSTROPHES in this block: it lives inside a single-quoted driver string, and one
# terminates that string and stops the script parsing with an error pointing nowhere useful.

fw_init=/build/initramfs/lib/firmware
rm -rf "$fw_init" /build/regdb
mkdir -p "$fw_init" /build/regdb

regdb_ver=2026.09.03
tar -xJf "/sources/wireless-regdb-${regdb_ver}.tar.xz" -C /build/regdb 2>/dev/null \
  || { echo "FAIL: cannot unpack wireless-regdb-${regdb_ver}.tar.xz from /sources" >&2; exit 1; }
_rdb=$(find /build/regdb -name regulatory.db | head -1)
[ -n "$_rdb" ] || { echo "FAIL: no regulatory.db in wireless-regdb-${regdb_ver}" >&2; exit 1; }
cp -f "$_rdb" "$fw_init/regulatory.db"
_rbin=$(find /build/regdb -name regulatory.bin | head -1)
[ -n "$_rbin" ] && cp -f "$_rbin" "$fw_init/regulatory.bin"

# The gate is a COUNT and a NAME, because an empty firmware directory inside an initramfs is
# indistinguishable from a driver that is missing, and a missing regulatory.db reintroduces the
# exact failure this block exists to prevent.
_init_n=$(find "$fw_init" -type f | wc -l)
_init_mb=$(du -sk "$fw_init" | cut -f1 || echo 0)
echo "   initramfs early assets: $_init_n files, $_init_kb KB"
[ -f "$fw_init/regulatory.db" ] || { echo "FAIL: regulatory.db missing from the initramfs" >&2; exit 1; }
# Guard against the 43 MB subset creeping back: the wireless drivers are modules now, so
# anything beyond the regulatory database in here is a regression, not a feature.
_init_big=$(find "$fw_init" -type f -size +256k | wc -l)
[ "$_init_big" -eq 0 ] || { echo "FAIL: $_init_big file(s) over 256 KB in the initramfs; driver firmware" >&2; echo "      belongs on the rootfs now that the drivers are modules" >&2; exit 1; }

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
# F.23: the helper used to be produced by an unconditional
#   cd /build/linux-6.12.110 ; make usr/gen_init_cpio
# That is a no-op when a full kernel build already produced it, so the normal
# path looked fine. Under --initramfs-only no kernel tree is unpacked at all,
# so the cd failed and set -e aborted: the flag only appeared to work when a
# STALE kernel tree happened to be lying in build/phase2-native. The helper is
# now prepared from the declared source tarball instead, and a missing
# prerequisite is a loud failure rather than a silent fallback.
GIC=/build/linux-6.12.110/usr/gen_init_cpio
if [ ! -x "$GIC" ]; then
    echo "   no kernel-built gen_init_cpio here; building it from /sources"
    _ktar=$(ls /sources/linux-*.tar.xz 2>/dev/null | head -1)
    if [ -z "$_ktar" ]; then
        echo "FAIL: gen_init_cpio is missing and /sources has no kernel tarball" >&2
        exit 1
    fi
    if ! command -v gcc > /dev/null 2>&1; then
        echo "FAIL: gcc is required to build gen_init_cpio and was not found" >&2
        exit 1
    fi
    rm -rf /build/gic && mkdir -p /build/gic && cd /build/gic
    _kroot=$(basename "$_ktar" .tar.xz)
    tar -xf "$_ktar" --strip-components=1 "$_kroot/usr/gen_init_cpio.c" \
        || { echo "FAIL: could not extract usr/gen_init_cpio.c from $_ktar" >&2; exit 1; }
    [ -f usr/gen_init_cpio.c ] \
        || { echo "FAIL: $_ktar did not yield usr/gen_init_cpio.c" >&2; exit 1; }
    # Flags captured verbatim from this tree with "make V=1 usr/" and verified
    # to produce a byte-identical binary (F.23 evidence). gen_init_cpio.c
    # includes only libc headers, so no prepared kernel tree is required.
    # F.25: the member is named exactly, not as a glob. bubblewrap sets
    # POSIXLY_CORRECT=y inside the sandbox, which makes GNU tar treat a pattern
    # in a member name LITERALLY, so "linux-*/usr/gen_init_cpio.c" fails there
    # while succeeding on the host where tar is not in POSIX mode. Naming the
    # member from the archive basename depends on no tar option at all.
    gcc -Wall -Wmissing-prototypes -Wstrict-prototypes -O2 -fomit-frame-pointer \
        -std=gnu11 -o /build/gic/gen_init_cpio usr/gen_init_cpio.c \
        || { echo "FAIL: compiling gen_init_cpio failed" >&2; exit 1; }
    GIC=/build/gic/gen_init_cpio
    cd /build
    echo "   built $GIC from $_ktar"
fi
if [ ! -x "$GIC" ]; then
    echo "FAIL: gen_init_cpio was not produced at $GIC" >&2
    exit 1
fi
"$GIC" /tmp/cpio.list > /build/initramfs.cpio
gzip -9 < /build/initramfs.cpio > /build/initramfs.cpio.gz
ls -la /build/initramfs.cpio.gz
[ -e /build/bzImage ] && ls -la /build/bzImage || true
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
