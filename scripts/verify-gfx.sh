#!/bin/bash
# verify-gfx.sh — prove CLAY renders a graphical desktop, with a terminal on it.
#
# Run after mkunion.sh:
#     bash scripts/verify-gfx.sh
#
# WHY THIS EXISTS
# ---------------
# Every other verification in this project ran QEMU with `-display none` and a serial
# console. That is right for testing a boot path, because a serial log is machine-readable
# and a framebuffer is not. But it had one consequence that went unnoticed for six phases:
# a Wayland session could be proven to START -- its IPC socket appears, CLAY-SESSION-READY
# is printed -- while not one pixel of it had ever been seen. "The compositor runs" and
# "the desktop is visible" are different claims, and only this script tests the second.
#
# The kernel made the gap invisible in the most literal way possible. Until Phase 17,
# CONFIG_FB was not set, so /dev/fb0 did not exist. The command line is console=ttyS0, so
# with no framebuffer the screen stayed at whatever the firmware left there. A screenshot
# taken then shows SeaBIOS and a black screen for the whole boot: the machine is running
# perfectly and displaying nothing at all.
#
# HOW THE SCREENSHOT IS TAKEN
# ---------------------------
# QMP `screendump` against `-vga std`. This host has no usable display backend: gtk, curses
# and vnc all fail for want of a display, and sdl cannot open /dev/input. So a windowed or
# VNC capture is unavailable. screendump needs neither -- it reads the guest scanout out of
# the emulated device. The guest gets a real Bochs VGA (which is why CONFIG_DRM_BOCHS is
# enabled in the kernel); the host gets no display at all.
#
# No -kernel/-initrd: the path through GRUB and the UEFI ESP is the one that has to work.
#
# The driving is in scripts/gfx-capture.py, because three of the things required do not
# work in shell and each failure looked exactly like a broken display stack rather than a
# broken test. Those are documented there; the short version is that `-serial file:` is
# output-only, that a QMP reply must be matched to its own request or screendump "succeeds"
# while writing nothing, and that the capture must be triggered by a boot-log marker rather
# than by a timer.
#
# What is asserted:
#   1. bochs-drm reported a real VGA, and a framebuffer size, in the boot log
#   2. CLAY-SESSION-READY -- a compositor is running
#   3. the screen is NOT blank: a bare text console is ~1% non-black, a rendered desktop
#      with a solid compositor background is most of it, because the background is itself
#      a colour
#   4. the framebuffer contains antialiased rendered content -- many distinct colours, not a
#      flat fill. This replaced an assertion that sway #1e1e24 was on screen, which was
#      right while the desktop was empty and wrong the moment a terminal covered it.
#
#   5. a TERMINAL is on the desktop, which is a stronger claim than 2-4: it proves the
#      compositor can start a client, that a client can map a window, and that the font
#      stack renders glyphs. A compositor alone can be up with nothing drawn on it.
set -eu
set -o pipefail
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native_dir="$project_root/build/phase2-native"
img="$native_dir/clay.img"
out_dir="${CLAY_GFX_OUT:-$native_dir}"
shot_ppm="$out_dir/shot.ppm"
shot_png="$out_dir/shot.png"
log="$out_dir/gfx-serial.log"

die() { echo "FAIL verify-gfx: $*" >&2; exit 1; }
say() { echo "== $*"; }

[[ -s "$img" ]] || die "no $img — run scripts/mkunion.sh first"
# The capture below boots with `-netdev user,id=n0`, and that backend is a compile-time choice
# inside QEMU, so "some qemu-system-x86_64 is on PATH" was never evidence that this script
# could run. Resolve a binary that has it, then pin it in QEMU= for gfx-capture.py so both
# processes record the same choice instead of each picking their own.
qemu=$(clay_resolve_qemu) || die "no qemu-system-x86_64 with the -netdev user backend"
export QEMU=$qemu
[[ -f /usr/share/OVMF/OVMF_CODE.fd && -f /usr/share/OVMF/OVMF_VARS.fd ]] \
    || die "OVMF firmware not found"
mkdir -p "$out_dir"

say "verify-gfx: booting, launching a terminal, capturing the screen"
rm -f "$shot_ppm" "$shot_png" "$log"
python3 "$project_root/scripts/gfx-capture.py" "$log" "$shot_ppm" || die "capture driver failed"

say "verify-gfx: converting and checking"
[[ -s "$shot_ppm" ]] || die "no screenshot was produced"
python3 "$project_root/scripts/ppm2png.py" "$shot_ppm" "$shot_png" 1 > "$out_dir/gfx-art.txt" 2>&1 \
    || die "could not convert the capture"
head -2 "$out_dir/gfx-art.txt" | sed 's/^/  /'

# The driver announces the display. These are separate greps rather than one pattern:
# `bochs-drm.*Found bochs VGA` looks reasonable and can never match, because the probe
# line and the discovery line are distinct dmesg entries. An assertion that cannot match
# is worse than none: it fails on a working system, and if loosened to "fix" that it would
# pass on a broken one.
grep -aq "bochs-drm" "$log" || die "bochs-drm never appeared in the boot log"
grep -aq "Found bochs VGA" "$log" || die "bochs-drm found no VGA device"
fbsize=$(grep -ao 'Framebuffer size [0-9]* kB' "$log" | head -1 | awk '{print $3}')
echo "  bochs-drm: ${fbsize:-?} kB framebuffer"

grep -aq "CLAY-SESSION-READY" "$log" || die "CLAY-SESSION-READY never appeared"
grep -aq "GATE:LAUNCHED" "$log" \
    || die "the terminal launcher did not report success; see $log"
grep -aq "Unable to retrieve socket path" "$log" \
    && die "swaymsg could not find sway's IPC socket (SWAYSOCK unset)"
echo "  terminal: $(grep -ao 'GATE:LAUNCH wayland-[0-9]* via [a-z0-9.-]*' "$log" | tail -1)"

python3 - "$shot_ppm" <<'PY' || die "the framebuffer is blank or a bare text console"
import sys
d = open(sys.argv[1], "rb").read()
px = d.split(b"\n", 3)[3]
total = len(range(0, len(px), 3 * 37))
ink = sum(1 for i in range(0, len(px), 3 * 37) if px[i:i + 3] != b"\0\0\0")
pct = 100.0 * ink / total
if pct < 5.0:
    print(f"  only {pct:.2f}% non-black: a text console or a blank screen, not a desktop")
    sys.exit(1)
print(f"  {pct:.2f}% of sampled pixels non-black (a rendered desktop, not a text console)")
PY

python3 - "$shot_ppm" <<'PY' || die "the screen does not look like a rendered desktop"
import sys
from collections import Counter
d = open(sys.argv[1], "rb").read()
px = d.split(b"\n", 3)[3]

# This check USED to assert that sway's configured background (#1e1e24, from
# /etc/sway/config) is on screen, and it was right at the time: the desktop was empty, so
# the background was what filled the framebuffer. The moment a terminal was launched it
# became wrong, because foot covers the whole screen and the background is behind it. The
# check failed on a BETTER screen, which is how a gate stops measuring what it is for.
#
# What replaced it measures something stronger and does not depend on what is on top:
# a rendered desktop with text has anti-aliased glyphs and several distinct colours. A
# compositor that came up and drew a flat fill has one or two. Counting distinct colours
# separates "compositor is running" from "compositor is drawing", which is the whole claim.
step = 3 * 17
cols = Counter(px[i:i + 3] for i in range(0, len(px) - 3, step))
if len(cols) < 12:
    print(f"  only {len(cols)} distinct colours sampled: a flat fill, not rendered content")
    sys.exit(1)
top = ", ".join(f"#{c.hex()}" for c, _ in cols.most_common(4))
print(f"  {len(cols)} distinct colours sampled -- antialiased text and multiple surfaces")
print(f"  dominant: {top}")
PY

echo
echo "PASS: CLAY renders a graphical desktop with a terminal on it"
echo "      framebuffer : bochs-drm, ${fbsize:-?} kB"
echo "      compositor  : sway, CLAY-SESSION-READY, antialiased content on screen"
echo "      client      : foot launched by swaymsg, window mapped and rendered"
echo "      screenshot  : $shot_png"