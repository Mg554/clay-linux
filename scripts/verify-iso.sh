#!/bin/bash
# verify-iso.sh — boot the CLAY ISO in QEMU and check it actually reaches a usable shell.
#
# Run after scripts/mkiso.sh:
#     bash scripts/verify-iso.sh
#
# WHY THIS IS A SEPARATE SCRIPT AND NOT A FLAG ON verify-uefi.sh
# --------------------------------------------------------------
# verify-uefi.sh attaches a raw disk image on virtio and checks the firmware finds the ESP
# on a partitioned device. The ISO needs none of that: it is a read-only CD-ROM, the
# firmware loads the El Torito UEFI image, and the initramfs has to find a FILESYSTEM IN A
# FILE and loop-mount it. Those are different mechanisms, so a disk that boots says nothing
# about whether the ISO boots, and vice versa.
#
# NO -kernel/-initrd here either, for the same reason as verify-uefi.sh: a direct kernel
# boot would bypass GRUB, the El Torito record and grub.cfg, which is precisely the path
# that has to work.
#
# ONE boot collects every claim. An earlier version of this script used two, and the
# second was broken in a way worth recording: it referenced its OVMF vars file before
# copying it, so the second boot had no firmware state and could not have worked. The
# login is scripted over the serial console instead, so one boot is enough and there is no
# second thing to get wrong.
#
# What is asserted, and why each one matters:
#   1. CLAY-ROOT-ISO-OK     the initramfs found the medium and loop-mounted the root. This
#                           is the claim the whole ISO design rests on, and the one thing
#                           the disk image cannot exercise.
#   2. CLAY-ROOT-MOUNT-OK   ABSENT. If it appears, the boot preferred a virtio disk and
#                           this run proved nothing about the ISO. No disk is attached, so
#                           its presence would mean the test is lying.
#   3. CLAY-INSTALLED-OK    switch_root reached the real init on the loop-mounted root.
#   4. a login prompt       a system that mounts its root and then dies is not a boot.
#   5. root mounted rw      a login prompt does not prove the root is writable. A read-only
#                           or truncated root (the 4 GiB ISO9660 file limit is a real
#                           constraint on the root image size) fails here and nowhere else.
set -eu
set -o pipefail
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native_dir="$project_root/build/phase2-native"
iso="$native_dir/clay.iso"

die() { echo "FAIL verify-iso: $*" >&2; exit 1; }
say() { echo "== $*"; }

[[ -s "$iso" ]] || die "no ISO at $iso — run scripts/mkiso.sh first"
# Not `command -v`: this boot attaches `-netdev user`, a compile-time choice inside QEMU, and
# the first qemu-system-x86_64 on PATH may not have it. The resolver picks one that does.
qemu=$(clay_resolve_qemu) || die "no qemu-system-x86_64 with the -netdev user backend"
firmware=/usr/share/OVMF/OVMF_CODE.fd
vars=/usr/share/OVMF/OVMF_VARS.fd
[[ -f "$firmware" && -f "$vars" ]] || die "OVMF firmware not found (need $firmware and $vars)"

work=$(mktemp -d "${TMPDIR:-/tmp}/verify-iso.XXXXXX")
trap 'rm -rf "$work"' EXIT
cp "$vars" "$work/VARS.fd"

# What to type once the login prompt appears. The probe is what turns "it booted" into
# "it is usable": the mount mode of / and whether a file can be created under /var.
probe=$(cat <<'PROBE'
echo "PROBE-ROOT-FS: $(awk '$2=="/"{print $1" "$3}' /proc/mounts)"
echo "PROBE-LOOP: $(awk '$2=="/"{print $9}' /proc/mounts)"
echo "PROBE-WRITE: $(touch /var/.iso-probe 2>/dev/null && echo writable || echo READONLY)"
rm -f /var/.iso-probe
echo "PROBE-KERNEL: $(uname -r)"
echo "PROBE-DONE"
PROBE
)

# Timings are generous on purpose. A CD-ROM under TCG reads slower than virtio, and a
# probe that fires before the prompt is simply lost, which would look like a failed boot.
# The ceiling is what bounds a hang.
say "verify-iso: booting $(basename "$iso") under OVMF"
set +e
{
    sleep 150                      # firmware, El Torito, GRUB, kernel, root mount, rc.boot
    printf 'root\n'                # the console login
    sleep 25
    printf '%s\n' "$probe"
    sleep 20
} | timeout 420 "$qemu" \
        -machine q35,accel=kvm:tcg -cpu max -m 3072 -smp 4 \
        -display none -serial stdio -no-reboot \
        -drive "format=raw,file=$firmware,if=pflash,readonly=on" \
        -drive "format=raw,file=$work/VARS.fd,if=pflash" \
        -cdrom "$iso" \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
        > "$work/boot.log" 2>&1
qemu_rc=$?
set -e
log="$work/boot.log"
say "verify-iso: guest exited with status $qemu_rc"

fail=0
check() {
    if grep -qE "$2" "$log"; then
        printf '  PASS  %-26s %s\n' "$1" "$(grep -oE "$2" "$log" | head -1)"
    else
        printf '  FAIL  %-26s not found\n' "$1"
        fail=1
    fi
}

say "verify-iso: boot path"
check "initramfs loop-mounted root" "CLAY-ROOT-ISO-OK"
check "switch_root reached real init" "CLAY-INSTALLED-ROOT-OK"
check "login prompt"               "clay login:|^login:"

# The negative assertion, which is the one that makes the positives mean anything.
if grep -q "CLAY-ROOT-MOUNT-OK" "$log"; then
    echo "  FAIL  boot preferred a disk        CLAY-ROOT-MOUNT-OK present; the ISO path was not exercised"
    fail=1
else
    printf '  PASS  %-26s %s\n' "no disk path taken" "the ISO root was the one used"
fi

say "verify-iso: the mounted root is usable"
check "root filesystem"  "PROBE-ROOT-FS:"
check "root is rw"       "PROBE-WRITE: writable"
check "probe completed"  "PROBE-DONE"

if [ "$fail" -ne 0 ]; then
    echo
    echo "--- last 40 lines of the boot log ---" >&2
    tail -40 "$log" >&2
    die "the ISO did not pass every check"
fi

echo
grep -oE "CLAY-ROOT-ISO-OK.*" "$log" | head -1 | sed 's/^/   /'
grep -E "PROBE-ROOT-FS:|PROBE-WRITE:|PROBE-KERNEL:" "$log" | head -3 | sed 's/^/   /'
echo
echo "PASS: the ISO boots under UEFI and its loop-mounted root is writable"
echo "      media:  $iso"
echo "      medium: $(du -m "$iso" | awk '{print $1}')MiB, boots as an ISO or dd to a stick (GPT hybrid)"
