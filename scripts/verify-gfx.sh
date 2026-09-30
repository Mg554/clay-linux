#!/bin/bash
# verify-gfx.sh — prove CLAY renders a graphical desktop, and capture a screenshot.
#
# Run after mkunion.sh:
#     bash scripts/verify-gfx.sh
#
# WHY THIS EXISTS
# ---------------
# Every other verification in this project ran QEMU with `-display none` and a serial
# console. That is right for testing a boot path, because a serial log is machine-readable
# and a framebuffer is not. But it had one consequence that went unnoticed for six phases:
# a Wayland session could be proven to START — its IPC socket appears, CLAY-SESSION-READY
# is printed — while not one pixel of it had ever been seen. "The compositor runs" and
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
# QMP `screendump` against `-vga std`. This host has no usable display backend: gtk,
# curses and vnc all fail for want of a display, and sdl cannot open /dev/input. So a
# windowed or VNC capture is not available. screendump needs neither — it reads the guest's
# scanout out of the emulated device. The guest gets a real Bochs VGA (which is why
# CONFIG_DRM_BOCHS is enabled in the kernel); the host gets no display at all.
#
# No -kernel/-initrd: the path through GRUB and the UEFI ESP is the one that has to work.
#
# TIMING, because getting this wrong is silent and looks like a broken display stack
# ------------------------------------------------------------------------------
# The first version of this script started QEMU, waited for the QMP socket, and
# immediately called screendump. The socket appears about ten seconds in, so the capture
# happened while the kernel was still booting: 640x480, 0.43% non-black, which is a bare
# text console, and the script reported the framebuffer was blank. Nothing was wrong with
# the display stack. The capture was simply 140 seconds early.
#
# So the capture is now triggered by the boot LOG reaching CLAY-SESSION-READY, not by a
# delay. A delay would be a guess about how long booting takes; the marker is a fact.
#
# What is asserted:
#   1. bochs-drm reported a real VGA, in the boot log
#   2. the framebuffer is NOT blank — a text console is ~1% non-black, a rendered desktop
#      with a solid compositor background is a large fraction, because the background is
#      itself a colour
#   3. sway's configured background (#1e1e24, from /etc/sway/config) is on screen, which
#      ties the pixels to the config file rather than to whatever happened to be there
#   4. a screenshot is written
set -eu
set -o pipefail
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
native_dir="$project_root/build/phase2-native"
img="$native_dir/clay.img"
out_dir="${CLAY_GFX_OUT:-$native_dir}"
shot_ppm="$out_dir/shot.ppm"
shot_png="$out_dir/shot.png"
max_wait=${CLAY_GFX_WAIT:-420}

die() { echo "FAIL verify-gfx: $*" >&2; exit 1; }
say() { echo "== $*"; }

[[ -s "$img" ]] || die "no $img — run scripts/mkunion.sh first"
qemu=$(command -v qemu-system-x86_64) || die "qemu-system-x86_64 not found"
firmware=/usr/share/OVMF/OVMF_CODE.fd
vars=/usr/share/OVMF/OVMF_VARS.fd
[[ -f "$firmware" && -f "$vars" ]] || die "OVMF firmware not found"

work=$(mktemp -d "${TMPDIR:-/tmp}/verify-gfx.XXXXXX")
trap 'rm -rf "$work"' EXIT
cp "$vars" "$work/VARS.fd"
serial="$work/serial.log"
sock="$work/qmp.sock"

say "verify-gfx: booting clay.img under OVMF with a Bochs VGA and no host display"
# A fifo for stdin so the serial console can be driven at the right moment, rather than on
# a fixed schedule that has to guess when the login prompt appears.
rm -f "$work/in"; mkfifo "$work/in"

"$qemu" \
    -machine q35,accel=kvm:tcg -cpu max -m 3072 -smp 4 \
    -display none \
    -vga std \
    -serial "file:$serial" \
    -monitor none \
    -qmp "unix:$sock,server,nowait" \
    -drive "format=raw,file=$firmware,if=pflash,readonly=on" \
    -drive "format=raw,file=$work/VARS.fd,if=pflash" \
    -drive "format=raw,file=$img,if=virtio" \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    < "$work/in" > /dev/null 2>&1 &
QPID=$!
exec 3> "$work/in"

cleanup() { exec 3>&- 2>/dev/null || true; kill $QPID 2>/dev/null || true; }
trap cleanup EXIT

# --- wait for the session, not for a number of seconds ---------------------------------
say "verify-gfx: waiting for CLAY-SESSION-READY (up to ${max_wait}s)"
t0=$(date +%s)
ready=0
while [ $(( $(date +%s) - t0 )) -lt "$max_wait" ]; do
    if grep -aq "CLAY-SESSION-READY" "$serial" 2>/dev/null; then ready=1; break; fi
    sleep 2
done
[[ "$ready" -eq 1 ]] || { tail -20 "$serial" >&2; die "CLAY-SESSION-READY never appeared"; }
echo "  session ready after $(( $(date +%s) - t0 ))s"

# --- log in and put a terminal on the compositor ---------------------------------------
# swaymsg is the session's own IPC client, so this is the compositor starting a client
# rather than a shell pretending to be a desktop.
#
# The launcher is transferred as base64 and run from a file rather than typed as a command.
# The first version typed it inline and it silently did nothing:
#     su clay -c '... swaymsg exec "foot -T CLAY bash -lc \"...\"'"
# which is four levels of quoting sent over a serial line a character at a time. It failed
# quietly, and the screenshot then showed an empty desktop which looks exactly like a
# compositor that renders nothing — the failure mode this script exists to detect, caused
# here by the test rather than the system. A file transfer has no quoting in it at all.
say "verify-gfx: launching foot into the running session"
# login is two lines, not one. agetty execs login, which prompts for the password, and
# root's password is set to "clay". Sending only the username leaves login waiting, so
# every subsequent command on the serial console is typed into a password prompt and
# discarded -- which is why the first two versions of this script produced an empty
# desktop and no error anywhere. The serial log is the only place the failure is visible,
# which is why the LAUNCH marker below is checked rather than assumed.
printf 'root\n' >&3
sleep 12
printf 'clay\n' >&3
sleep 15

LAUNCHER_B64=$(printf '%s' '#!/bin/sh
# Runs inside the compositor session, as the session user.
export XDG_RUNTIME_DIR=/run/user/1000
# WAYLAND_DISPLAY is whatever the compositor actually chose; do not assume it.
export WAYLAND_DISPLAY=$(ls -1 /run/user/1000/wayland-* 2>/dev/null | head -1 | xargs -r basename)
[ -n "$WAYLAND_DISPLAY" ] || { echo LAUNCH: no wayland socket >&2; exit 1; }
echo "LAUNCH: using $WAYLAND_DISPLAY" >&2
swaymsg exec "foot -T CLAY sh -c \"echo; echo CLAY-Linux 1.0; uname -srm; echo; echo renderer: \$WAYLAND_DISPLAY; echo; sleep 900\""
' | base64 -w0)

# 160 chars per write: long enough to be quick, short enough that a serial line with a
# small FIFO buffer will not drop characters mid-chunk.
CHUNK=160
printf "printf '%%s' '%s' > /root/launch.b64\n" "$(printf '%s' "$LAUNCHER_B64" | cut -c1-$CHUNK)" >&3
sleep 1
REST="${LAUNCHER_B64:$CHUNK}"
while [ -n "$REST" ]; do
    printf "printf '%%s' '%s' >> /root/launch.b64\n" "$(printf '%s' "$REST" | cut -c1-$CHUNK)" >&3
    REST="${REST:$CHUNK}"
    sleep 0.3
done
printf "base64 -d /root/launch.b64 > /root/launch.sh; chmod +x /root/launch.sh; echo READY; su clay -c /root/launch.sh; echo DONE\n" >&3
sleep 30

# Confirm the launcher actually ran. If it did not, say so here rather than letting the
# screenshot imply a rendering failure.
if grep -aq "LAUNCH: using wayland-" "$serial"; then
    echo "  launcher ran: $(grep -ao 'LAUNCH: using wayland-[0-9]*' "$serial" | tail -1)"
else
    echo "  WARNING: foot launcher did not report success; the screenshot will show a"
    echo "           bare desktop, which is NOT evidence of a rendering failure"
fi

# --- capture ----------------------------------------------------------------------------
say "verify-gfx: capturing the framebuffer"
SOCK="$sock" OUT="$shot_ppm" python3 - <<'PY'
import json, os, socket, time
for _ in range(60):
    if os.path.exists(os.environ["SOCK"]):
        break
    time.sleep(0.5)
s = socket.socket(socket.AF_UNIX)
s.connect(os.environ["SOCK"])
s.settimeout(30)


def qmp(cmd, **a):
    s.sendall(json.dumps({"execute": cmd, "arguments": a}).encode() + b"\n")
    deadline = time.time() + 25
    while time.time() < deadline:
        try:
            raw = s.recv(65536).decode("utf-8", "replace")
        except socket.timeout:
            return None
        for line in raw.splitlines():
            try:
                m = json.loads(line.strip())
            except ValueError:
                continue
            if "return" in m or "error" in m:
                return m
    return None


qmp("qmp_capabilities")
r = qmp("screendump", filename=os.environ["OUT"])
if not r or "error" in r:
    desc = (r or {}).get("error", {}).get("desc", "no reply")
    print(f"  screendump FAILED: {desc}")
s.close()
PY

exec 3>&- 2>/dev/null || true
kill $QPID 2>/dev/null || true
wait $QPID 2>/dev/null || true

[[ -s "$shot_ppm" ]] || die "no screenshot was produced ($shot_ppm)"
python3 "$project_root/scripts/ppm2png.py" "$shot_ppm" "$shot_png" 1 \
    > "$work/art.txt" 2>&1 || die "could not convert the capture"
head -2 "$work/art.txt" | sed 's/^/  /'

# The driver announces itself on separate lines, so these are two independent assertions
# rather than one regex. `bochs-drm.*Found bochs VGA` looks reasonable and can never
# match, because the probe line and the discovery line are distinct dmesg entries:
#     bochs-drm 0000:00:01.0: vgaarb: deactivate vga console
#     [drm] Found bochs VGA, ID 0xb0c5.
# An assertion that cannot match is worse than no assertion: it fails on a working system
# and, if it were ever loosened to "fix" the failure, it would pass on a broken one.
grep -aq "bochs-drm" "$serial" || die "bochs-drm never appeared in the boot log"
grep -aq "Found bochs VGA" "$serial" || die "bochs-drm found no VGA device"
echo "  bochs-drm: $(grep -ao 'Framebuffer size [0-9]* kB' "$serial" | head -1)"

python3 - "$shot_ppm" <<'PY' || die "the framebuffer is blank or a bare text console"
import sys
d = open(sys.argv[1], "rb").read()
px = d.split(b"\n", 3)[3]
idx = range(0, len(px), 3 * 37)
total = len(range(0, len(px), 3 * 37))
ink = sum(1 for i in idx if px[i:i + 3] != b"\0\0\0")
pct = 100.0 * ink / total
if pct < 5.0:
    print(f"  only {pct:.2f}% non-black: a text console or a blank screen, not a desktop")
    sys.exit(1)
print(f"  {pct:.2f}% of sampled pixels non-black (a rendered desktop, not a text console)")
PY

python3 - "$shot_ppm" <<'PY' || die "sway's configured background is not on screen"
import sys
d = open(sys.argv[1], "rb").read()
px = d.split(b"\n", 3)[3]
want = bytes((0x1e, 0x1e, 0x24))   # /etc/sway/config: output * bg #1e1e24 solid_color
total = 0
for i in range(0, len(px) - 3, 3 * 17):
    total += 1
    if px[i:i + 3] == want:
        print(f"  sway background #1e1e24 present (>= {100.0/total:.1f}% of sample)")
        sys.exit(0)
print("  #1e1e24 not found: the compositor background is not on screen")
sys.exit(1)
PY

echo
echo "PASS: CLAY renders a graphical desktop"
echo "      framebuffer : bochs-drm, $(grep -ao 'Framebuffer size [0-9]* kB' "$serial" | head -1 | awk '{print $3}') kB"
echo "      compositor  : sway, CLAY-SESSION-READY, background #1e1e24 on screen"
echo "      screenshot  : $shot_png"
