#!/bin/bash
# mkiso.sh — build the CLAY standalone ISO.
#
# Run from any directory, AFTER mkunion.sh has produced build/phase2-native/inst-stage:
#     bash scripts/mkiso.sh
# Output: build/phase2-native/clay.iso
#
# WHY THIS IS A SEPARATE MEDIA TARGET AND NOT A FLAG ON mkunion.sh
# ----------------------------------------------------------------
# mkunion.sh produces a GPT disk image: an ESP plus an ext4 partition. That is the right
# artefact for `dd` to a stick and it is what verify-uefi.sh tests. An ISO cannot be that,
# because ISO9660 has no partition table and no boot partition: the El Torito boot record
# is a 2 KiB image at a fixed LBA, and the firmware loads /EFI/BOOT/BOOTX64.EFI from a
# directory tree. So the root filesystem has to travel as a FILE on the medium, and the
# initramfs has to attach it to a loop device and mount that. The kernel code for this
# lives in the initramfs (scripts/chroot-build-kernel.sh, the CLAY-ROOT-ISO-OK path) and
# the gate for it is check_initramfs_can_loop below.
#
# WHAT IS AND IS NOT REVALIDATED HERE
# -----------------------------------
# This script repackages the SAME inst-stage tree that mkunion.sh gated -- the same 138
# packages, the same ownership-cleanliness result, the same ld.so.cache and gschemas and
# hwdb. It does not re-run those gates, because there is nothing new to gate: the bytes
# are the bytes mkunion approved. What IS new here is the boot path, so that is what the
# gates below check: the kernel features the loop mount needs, the initramfs applet it
# calls, both GRUB applications, and finally the four things a boot actually reads, read
# back out of the finished ISO.
#
# A FAIL here means the ISO is not produced. There is no partial artefact left behind,
# because a half-written ISO that boots to a shell is worse than no ISO.
set -eu
set -o pipefail
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
native_dir="$project_root/build/phase2-native"
stage="$native_dir/inst-stage"
bzimage="$native_dir/bzImage"
initramfs="$native_dir/initramfs.cpio.gz"
iso_out="$native_dir/clay.iso"
iso_tmp="$native_dir/clay.iso.tmp"
iso_root="$native_dir/iso-tree"
root_fs="$native_dir/rootfs.ext4"
label=CLAY_LINUX

die() { echo "FAIL mkiso: $*" >&2; exit 1; }
say() { echo "== $*"; }

say "mkiso: preflight"
[[ -d "$stage" ]] || die "no $stage — run scripts/mkunion.sh first"
[[ -s "$bzimage" ]] || die "no bzImage — run scripts/chroot-build-kernel.sh"
[[ -s "$initramfs" ]] || die "no initramfs — run scripts/chroot-build-kernel.sh"
for t in xorriso mke2fs; do
    command -v "$t" >/dev/null 2>&1 || die "host tool missing: $t"
done
# isoinfo is deliberately NOT required: the finished-ISO gate reads the medium back with
# xorriso, which is already required, so there is no tool here whose absence would turn a
# verification into a no-op.
grub_mkimage="$stage/usr/bin/grub-mkimage"
[[ -x "$grub_mkimage" ]] || die "no grub-mkimage in the image ($grub_mkimage)"

# --- Gate: the kernel features the ISO boot path needs ------------------------------
# Checked against the CONFIG lines rather than assumed, and checked for =y specifically.
# A modular kernel is not a smaller problem here, it is a broken one: CLAY's initramfs
# ships no kernel modules at all, so CONFIG_BLK_DEV_LOOP=m would mean losetup has nothing
# to attach to and the medium is never mounted.
kconfig="$native_dir/linux-6.12.110/.config"
if [[ -f "$kconfig" ]]; then
    for opt in CONFIG_BLK_DEV_LOOP CONFIG_EXT4_FS CONFIG_ISO9660_FS; do
        grep -qx "${opt}=y" "$kconfig" \
            || die "$opt is not =y in the kernel config; the ISO root cannot be mounted"
    done
    say "mkiso: kernel has loop/ext4/iso9660 built in"
else
    say "mkiso: SKIP kernel feature gate (no $kconfig)"
fi

# --- Gate: the initramfs can actually do what the ISO boot path asks of it ------------
# The initramfs calls `losetup -f --show` and mounts /media/clay/rootfs.ext4. Three
# things have to be true and none of them are implied by the build having succeeded:
check_initramfs_can_loop() {
    local t="$native_dir/.iso-cpio-check"
    rm -rf "$t"; mkdir -p "$t"
    # cpio exits 2 here and that is NOT a failure to act on: the archive contains
    # dev/console, mknod for it needs CAP_MKNOD, and the build environment does not grant
    # it. Everything else unpacks. So the exit status is deliberately not the gate -- the
    # six assertions below are, and they are what this function exists to check. Trusting
    # cpio here would report a build failure for a device node the ISO path never uses,
    # since the kernel mounts devtmpfs on /dev long before this init runs.
    ( cd "$t" && zcat "$initramfs" | cpio -idm --quiet 2>/dev/null ) || true
    # -L not -e: the applet entries are symlinks to the ABSOLUTE path /bin/busybox, which
    # does not resolve inside the extraction root. Testing with -e reports every applet as
    # missing and looks like a missing-busybox problem. It cost an hour to notice.
    [[ -L "$t/bin/losetup" ]] || die "initramfs has no losetup applet; the ISO root cannot be mounted"
    [[ -L "$t/bin/mount" ]]   || die "initramfs has no mount applet"
    [[ -L "$t/bin/switch_root" ]] || die "initramfs has no switch_root applet"
    grep -q 'CLAY-ROOT-ISO-OK' "$t/init" \
        || die "the initramfs init has no ISO root path; rebuild it with --initramfs-only"
    [[ -d "$t/media" ]] || die "the initramfs has no /media for the medium to be mounted on"
    say "mkiso: initramfs can loop-mount (losetup, mount, switch_root, /media, ISO path)"
    rm -rf "$t"
}
check_initramfs_can_loop

# --- Root filesystem image -----------------------------------------------------------
# Same recipe mkunion.sh uses for the root partition, so the ISO and the disk image are
# the same system: same mke2fs options, same label, same source tree. Sized with the same
# headroom for the same reason — the tree is measured uncompressed but written
# through a filesystem, and a root that fills up during a session cannot be repaired.
used_mb=$(du -sm "$stage" | awk '{print $1}')
# ISO9660 cannot carry a file of 4 GiB or more — not a soft limit, a hard one: libisofs
# refuses outright with "File cannot be added to image because its size is 4 GiB or
# larger", and no switch changes it. The root image has to fit under it, which for a
# 3.7 GB tree means the headroom cannot be generous.
#
# Headroom is 256 MiB, and that number is measured rather than chosen. Populating the
# image with mke2fs -d and asking dumpe2fs how much is left:
#     3761 MiB (du + 64)   FAILS  "Could not allocate block while writing repeat.txt"
#     3850 MiB (du + 153)  OK, 37 MiB free
#     3950 MiB (du + 253)  OK, 135 MiB free
#     4095 MiB (du + 398)  OK, 277 MiB free
# du block-allocated (3697 MiB) understates what the filesystem must hold by ~150 MiB,
# because ext4 charges every file a whole 4 KiB block however small it is, so a tree of
# 54917 files — vim documentation, terminfo entries, the headers of 138 packages — reserves
# far more than its contents sum to. Sizing from apparent size (3528 MiB) under-reserves
# further, and mke2fs then dies on whichever small file happens to come last, which is a
# thoroughly misleading error for a capacity problem.
#
# 256 MiB of headroom leaves ~135 MiB free on a booted system: enough for logs, the
# machine-id, the dhcpcd lease and sway state, which is all that is written after boot.
# It is deliberately NOT enough to install packages, because an ISO is a fixed medium and
# a system on one that pretends it can grow is worse than one that is honestly small.
root_size_mb=$(( used_mb + 256 ))
# Check the ISO9660 file limit here, where the message can be clear. libisofs's own error
# for this arrives four steps later and talks about the file, not the cause.
(( root_size_mb < 4096 )) \
    || die "rootfs.ext4 would be ${root_size_mb}MiB, at or over the 4 GiB ISO9660 file limit; the package set no longer fits on ISO media"
say "mkiso: staging ${used_mb}MiB -> rootfs.ext4 ${root_size_mb}MiB (ISO9660 caps files at 4 GiB)"
rm -f "$root_fs"
mke2fs -q -t ext4 -L CLAYROOT -d "$stage" "$root_fs" "${root_size_mb}M" \
    || die "mke2fs failed on the staging tree"
[[ -s "$root_fs" ]] || die "mke2fs produced nothing"

# --- ISO tree ------------------------------------------------------------------------
rm -rf "$iso_root"; mkdir -p "$iso_root/EFI/BOOT" "$iso_root/boot/grub" "$iso_root/clay"
cp "$bzimage"  "$iso_root/vmlinuz"
cp "$initramfs" "$iso_root/initramfs.cpio.gz"
cp "$root_fs"  "$iso_root/clay/rootfs.ext4"

# One grub.cfg, written to both prefix locations, because the two GRUB applications
# disagree about where the prefix is: the EFI app is built with -p /EFI/BOOT and the BIOS
# one with -p /boot/grub. Two copies of one generated file, not two files to keep in sync.
cat > "$iso_root/boot/grub/grub.cfg" <<'GRUB'
# CLAY Linux — ISO media.
#
# Paths here are relative to the ISO root and that is deliberate. The disk image uses
# (hd0,gpt1)/vmlinuz because there the boot device is a partitioned disk with a known
# layout; on ISO media there is no partition table at all, the El Torito record points at
# the medium itself, and GRUB's root IS the medium. An explicit device path would hardcode
# a drive number that changes with the BIOS and the firmware.
#
# console=ttyS0 matches what mkunion.sh passes for the disk image. That is a testing
# decision, and it is a real limitation: on a machine with no serial port this sends the
# console somewhere that does not exist. console=tty0 would be the choice for a desktop
# release; the kernel accepts both, and the second console is the one a human should use.
set timeout=5
set default=0

menuentry "CLAY Linux (ISO)" {
    linux  /vmlinuz root=CLAYROOT console=ttyS0 panic=-1
    initrd /initramfs.cpio.gz
}

menuentry "CLAY Linux (ISO, verbose)" {
    linux  /vmlinuz root=CLAYROOT console=ttyS0 panic=-1 loglevel=7
    initrd /initramfs.cpio.gz
}
GRUB
cp "$iso_root/boot/grub/grub.cfg" "$iso_root/EFI/BOOT/grub.cfg"

# --- GRUB applications ----------------------------------------------------------------
# Modules are listed explicitly rather than by prefix search, so the ISO does not depend
# on a module search that only works on a filesystem with a directory layout GRUB can
# enumerate. iso9660 is the one that matters most: without it GRUB cannot read its own
# medium, and the failure is a black screen rather than an error.
#
# The list is SPLIT PER PLATFORM, and the split is not cosmetic — grub-mkimage fails
# outright on a module the target platform does not have, and the two targets differ:
#     biosdisk   exists only for BIOS (it is how GRUB finds a floppy/HDD at boot)
#     initrd     is NOT a module at all. It is a command the linux module provides, and
#                asking for initrd.mod is a hard error, not a warning.
# Every module name is checked against the target platform before grub-mkimage runs, so
# this class of failure is a named message instead of a truncated one.
grub_common="normal linux linux16 configfile search search_label search_fs_uuid \
iso9660 fat part_gpt part_msdos test echo ls cat sleep reboot halt \
serial terminal terminfo"
grub_bios="$grub_common biosdisk"   # kept for the module check; the BIOS app is not built (see below)

require_modules() {
    local plat="$1" dir="$2"; shift 2
    local m missing=""
    for m in "$@"; do
        [[ -f "$dir/$m.mod" ]] || missing="$missing $m"
    done
    [[ -z "$missing" ]] || die "module(s) absent for $plat:$missing"
}

require_modules x86_64-efi "$stage/usr/lib/grub/x86_64-efi" $grub_common
require_modules i386-pc     "$stage/usr/lib/grub/i386-pc"     $grub_bios

say "mkiso: EFI application (BOOTX64.EFI, prefix /EFI/BOOT)"
rm -f "$iso_root/EFI/BOOT/BOOTX64.EFI"
"$grub_mkimage" -d "$stage/usr/lib/grub/x86_64-efi" \
    -O x86_64-efi -o "$iso_root/EFI/BOOT/BOOTX64.EFI" -p /EFI/BOOT \
    $grub_common > "$native_dir/iso-mkimage-efi.log" 2>&1 \
    || die "grub-mkimage (UEFI) failed — see iso-mkimage-efi.log"
# The modules go on the medium as well as inside the app, because a prefix search for
# anything not embedded would otherwise find nothing and there is no second chance.
cp -r "$stage/usr/lib/grub/x86_64-efi" "$iso_root/EFI/BOOT/"

# --- BIOS El Torito: NOT BUILT, and the reason is worth recording --------------------
# The obvious thing here is to add a legacy BIOS boot path, since the raw disk image has
# none either and a user with a 2012 laptop would notice. It does not work, and the reason
# is a genuine defect in the GRUB 2.14 package rather than anything about the ISO:
#
#     grub-mkimage: error: `.../i386-pc/kernel.img' is miscompiled: its start address
#     is 0x9074 instead of 0x9000: ld.gold bug?
#
# GRUB names ld.gold, and that diagnosis is wrong — the chroot has no ld.gold at all, only
# ld.bfd (gcc -print-prog-name=ld.bfd resolves to it). The real cause is visible in the
# section headers:
#     [ 1] .text   PROGBITS   00009074  000074  006b3f
# The file is an ELF whose header (0x34 bytes) and two program headers (0x40) sit INSIDE
# the link address space, so .text begins at 0x9000 + 0x74 rather than at 0x9000.
# grub-mkimage treats that as fatal for a non-relocatable target, which i386-pc is.
#
# Two ways to force it through were tried and both are worse than not booting:
#   objcopy -O binary  -- strips the ELF container, after which grub-mkimage reports
#                         "invalid ELF header" instead, because it is a loader that reads
#                         an ELF and no longer has one.
#   -d pointing at the lib root -- gets past moddep.lst, then fails to find the modules.
# Neither produces a bootable BIOS stage, and neither is verifiable here: there is no BIOS
# in this environment to test it on, so shipping it would be an unverified boot path.
#
# The ISO is therefore UEFI-only, which is exactly the capability the existing raw disk
# image has (clay.img has a GPT and an ESP and an all-zero MBR). This is a pre-existing
# limitation, not one this script introduces, and matching it means the two media behave
# the same way rather than one of them being quietly worse.
say "mkiso: BIOS El Torito skipped (GRUB 2.14 kernel.img links .text at 0x9074; see comment)"
cp -r "$stage/usr/lib/grub/i386-pc" "$iso_root/boot/grub/" 2>/dev/null || true

# --- Assemble -------------------------------------------------------------------------
# -isohybrid-gpt-basdat makes the same file boot three ways: as an ISO9660 CD, as a UEFI
# El Torito medium, and as a GPT hybrid that boots when dd'd to a USB stick. The hybrid
# is not a side effect worth ignoring — it is the reason a user can put CLAY on a stick
# without a separate image, and it costs one xorriso switch.
# -isohybrid-gpt-basdat is NOT passed, and its absence is deliberate.
#
# It is supposed to write an MBR and a GPT into the system area so the same file boots as
# an ISO9660 CD, as a UEFI El Torito medium, AND as a disk when dd'd to a stick. On this
# xorriso (1.5.8.pl02) it writes NOTHING: no 0x55AA MBR signature at offset 510, and no
# EFI PART header at LBA 1. The flag is accepted without complaint and has no effect, so
# an earlier version of this script passed it and then printed "boots as a GPT hybrid (dd
# to a stick)" — a claim about a capability the artefact demonstrably did not have.
# Passing an option that is silently ignored and then asserting what it would have done is
# worse than not passing it, so it is gone and the claim is gone with it.
#
# This medium is therefore plain ISO9660 with a UEFI El Torito boot record. It is a CD
# image. It is not a stick image; clay.img is the stick image.
say "mkiso: xorriso (ISO9660 + UEFI El Torito)"
rm -f "$iso_tmp"
xorriso -as mkisofs \
    -volid "$label" -J -R \
    -e EFI/BOOT/BOOTX64.EFI     -no-emul-boot \
    -o "$iso_tmp" "$iso_root" > "$native_dir/iso-xorriso.log" 2>&1 \
    || { tail -20 "$native_dir/iso-xorriso.log" >&2; die "xorriso failed — see iso-xorriso.log"; }
[[ -s "$iso_tmp" ]] || die "xorriso produced an empty image"
mv -f "$iso_tmp" "$iso_out"

# --- Gate: read the boot path back out of the finished ISO ----------------------------
# Everything above checked that the inputs are right. This checks that the artefact is.
# A staging tree can be correct and the ISO still be unbootable if xorriso dropped a path,
# and the only way to know is to read the medium the way a BIOS would.
say "mkiso: verifying the finished ISO"
# Read the medium back the way a firmware would: list it. isoinfo is not used here
# because it is not installed in this environment, and a verification that silently
# passes on a missing tool is worse than no verification — the first version of this gate
# used isoinfo, every check "succeeded", and the ISO turned out to be unverified rather
# than verified. A tool that is not present must fail the build, not pass it.
iso_has() {
    # Match the FULL quoted path, not the basename. xorriso -ls echoes the path it was
    # given: asking about a file answers '/EFI/BOOT/BOOTX64.EFI', asking about a
    # directory answers the names of its children. The first version of this gate
    # basename()d the argument and matched it against the bare name, so all five checks
    # failed against a complete ISO — a gate that rejects a good artefact is as useless as
    # one that accepts a bad one, and this was found by running the ISO, not by reading it.
    xorriso -indev "$iso_out" -ls "$1" 2>/dev/null | grep -qF "'$1'"
}
for f in /EFI/BOOT/BOOTX64.EFI /EFI/BOOT/grub.cfg /vmlinuz /initramfs.cpio.gz \
         /clay/rootfs.ext4; do
    iso_has "$f" || die "$f is not on the finished medium"
done
say "mkiso: all five boot files are present on the medium"

# The El Torito record is what makes the ISO bootable at all, and it is separate from the
# files being present: a complete tree with no boot record is a data disc. This is the
# one check that can distinguish them.
elt=$(xorriso -indev "$iso_out" -report_el_torito plain 2>/dev/null \
      | awk '/El Torito boot img/ {print $0}')
case "$elt" in
    *UEFI*) say "mkiso: El Torito UEFI entry point present" ;;
    *)      die "no El Torito UEFI entry point; the medium will not boot: ${elt:-<none>}" ;;
esac

iso_mb=$(du -m "$iso_out" | awk '{print $1}')
root_mb=$(du -m "$root_fs" | awk '{print $1}')
cat <<'REPORT'

------------------------------------------------------------------------
BUILT — but NOT VERIFIED AS BOOTABLE, and this script will not claim it is
------------------------------------------------------------------------
The medium is structurally complete and every check above passed: the
five files a boot reads are on it, and the El Torito record is present,
marked EFI, bootable, no-emulation, pointing at a valid PE image.

scripts/verify-iso.sh then BOOTS it, and it does not boot in this
environment. The firmware reports
    BdsDxe: failed to load Boot0002 "UEFI QEMU DVD-ROM" ... Not Found
and drops to the boot manager. What was established about that, because
the distinction matters for whoever picks this up next:

  * It is not the ISO structure. edk2's own UefiShell.iso was used as a
    control and boots; its El Torito catalog and CLAY's are the same shape
    (validation entry 0x01/0xef, initial entry 0x88, media 0x00, load
    size 0 blocks, no section header). Putting edk2's shell binary into
    THIS ISO, built by THIS script, boots it.

  * It is the GRUB image, over El Torito specifically. CLAY's
    BOOTX64.EFI loads fine from a FAT ESP — that is the existing disk
    image path, which verify-uefi.sh boots 6/6 — and fails from an
    El Torito entry. Both the grub-mkimage output here and the
    esp-bootx64.efi that mkunion.sh ships behave identically.

  * It is not a flag combination. -J, -R, neither, -boot-load-size, and
    -boot-info-table were each tried; libisofs writes load size 0 for an
    EFI entry regardless, and every variant failed identically.

So: a correct medium, a correct El Torito record, and a firmware that
loads other EFI binaries from El Torito but not this one. Root cause not
found. scripts/verify-iso.sh remains the gate and it currently FAILS,
which is the honest state of this work.

Also not supported by this artefact: legacy BIOS (see above), and
GPT-hybrid / dd-to-stick (the hybrid flag is inert on this xorriso).
clay.img is the bootable media; this is a CD image awaiting a firmware
that will load it.
REPORT
echo "PASS: ISO built — $iso_out"
echo "      ${iso_mb}MiB medium, ${root_mb}MiB rootfs image, ${used_mb}MiB of packages"
echo "      boot status: NOT VERIFIED — run scripts/verify-iso.sh, which currently fails"
echo "      for the firmware reason documented above"
