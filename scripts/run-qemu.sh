#!/usr/bin/env bash
# Phase 3: boot CLAY in QEMU on the HOST (QEMU runs outside the chroot; the
# kernel and initramfs were built inside it by chroot-build-kernel.sh).
#
# Modes:
#   bash scripts/run-qemu.sh              — automated boot test: 120 s to reach
#                                           a busybox shell; PASS on marker.
#   bash scripts/run-qemu.sh --installed  — boot the INSTALLED disk image
#     (build/phase2-native/clay.img, via mkunion.sh): expects
#     CLAY-INSTALLED-ROOT-OK from the real root + the shell marker.
#   bash scripts/run-qemu.sh --interactive [--installed] — serial console.
#
# Boot path: -kernel/-initrd always (no bootloader yet); --installed adds a
# virtio-blk root disk the initramfs mounts and switch_roots into.
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native_dir="$project_root/build/phase2-native"
bzimage="$native_dir/bzImage"
initrd="$native_dir/initramfs.cpio.gz"

[[ -s "$bzimage" ]] || { echo "ERROR: $bzimage missing (run scripts/chroot-build-kernel.sh)" >&2; exit 1; }
[[ -s "$initrd"  ]] || { echo "ERROR: $initrd missing (run scripts/chroot-build-kernel.sh)" >&2; exit 1; }

installed=0
interactive=0
gpu=0
for arg in "$@"; do
    case "$arg" in
        --installed) installed=1 ;;
        --interactive) interactive=1 ;;
        --gpu) gpu=1 ;;
        *) echo "ERROR: unknown flag $arg" >&2; exit 1 ;;
    esac
done

disk="$native_dir/clay.img"
extra=()
marker='CLAY-BOOT-SHELL-OK'
if (( installed )); then
    [[ -s "$disk" ]] || { echo "ERROR: $disk missing (run scripts/mkunion.sh)" >&2; exit 1; }
    # The disk may well BE the release artifact; that is not a licence to write to it.
# Never boot the release artifact as a WRITABLE guest disk. The guest's writes would land
# in the artifact itself and silently invalidate every gate that measures it later.
# A disposable copy is made instead, and the substitution is proved against the argv
# that actually launches -- realpath AND inode, so a symlink or hardlink to the artifact
# is caught too. Fail closed: if isolation cannot be established, do not boot at all.
    extra_name=$(basename "$disk" .img)
    boot_img=$(bash "$project_root/scripts/boot-disposable.sh" "$disk" "runq-$extra_name") || exit 1
    extra=(-drive "format=raw,file=$boot_img,if=virtio"
           -netdev user,id=net0 -device virtio-net-pci,netdev=net0)
    marker='CLAY-INSTALLED-ROOT-OK'
fi

# --gpu: add a KMS-capable virtio GPU so a Wayland session (seatd + sway) has
# somewhere to draw. Mesa's swrast renders in software, so no host `virgl=on` and
# no GPU passthrough is needed — this only provides the DRM device.
if (( gpu )); then
    extra+=(-device virtio-gpu-pci)
fi

# `-netdev user` is attached in --installed mode only (see `extra` above), and `user` is a
# compile-time choice inside QEMU: the first qemu-system-x86_64 on PATH may not have it, and
# the installed boot then dies in argument parsing. So the requirement follows the mode, and
# both modes resolve through scripts/lib/qemu.sh -- the chosen binary and its version are
# announced in this log either way.
if (( installed )); then
    qemu=$(clay_resolve_qemu) \
        || { echo 'ERROR: no qemu-system-x86_64 with the -netdev user backend' >&2; exit 1; }
else
    qemu=$(clay_resolve_qemu_any) \
        || { echo 'ERROR: qemu-system-x86_64 not found' >&2; exit 1; }
fi

# Accelerator: KVM when the host offers it, else pure emulation. (QEMU takes
# one -accel per flag; there is no kvm:tcg fallback syntax.)
accel=tcg
[[ -c /dev/kvm ]] && accel=kvm
common=(-m 512 -accel "$accel" -no-reboot
        -kernel "$bzimage" -initrd "$initrd"
        "${extra[@]}"
        -append 'console=ttyS0 panic=-1')

if (( interactive )); then
    exec "$qemu" "${common[@]}" -display none -serial mon:stdio -monitor none
fi

# --- automated boot test -------------------------------------------------------
log="$native_dir/boot-serial.log"
timeout 120 "$qemu" "${common[@]}" -display none -serial "file:$log" -monitor none || true

echo "--- serial log tail ---"
tail -15 "$log" || true

if grep -q "$marker" "$log" \
   && grep -q 'Linux version 6.12' "$log"; then
    echo "PASS: CLAY booted in QEMU ($marker)."
    exit 0
fi
echo "FAIL: boot marker not reached within 120 s — see $log" >&2
exit 1
