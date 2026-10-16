#!/usr/bin/env bash
# QEMU Phase 0 smoke test: verify qemu-system-x86_64 can boot a trivial image.
#
# Builds a 512-byte real-mode boot sector (GNU as; nasm intentionally not a
# dependency), boots it headless in QEMU, and checks that the boot sector's
# marker string appears on COM1. The boot sector is the smallest useful proof
# that the QEMU install can execute code under the emulated BIOS.
#
# Run from any directory: bash scripts/verify-qemu.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by scripts/lib/qemu.sh.
. "$project_root/scripts/lib/qemu.sh"
out_dir="$project_root/build/qemu-smoke"
marker="CLAY-QEMU-SMOKE-OK"
img="$out_dir/smoke.img"

# --- prerequisites ------------------------------------------------------------
for cmd in as ld objcopy dd truncate timeout; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'ERROR: required tool not found: %s\n' "$cmd" >&2
        exit 1
    fi
done

# This is the one boot in the tree that attaches NO NIC -- it runs a 512-byte boot sector, so
# it has no use for `-netdev user`. It resolves through scripts/lib/qemu.sh anyway, so the
# chosen binary and its version are recorded in this log and a $QEMU override is honoured
# consistently with every other call site; the `user` backend is simply not required here.
qemu=$(clay_resolve_qemu_any) || { printf 'ERROR: no usable qemu-system-x86_64\n' >&2; exit 1; }

mkdir -p "$out_dir"

# --- build the boot sector ------------------------------------------------------
# Real-mode boot sector: prints $marker to COM1 (IRQ 4, port 0x3F8) then halts.
# Serial output is used instead of VGA so the result is capturable headless.
cat > "$out_dir/boot.S" <<'EOF'
# Trivial real-mode boot sector for the QEMU smoke test.
# Prints a fixed marker string to COM1 (port 0x3F8), then halts.
.code16
.text
.globl _start
_start:
    cli
    xorw %ax, %ax
    movw %ax, %ds
    movw %ax, %ss
    movw $0x7c00, %sp
    sti
    movw $message, %si
1:  lodsb
    orb %al, %al
    jz 2f
    movb %al, %cl
    call serial_putc
    jmp 1b
2:  hlt
    jmp 2b

# serial_putc: write the byte in %cl to COM1, waiting for the transmit
# holding register to be empty (line status register bit 5).
serial_putc:
    movw $0x3fd, %dx        # COM1 line status register (base 0x3F8 + 5)
3:  inb %dx, %al
    testb $0x20, %al        # bit 5: transmit holding register empty
    jz 3b
    movw $0x3f8, %dx        # COM1 data register
    movb %cl, %al
    outb %al, %dx
    ret

message:
    .asciz "CLAY-QEMU-SMOKE-OK\r\n"

.org 510
.word 0xaa55
EOF

as --32 -o "$out_dir/boot.o" "$out_dir/boot.S"
ld -m elf_i386 -Ttext 0x7c00 -o "$out_dir/boot.elf" "$out_dir/boot.o"
# Take only .text (must be exactly 512 bytes, ending 0x55 0xAA). GNU as adds a
# .note.gnu.property section that a plain raw dump would otherwise append.
objcopy -O binary -j .text "$out_dir/boot.elf" "$out_dir/boot.bin"

size=$(stat -c %s "$out_dir/boot.bin")
if [[ "$size" -ne 512 ]]; then
    printf 'ERROR: boot.bin is %s bytes, expected 512\n' "$size" >&2
    exit 1
fi

# --- assemble the raw disk image -------------------------------------------------
truncate -s 1M "$img"                          # 1 MiB raw disk, zero-filled
dd if="$out_dir/boot.bin" of="$img" conv=notrunc status=none

# --- boot it in QEMU, headless -----------------------------------------------------
# -serial stdio puts COM1 on this script's stdout. The boot sector halts after
# printing, so qemu never exits by itself; `timeout` bounds the run. TCG
# (software emulation) is used — KVM is optional and not needed for this test.
log="$out_dir/boot.log"
set +e
timeout 10 "$qemu" \
    -drive "format=raw,file=$img" \
    -display none -serial stdio -no-reboot \
    > "$log" 2>&1
rc=$?
set -e
# rc 124 = timeout ended a run that was HLT-looping (expected); rc 0 = qemu
# exited on its own — either way the marker string in the log is the verdict.
if grep -q -- "$marker" "$log"; then
    printf 'PASS: qemu-system-x86_64 booted a trivial image.\n'
    printf 'Serial output: %s\n' "$(tr -d '\r' < "$log" | grep -- "$marker")"
    printf 'Artifacts kept in: %s\n' "$out_dir"
    exit 0
fi
printf 'FAIL: marker %s not seen in QEMU output.\n' "$marker" >&2
printf 'QEMU log: %s (qemu exit code: %s)\n' "$log" "$rc" >&2
exit 1