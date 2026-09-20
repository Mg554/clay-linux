#!/usr/bin/env bash
# Phase 3: boot CLAY in QEMU on the HOST (QEMU runs outside the chroot; the
# kernel and initramfs were built inside it by chroot-build-kernel.sh).
#
# Modes:
#   bash scripts/run-qemu.sh            — automated boot test: 120 s to reach
#                                         a busybox shell; PASS on marker.
#   bash scripts/run-qemu.sh --interactive — hand the serial console to your
#                                         terminal (Ctrl-A X quits QEMU).
#
# Boot path: -kernel/-initrd (no disk image yet — that is Phase 4's installer).
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
native_dir="$project_root/build/phase2-native"
bzimage="$native_dir/bzImage"
initrd="$native_dir/initramfs.cpio.gz"

[[ -s "$bzimage" ]] || { echo "ERROR: $bzimage missing (run scripts/chroot-build-kernel.sh)" >&2; exit 1; }
[[ -s "$initrd"  ]] || { echo "ERROR: $initrd missing (run scripts/chroot-build-kernel.sh)" >&2; exit 1; }

qemu=$(command -v qemu-system-x86_64) || { echo 'ERROR: qemu-system-x86_64 not found' >&2; exit 1; }

# Accelerator: KVM when the host offers it, else pure emulation. (QEMU takes
# one -accel per flag; there is no kvm:tcg fallback syntax.)
accel=tcg
[[ -c /dev/kvm ]] && accel=kvm
common=(-m 512 -accel "$accel" -no-reboot
        -kernel "$bzimage" -initrd "$initrd"
        -append 'console=ttyS0 panic=-1')

if [[ "${1:-}" == "--interactive" ]]; then
    exec "$qemu" "${common[@]}" -display none -serial mon:stdio -monitor none
fi

# --- automated boot test -------------------------------------------------------
log="$native_dir/boot-serial.log"
timeout 120 "$qemu" "${common[@]}" -display none -serial "file:$log" -monitor none || true

echo "--- serial log tail ---"
tail -15 "$log" || true

if grep -q 'CLAY-BOOT-SHELL-OK' "$log" \
   && grep -q 'Linux version 6.12' "$log"; then
    echo "PASS: CLAY kernel 6.12 booted in QEMU and reached the busybox shell."
    exit 0
fi
echo "FAIL: boot marker not reached within 120 s — see $log" >&2
exit 1
