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

IMG = "/mnt/WD/testproject/build/phase2-native/clay.img"
FIRMWARE = "/usr/share/OVMF/OVMF_CODE.fd"
VARS = "/usr/share/OVMF/OVMF_VARS.fd"

log_path = sys.argv[1]
shot_path = sys.argv[2]
ready_timeout = int(os.environ.get("CLAY_GFX_WAIT", "420"))

sock_path = "/tmp/opencode/serial.sock"
qmp_path = "/tmp/opencode/serial.qmp"
for p in (sock_path, qmp_path):
    try:
        os.unlink(p)
    except OSError:
        pass

vfd, vcopy = f"/tmp/opencode/vars-{os.getpid()}.fd", f"/tmp/opencode/vars-{os.getpid()}-run.fd"
subprocess.run(["cp", VARS, vfd], check=True)

argv = [
    "qemu-system-x86_64",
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
    "-drive", f"format=raw,file={IMG},if=virtio",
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
