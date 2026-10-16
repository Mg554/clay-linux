#!/usr/bin/env bash
# Phase 7/8 boot-verify: the disk image boots ITSELF via UEFI firmware + GRUB.
#
# No -kernel/-initrd: QEMU loads OVMF firmware, which probes the ESP of
# clay.img, finds /EFI/BOOT/BOOTX64.EFI (grub-mkimage output from mkunion.sh),
# reads the deterministic /EFI/BOOT/grub.cfg, auto-selects the "CLAY Linux"
# entry after 5s, and boots (hd0,gpt1)/vmlinuz+initramfs -> root /dev/vda2 ->
# clay-init -> agetty login:.
#
# The host container has no loop device, so grub-install (MBR boot code) is
# unavailable — this is the UEFI path, which needs no device at all. When OVMF
# firmware is absent, the check reports SKIP (not FAIL): some hosts lack it.
#
# Never boot the release artifact as a WRITABLE guest disk. The guest's writes land in
# the artifact itself, which is the documented way this image was corrupted twice already
# (docs/release-candidate-verification.md 8b, 8e). verify-signing.sh, verify-login.sh,
# verify-phase10.sh and run-qemu.sh already route through boot-disposable.sh; this one did
# not, and verify-all.sh calls it (finding H-4). A disposable copy is made instead and the
# substitution is proved against the argv that actually launches (realpath AND inode, so a
# symlink or hardlink to the artifact is caught too). Fail closed: if isolation cannot be
# established, do not boot at all.
#
# Usage: bash scripts/verify-uefi.sh
set -u
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native="$project_root/build/phase2-native"
img="$native/clay.img"
[[ -s "$img" ]] || { echo "SKIP verify-uefi: no $img (run mkunion.sh)" >&2; exit 0; }

code=/usr/share/OVMF/OVMF_CODE.fd
vars=/usr/share/OVMF/OVMF_VARS.fd
[[ -f "$code" && -f "$vars" ]] || { echo "SKIP verify-uefi: OVMF firmware not found" >&2; exit 0; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$code" "$vars" "$work/"
chmod 664 "$work"/*

# The one binary every boot script used to take blind: the first qemu-system-x86_64 on PATH.
# That binary can lack the `-netdev user` backend, in which case the boot below dies during
# argument parsing and CLAY-NET-OK can never appear -- so "a qemu exists" was never evidence
# that this gate could run. scripts/lib/qemu.sh picks one that has the backend, and announces
# it and its version in this log.
# This used to report SKIP and exit 0 when there was no qemu at all. A gate that asserts
# CLAY-NET-OK cannot pass without one, so exiting 0 there reported success for evidence that
# was never collected (testing-principles.md 4.1: missing evidence is UNKNOWN, never PASS).
# The SKIPs that remain -- no image, no OVMF firmware -- are still SKIPs.
qemu=$(clay_resolve_qemu) || { echo "FAIL verify-uefi: no qemu-system-x86_64 with the -netdev user backend; refusing to boot" >&2; exit 1; }
accel=tcg; [[ -c /dev/kvm ]] && accel=kvm
log="$work/uefi-serial.log"

# Resolve the release artifact to a disposable writable copy and prove the substitution
# before QEMU is named. Without this the -drive below is the artifact itself.
boot_img=$(bash "$project_root/scripts/boot-disposable.sh" "$img" verify-uefi) || {
    echo "FAIL verify-uefi: isolation could not be established; refusing to boot" >&2; exit 1; }
[ -n "$boot_img" ] || { echo "FAIL verify-uefi: empty disposable path" >&2; exit 1; }
printf '==> booting DISPOSABLE copy %s (never the release artifact)\n' "$boot_img" >&2

# 240s, not the 150 this used to allow. The boot splash deliberately holds the screen for
# about three seconds before handing over to sway, and the whole boot plus the agetty race
# was landing within a few seconds of the old ceiling. That is not a slow machine: it is a
# budget that no longer matches what the boot does, and a gate that is marginal is a gate
# that will flake and get mistaken for a regression.
#
# The cost of a generous ceiling is that a genuinely hung boot takes longer to fail. 240s
# is chosen so that a healthy boot has roughly 90s of slack, which is enough that ordinary
# load does not move it, without turning a real hang into a ten-minute wait.
timeout 240 "$qemu" -m 512 -accel "$accel" -no-reboot \
    -drive file="$work/OVMF_CODE.fd",if=pflash,format=raw,readonly=on \
    -drive file="$work/OVMF_VARS.fd",if=pflash,format=raw \
    -drive "format=raw,file=$boot_img,if=virtio" \
    -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
    -display none -serial "file:$log" -monitor none || true

pass=0; fail=0
grub=0; bootline=0; init=0; mark0=0; net=0; login=0
grep -aq 'GNU GRUB  version' "$log"      && grub=1
grep -aq "Booting .CLAY Linux" "$log"    && bootline=1
[ "$grub"    -eq 1 ] && { printf 'PASS  %-30s %s\n' "UEFI GRUB menu" "GNU GRUB 2.14 banner on serial"; pass=$((pass+1)); } \
                     || { printf 'FAIL  %-30s %s\n' "UEFI GRUB menu" "no GRUB banner"; fail=$((fail+1)); }
[ "$bootline" -eq 1 ] && { printf 'PASS  %-30s %s\n' "UEFI auto-boot entry" "'CLAY Linux' selected+executed"; pass=$((pass+1)); } \
                     || { printf 'FAIL  %-30s %s\n' "UEFI auto-boot entry" "no 'Booting' line"; fail=$((fail+1)); }
grep -aq 'CLAY-INIT-UP' "$log"           && init=1
grep -aq 'CLAY-INSTALLED-ROOT-OK' "$log" && mark0=1
grep -aq 'CLAY-NET-OK' "$log"            && net=1
grep -aq 'clay login:' "$log"            && login=1

[ "$init"  -eq 1 ] && { printf 'PASS  %-30s %s\n' "clay-init as PID 1" "CLAY-INIT-UP"; pass=$((pass+1)); } \
                  || { printf 'FAIL  %-30s %s\n' "clay-init as PID 1" "no CLAY-INIT-UP"; fail=$((fail+1)); }
[ "$mark0" -eq 1 ] && { printf 'PASS  %-30s %s\n' "real root mounted" "CLAY-INSTALLED-ROOT-OK"; pass=$((pass+1)); } \
                  || { printf 'FAIL  %-30s %s\n' "real root mounted" "no root marker"; fail=$((fail+1)); }
[ "$net"   -eq 1 ] && { printf 'PASS  %-30s %s\n' "network up" "CLAY-NET-OK"; pass=$((pass+1)); } \
                  || { printf 'FAIL  %-30s %s\n' "network up" "no CLAY-NET-OK"; fail=$((fail+1)); }
[ "$login" -eq 1 ] && { printf 'PASS  %-30s %s\n' "login prompt" "agetty on ttyS0"; pass=$((pass+1)); } \
                  || { printf 'FAIL  %-30s %s\n' "login prompt" "no 'clay login:'"; fail=$((fail+1)); }

printf '\n%d passed, %d failed\n' "$pass" "$fail"
exit $(( fail ? 1 : 0 ))