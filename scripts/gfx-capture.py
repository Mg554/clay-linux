"""Boot clay.img with a real display, launch a terminal into the session, and capture
the screen.

This is the driver behind scripts/verify-gfx.sh. It exists as Python because three of the
things it has to do do not work in shell, and each failure looked exactly like a broken
display stack rather than a broken test:

  - `-serial file:LOG` is OUTPUT ONLY. Keystrokes on stdin are discarded, so three
    versions of this logged in successfully and silently never got a shell. A chardev
    socket is bidirectional.
  - QMP replies must be matched to their request. Reading the first reply after
    qmp_capabilities returns THAT reply for whatever command was sent next, so
    screendump reported success while producing no file.
  - The screen has to be captured on an event, not on a timer. Capturing ten seconds in,
    when QMP is ready, photographs the kernel mid-boot and reports the framebuffer blank.

Two more that are CLAY-specific and worth knowing:

  - Log in AS clay. Reaching clay from a root login fails twice over: `su` refuses with
    "Cannot drop the controlling terminal" (it wants its own controlling tty, which a
    serial console login does not have -- the same TIOCSCTTY constraint clay-init calls
    load-bearing), and CLAY's setpriv is the BusyBox applet, which has no --reuid.
  - swaymsg does not read WAYLAND_DISPLAY to find sway. It reads SWAYSOCK. With
    WAYLAND_DISPLAY set and SWAYSOCK unset it says "Unable to retrieve socket path" and
    exits, which looks like sway being broken.

Usage: gfx-capture.py <serial.log> <shot.ppm>
"""
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time

# Project paths are derived from this file's own location, never from a developer's
# absolute checkout path and never from the current working directory.
#
# Before this, the image and the disposable-boot helper were both pinned to the literal
# string "/mnt/WD/testproject/...". That is not a portability nit: it means the script ran
# against a *different* artifact than the one sitting next to it whenever the tree was
# copied, staged, or built in scratch. A scratch build would have booted and written the
# real release image while every surrounding path pointed somewhere else. The path this
# script actually opened has to be the path the tree it lives in would produce.
_HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT_ROOT = os.path.dirname(_HERE)
BOOT_DISPOSABLE = os.path.join(PROJECT_ROOT, "scripts", "boot-disposable.sh")
QEMU_RESOLVER = os.path.join(PROJECT_ROOT, "scripts", "lib", "qemu.sh")

FIRMWARE = "/usr/share/OVMF/OVMF_CODE.fd"
VARS = "/usr/share/OVMF/OVMF_VARS.fd"

USAGE = "Usage: gfx-capture.py [--img PATH] [--resolve-only] <serial.log> <shot.ppm>"


def die(msg):
    sys.exit("gfx-capture: " + msg)


def resolve_img(explicit):
    """Resolve the release image under an explicit, stated precedence.

        1. --img PATH        (command line, highest)
        2. $CLAY_GFX_IMG     (environment)
        3. <project>/build/phase2-native/clay.img   (default, relative to __file__)

    There is deliberately no fallback to any absolute developer path. If none of the
    three yields a readable regular file, this fails loudly rather than booting
    something it cannot identify.
    """
    source = "default"
    raw = explicit
    if raw is None:
        _env = os.environ.get("CLAY_GFX_IMG")
        if _env is not None:
            raw = _env
            source = "env:CLAY_GFX_IMG"
    if raw is None:
        raw = os.path.join(PROJECT_ROOT, "build", "phase2-native", "clay.img")
    if not raw:
        die("empty image path from " + source)
    path = os.path.abspath(raw)
    if not os.path.isabs(path):
        die("image path is not absolute after resolution: " + raw)
    if not os.path.exists(path):
        die("image does not exist (" + source + "): " + path)
    if not os.path.isfile(path):
        die("image is not a regular file (" + source + "): " + path)
    if not os.access(path, os.R_OK):
        die("image is not readable (" + source + "): " + path)
    return path, source


_argv = sys.argv[1:]
_explicit_img = None
_resolve_only = False
while _argv and _argv[0].startswith("--"):
    if _argv[0] == "--img":
        if len(_argv) < 2:
            die("--img requires a path\n" + USAGE)
        _explicit_img = _argv[1]
        _argv = _argv[2:]
    elif _argv[0] == "--resolve-only":
        # Prints the resolved configuration and exits WITHOUT booting. This exists so
        # path resolution can be tested from any working directory without a VM.
        _resolve_only = True
        _argv = _argv[1:]
    else:
        die("unknown option " + _argv[0] + "\n" + USAGE)

IMG, IMG_SOURCE = resolve_img(_explicit_img)

if not os.path.isfile(BOOT_DISPOSABLE):
    die("disposable-boot helper not found next to this script: " + BOOT_DISPOSABLE)
if not os.access(BOOT_DISPOSABLE, os.R_OK):
    die("disposable-boot helper is not readable: " + BOOT_DISPOSABLE)
if not os.path.isfile(QEMU_RESOLVER):
    die("qemu resolver not found next to this script: " + QEMU_RESOLVER)
if not os.path.isfile(FIRMWARE):
    die("OVMF firmware not found: " + FIRMWARE)
if not os.path.isfile(VARS):
    die("OVMF vars not found: " + VARS)

if _resolve_only:
    print(json.dumps({
        "project_root": PROJECT_ROOT,
        "script": os.path.abspath(__file__),
        "cwd": os.getcwd(),
        "img": IMG,
        "img_source": IMG_SOURCE,
        "boot_disposable": os.path.realpath(BOOT_DISPOSABLE),
        "positional": _argv,
    }, indent=2))
    sys.exit(0)


def resolve_qemu():
    """Ask scripts/lib/qemu.sh which qemu-system-x86_64 to run, and say so.

    The capture attaches `-netdev user,id=n0` below. That backend is a compile-time choice
    inside QEMU, so the bare name picked up whatever was first on PATH -- and on a host whose
    first QEMU was built without slirp, the boot died in argument parsing and the run looked
    like a broken display stack. The resolver picks a binary that has the backend, honours an
    explicit QEMU= override exclusively, and prints its rejections on stderr, which is why it
    is not run with capture_output.
    """
    if not os.path.isfile(QEMU_RESOLVER) or not os.access(QEMU_RESOLVER, os.R_OK):
        die("qemu resolver is not runnable: " + QEMU_RESOLVER)
    r = subprocess.run(["bash", QEMU_RESOLVER])
    if r.returncode != 0:
        sys.exit("gfx-capture: REFUSING to boot: no usable qemu-system-x86_64 "
                 "(see the resolver's report above)")

if len(_argv) < 2:
    die("expected <serial.log> <shot.ppm>\n" + USAGE)
log_path = _argv[0]
shot_path = _argv[1]
ready_timeout = int(os.environ.get("CLAY_GFX_WAIT", "420"))

# Which QEMU, decided before anything expensive happens: a host whose only QEMU lacks
# `-netdev user` should be refused before a 4.9 GB disposable copy is made, not after.
QEMU = resolve_qemu()

# Fail clearly rather than letting QEMU create a screenshot somewhere unintended.
for _p, _what in ((log_path, "serial log"), (shot_path, "screenshot")):
    _d = os.path.dirname(os.path.abspath(_p)) or "."
    if not os.path.isdir(_d):
        die("parent directory for %s does not exist: %s" % (_what, _d))

# Scratch sockets and the copied OVMF vars live under TMPDIR when it is set,
# so the bench never assumes one agent's private scratch directory.
_tmp = os.environ.get("TMPDIR", "/tmp")
sock_path = f"{_tmp}/serial.sock"
qmp_path = f"{_tmp}/serial.qmp"
for p in (sock_path, qmp_path):
    try:
        os.unlink(p)
    except OSError:
        pass

vfd, vcopy = f"{_tmp}/vars-{os.getpid()}.fd", f"{_tmp}/vars-{os.getpid()}-run.fd"
subprocess.run(["cp", VARS, vfd], check=True)

# Resolve the release image to a disposable copy, proving RELEASE_ARTIFACT != BOOT_TARGET
# by realpath AND inode. Fail closed rather than boot the artifact writable.
import subprocess as _sp, sys as _sys
_r = _sp.run(["bash", BOOT_DISPOSABLE, IMG, "gfx"],
              capture_output=True, text=True)
if _r.returncode != 0 or not _r.stdout.strip():
    sys.exit("gfx-capture: REFUSING to boot: artifact isolation failed: " + _r.stderr.strip())
boot_img = _r.stdout.strip()
print(f"[guard] booting disposable copy {boot_img} (never the release artifact)",
      file=sys.stderr)
for _l in _r.stderr.strip().splitlines():
    print(_l, file=sys.stderr)
argv = [
    QEMU,
    "-machine", "q35,accel=kvm:tcg",
    "-cpu", "max",
    "-m", "3072", "-smp", "4",
    "-display", "none",
    "-vga", "std",
    # A socket chardev is bidirectional; `-serial file:` is not.
    "-chardev", f"socket,id=ser,path={sock_path},server=on,wait=off",
    "-serial", "chardev:ser",
    "-monitor", "none",
    "-qmp", f"unix:{qmp_path},server,nowait",
    "-drive", f"format=raw,file={FIRMWARE},if=pflash,readonly=on",
    "-drive", f"format=raw,file={vfd},if=pflash",
    # Never attach the release artifact as a writable disk: boot a disposable copy and
    # prove the substitution before launching.
    "-drive", f"format=raw,file={boot_img},if=virtio",
    "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0",
]
proc = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

for _ in range(80):
    if os.path.exists(sock_path):
        break
    time.sleep(0.25)
else:
    proc.kill()
    raise SystemExit("serial socket never appeared")

ser = socket.socket(socket.AF_UNIX)
ser.connect(sock_path)
ser.settimeout(0.4)

log = open(log_path, "wb", buffering=0)
stop = threading.Event()


def reader():
    """Everything the guest emits, tee'd to the log. This thread is what makes a shell
    usable: without it the write side has no way to know a command finished."""
    while not stop.is_set():
        try:
            data = ser.recv(65536)
        except socket.timeout:
            continue
        except OSError:
            break
        if not data:
            break
        log.write(data)


t = threading.Thread(target=reader, daemon=True)
t.start()


def wait_for(pattern, timeout, what):
    """Block until a regex appears in the guest's output. Returns True/False."""
    end = time.time() + timeout
    while time.time() < end:
        try:
            with open(log_path, "rb") as f:
                if re.search(pattern.encode(), f.read()):
                    return True
        except OSError:
            pass
        time.sleep(1)
    print(f"  TIMEOUT waiting for {what} ({pattern})")
    return False


def send(line, pause=6):
    ser.sendall((line + "\n").encode())
    time.sleep(pause)


def qmp(cmd, **a):
    for _ in range(80):
        if os.path.exists(qmp_path):
            break
        time.sleep(0.25)
    s = socket.socket(socket.AF_UNIX)
    s.connect(qmp_path)
    s.settimeout(25)
    s.sendall(json.dumps({"execute": "qmp_capabilities"}).encode() + b"\n")
    time.sleep(0.5)
    # Drain the capabilities reply before sending the real command. Otherwise the loop
    # below returns the capabilities acknowledgement as though it were the command's, so
    # every call "succeeds" regardless of what it did. That is exactly what happened:
    # screendump reported success while producing no file at all.
    try:
        s.recv(65536)
    except socket.timeout:
        pass
    s.sendall(json.dumps({"execute": cmd, "arguments": a}).encode() + b"\n")
    deadline = time.time() + 20
    res = None
    while time.time() < deadline:
        try:
            raw = s.recv(65536).decode("utf-8", "replace")
        except socket.timeout:
            break
        for line in raw.splitlines():
            try:
                m = json.loads(line.strip())
            except ValueError:
                continue
            if "return" in m or "error" in m:
                res = m
                break
        if res:
            break
    s.close()
    return res


t0 = time.time()
print("  waiting for CLAY-SESSION-READY")
if not wait_for(r"CLAY-SESSION-READY", ready_timeout, "the session"):
    stop.set()
    proc.kill()
    raise SystemExit(1)
print(f"  session ready after {int(time.time() - t0)}s")

# --- log in AS THE SESSION USER -------------------------------------------------------
# Not as root and then drop privileges. Both routes to "become clay from a root shell"
# fail here, in instructive ways:
#   su clay -c ...        -> "su: Cannot drop the controlling terminal". su installs a new
#                           session and wants its own controlling tty; a serial console login
#                           does not provide one. This is the same TIOCSCTTY constraint
#                           clay-init documents as load-bearing.
#   setpriv --reuid=1000  -> "unrecognized option". CLAY's setpriv is the BusyBox applet,
#                           which exposes caps and no-new-privs but no uid/gid options.
# clay is the session user and its password is clay, so the whole problem disappears by
# logging in as the user the work is for.
print("  logging in on the serial console as clay")
send("clay", 10)
send("clay", 14)
send("echo GATE:LOGGED-IN id=$(id -un) xdg=$XDG_RUNTIME_DIR", 8)
wait_for(r"GATE:LOGGED-IN", 40, "the shell prompt")

# --- collect the diagnostics that matter before touching the display -----------------
# The chronyd double-start seen in the boot log is unexplained: nothing else in the tree
# starts chronyd, /run is a genuine tmpfs so no stale pidfile can survive a reboot, and
# rc.boot starts the daemon exactly once. Something in the boot is running a chronyd that
# rc.boot did not start, or rc.boot runs in a context that starts it twice.
print("  probing the chronyd state")
send("echo GATE:CHRONY; ps -eo pid,ppid,args 2>/dev/null | grep -c chronyd; "
     "ls -la /run/chrony/ 2>&1; cat /run/chrony/chronyd.pid 2>/dev/null; "
     "echo GATE:CHRONY-DONE", 12)
wait_for(r"GATE:CHRONY-DONE", 40, "the chronyd probe")

# --- put a terminal on the compositor ------------------------------------------------
# `su clay -c ...` fails here: "su: Cannot drop the controlling terminal". su wants to
# install a new session with its own controlling tty, and a serial console login does not
# give it one -- the same TIOCSCTTY constraint clay-init documents as load-bearing.
# setpriv drops uid/gid and supplementary groups with no tty involvement at all, which is
# exactly what is wanted here.
#
# Transferred as a file, not typed inline: `su clay -c '... swaymsg exec "foot ..."'` is
# four levels of shell quoting and it failed silently twice.
launcher = (
    "#!/bin/sh\n"
    "export XDG_RUNTIME_DIR=/run/user/1000\n"
    "WD=$(ls -1 /run/user/1000/wayland-* 2>/dev/null | head -1 | xargs -r basename)\n"
    "[ -n \"$WD\" ] || { echo GATE:NO-WAYLAND-SOCKET; exit 1; }\n"
    "export WAYLAND_DISPLAY=$WD\n"
    # swaymsg does NOT read WAYLAND_DISPLAY to find sway; it reads SWAYSOCK, and without\n"
    # it reports \"Unable to retrieve socket path\" while WAYLAND_DISPLAY is perfectly set.\n"
    "export SWAYSOCK=$(ls -1 /run/user/1000/sway-ipc.* 2>/dev/null | head -1)\n"
    "[ -n \"$SWAYSOCK\" ] || { echo GATE:NO-SWAYSOCK; exit 1; }\n"
    "echo GATE:LAUNCH $WAYLAND_DISPLAY via $(basename \"$SWAYSOCK\") as $(id -un)\n"
    "swaymsg exec 'foot -T CLAY sh -c \"echo; echo CLAY-Linux 1.0; uname -srm; echo; sleep 900\"'\n"
    "echo GATE:LAUNCHED\n"
)
b64 = subprocess.run(["base64", "-w0"], input=launcher.encode(),
                     stdout=subprocess.PIPE).stdout.decode()
CH = 160
ser.sendall(f"printf '%s' '{b64[:CH]}' > /home/clay/lb64\n".encode())
time.sleep(1)
rest = b64[CH:]
while rest:
    ser.sendall(f"printf '%s' '{rest[:CH]}' >> /home/clay/lb64\n".encode())
    rest = rest[CH:]
    time.sleep(0.3)

# Now logged in as clay, the launcher needs no privilege drop at all.
send("echo GATE:VARRUN; ls -ld /var/run; readlink /var/run; "
     "ls -la /var/run/chrony/ 2>&1 | head -6; echo GATE:VARRUN-DONE", 12)
wait_for(r"GATE:VARRUN-DONE", 40, "the /var/run probe")

send("base64 -d /home/clay/lb64 > /home/clay/l.sh; chmod 755 /home/clay/l.sh; "
     "/home/clay/l.sh", 20)
wait_for(r"GATE:LAUNCHED", 60, "the foot launcher")

print("  letting the terminal render")
time.sleep(25)

# Retry until the file is actually on disk. A QMP success reply is not proof: the file
# is what the gate reads, and "screendump ok" with no file is the failure that already
# happened once.
for attempt in range(3):
    try:
        os.unlink(shot_path)
    except OSError:
        pass
    r = qmp("screendump", filename=shot_path)
    time.sleep(2)
    if os.path.exists(shot_path) and os.path.getsize(shot_path) > 1000:
        print(f"  screendump -> {shot_path} ({os.path.getsize(shot_path)} bytes)"
              f" on attempt {attempt + 1}")
        break
    print(f"  screendump attempt {attempt + 1} produced no file: "
          f"{(r or {}).get('error', {}).get('desc', 'no reply')}")
else:
    print("  screendump never produced a file")

stop.set()
time.sleep(1)
log.close()
try:
    ser.close()
except OSError:
    pass
proc.kill()
proc.wait()
for p in (vfd, vcopy):
    try:
        os.unlink(p)
    except OSError:
        pass
print("  done")
