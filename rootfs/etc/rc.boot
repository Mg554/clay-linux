#!/bin/sh
# rc.boot — boot logic for the installed CLAY system (child of clay-init,
# or legacy PID-1 fallback on images without /sbin/init).
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# mark() -- emit a boot marker to the console AND to a durable log.
#
# The console alone is not a trustworthy channel for these markers, and this is not a
# hypothetical concern. The kernel writes to the same serial console with its own timestamps,
# and the two streams are interleaved BY THE BYTE. A marker came out as:
#
#     clay-session-run: CLAY-SESSION-R[   11.698604] ath10k_pci: Unknown symbol ath10k_ce_a
#     EADY (sway IPC s[   11.702900] ath10k_pci: Unknown symbol ath10k_warn (err -2)
#
# "CLAY-SESSION-READY" was never present on the wire in any contiguous form. The subsystem was
# fine; the evidence was destroyed in transit. No amount of harness cleverness recovers a
# marker the kernel has overwritten, and de-interleaving cannot work because the interleaving
# happens mid-token.
#
# The volume of kernel output that caused it was itself a defect (386 unresolved-symbol errors
# during module load), so that will be fixed at the source. But a marker that only exists on a
# console shared with kernel printk is fragile by construction, and the same reasoning already
# applies to the installer, whose state log lives on its own disk for exactly this reason.
#
# Appended to /var/log/clay-boot.log, which is on the installed disk, so the host can read the
# boot result with debugfs without depending on a serial connection at all. Console output is
# unchanged: the log is additional, never a replacement.
mark() {
    printf '%s\n' "$*"
    printf '%s\n' "$*" >> "$_clay_boot_log" 2>/dev/null || true
}
# /var/log is created explicitly rather than assumed. If it is missing, every append fails
# silently, the durable log never appears, and the boot looks unverifiable from the host -- a
# failure mode that would be easy to misread as "the disk did not get written" when in fact
# only the log directory was absent.
mkdir -p /var/log 2>/dev/null || true
_clay_boot_log=/var/log/clay-boot.log
: > "$_clay_boot_log" 2>/dev/null || true

mark CLAY-INSTALLED-ROOT-OK

# Phase 8: the image ships root-owned (the chroot userns build maps every
# staged file to uid 0). The system is real now, so give each named user
# their home back, per the numeric ids in /etc/passwd (chown by number:
# no NSS ordering dependency, and this runs as root before any login).
awk -F: '$3 >= 1000 { print $1, $3, $4 }' /etc/passwd | while read -r u u1 g; do
    [ -d "/home/$u" ] && chown -R "$u1:$g" "/home/$u"
done

# pseudo-filesystems for the real root: sanity mounts (clay-init already
# mounted these; on the legacy PID-1 path they are needed). /dev via
# devtmpfs so console/random/tty* are real devices.
mount -t proc     proc     /proc 2>/dev/null || true
mount -t sysfs    sysfs    /sys  2>/dev/null || true
mount -t devtmpfs devtmpfs /dev  2>/dev/null || true

# /dev/fd, /dev/stdin, /dev/stdout, /dev/stderr.
#
# devtmpfs creates device nodes and nothing else; these four are symlinks into /proc/self/fd
# that every other distribution gets from systemd-tmpfiles or an init script. CLAY has neither,
# and nothing in this tree created them: measured on an INSTALLED system, `ls /dev/fd` answers
# "No such file or directory".
#
# What that costs, measured: bash's process substitution -- `while ...; done < <(cmd)` -- opens
# /dev/fd/63 for the pipe, so every process substitution in a script fails. `clay-pkg upgrade-all`
# died inside its staged upgrade with
#
#     /usr/bin/clay-pkg: line 617: /dev/fd/63: No such file or directory
#     awk: fatal: cannot open file `/tmp/clay-pkg.XXXXXX/newfiles' for reading: No such file or directory
#
# The second line is the first one's consequence, not a second defect: the failed redirection
# ends the script under `set -e`, the EXIT trap removes the private staging directory, and the
# awk that was forked for the substitution then finds its input gone. /tmp was NOT the problem
# -- the same probe measured a 985 MB tmpfs at 1% used.
#
# Created here, right after the devtmpfs mount that defines /dev, and asserted below: a missing
# /dev/fd breaks every shell tool that uses process substitution, and the only symptom is a
# line-number error inside some other program.
ln -sf /proc/self/fd   /dev/fd      2>/dev/null || true
ln -sf /proc/self/fd/0 /dev/stdin   2>/dev/null || true
ln -sf /proc/self/fd/1 /dev/stdout  2>/dev/null || true
ln -sf /proc/self/fd/2 /dev/stderr  2>/dev/null || true
if [ -e /dev/fd/0 ] && [ -e /dev/stdout ]; then
    echo "CLAY-DEVFD-OK (/dev/fd -> /proc/self/fd)"
else
    echo "CLAY-DEVFD-FAIL: /dev/fd/0 does not resolve; process substitution is broken on this system"
fi

# /dev/pts and /dev/shm MUST be mounted here, after the devtmpfs remount above,
# and not by clay-init. A devpts superblock mounted before the remount belongs
# to the previous devtmpfs instance: its ptmx device registers against a /dev
# that is no longer mounted, so /dev/pts/ptmx is never created and every
# openpt() fails with ENXIO ("out of pty devices") even though /dev/ptmx exists
# and /proc/mounts still lists devpts. init itself needs neither, so doing this
# in rc.boot is both correct and free.
#
# Do not pass newinstance: this kernel lacks CONFIG_DEVPTS_MULTIPLE_INSTANCES,
# so there is exactly one devpts superblock and asking for another detaches
# ptmx from the one that is actually mounted.
mkdir -p /dev/pts /dev/shm
# An existing /dev/pts is UNMOUNTED first, because `mount -t devpts` on an
# already-mounted directory is a silent no-op and `|| true` hides it.
#
# The kernel mounts devpts itself, with the defaults:
#     devpts /dev/pts devpts rw,seclabel,nosuid,noexec,relatime,mode=620,ptmxmode=666
# Note mode=620. So by the time this line runs there is already a devpts
# superblock whose `mode=` is 620, a second mount of the same type over it changes
# nothing, and the mode option on the next line is simply discarded. Which is
# exactly what was observed: /proc/mounts on a real boot carried gid=5 and
# ptmxmode=666 -- both from this line -- alongside mode=620, which is not.
#
# A lazy detach is enough and is the safe form: nothing is holding /dev/pts yet at
# this point, so the unmount succeeds outright, and if something does hold it the
# tree is detached anyway rather than blocking the boot.
umount -l /dev/pts 2>/dev/null || true
mount -t devpts devpts /dev/pts -o gid=5,mode=0666,ptmxmode=0666 2>/dev/null || true
#
# mode=0666, not mode=0620, and the reason is that a chmod is not sufficient on its own.
#
# `mode=` is the devpts superblock's default for the nodes it creates, so with 0620 every
# node devpts (re)creates comes out 0620 root:tty -- /dev/pts/ptmx among them. That gives
# a group member WRITE but not READ, and open("/dev/ptmx", O_RDWR) needs both, so every
# unprivileged PTY allocation fails EACCES:
#     foot:   err: terminal.c:1195: failed to open PTY: Permission denied
#     script: failed to create pseudo-terminal: Permission denied
# The compositor, the panel and the session bus are all healthy while no terminal
# emulator can ever open, which is why this took a whole phase to find: it is found by
# running foot, and by nothing else.
#
# ptmxmode=0666 does NOT fix this. It governs /dev/pts/ptmx (the slave multiplexer inside
# the superblock, which is then correct) and not /dev/ptmx (the master, whose node comes
# from devtmpfs at the classic 0620 root:tty). Two devices, one option, and the option
# names the one that already worked.
#
# The trade-off is stated rather than hidden: pts slaves then default to 0666 rather than
# 0620, so any process on the box can read another's terminal. For a single-seat system
# whose one unprivileged user owns the session that is the intended shape, and several
# minimal distros mount it this way. On a multi-user box 0620 is the better default.
#
# /dev/ptmx is also made a symlink to pts/ptmx, which is what util-linux documents ("All
# mounts of devpts without the newinstance option share the same superblock. To use this
# option effectively, /dev/ptmx must be a symbolic link to pts/ptmx") and what every
# distribution ends up with -- arranged by udev there. CLAY has no udev rules daemon, so
# it is arranged here, and the result is verified and reported rather than assumed.
if [ ! -L /dev/ptmx ]; then
    rm -f /dev/ptmx 2>/dev/null && ln -s pts/ptmx /dev/ptmx 2>/dev/null || true
fi
pty_tries=0
while [ "$pty_tries" -lt 20 ]; do
    pty_tries=$((pty_tries + 1))
    case "$(stat -c '%a' /dev/pts/ptmx 2>/dev/null || echo)" in
        666|666*) break ;;
        "") : ;;
        *) chmod 0666 /dev/pts/ptmx 2>/dev/null || true ;;
    esac
    sleep 0.1
done
pty_final=$(stat -c '%a' /dev/pts/ptmx 2>/dev/null || echo absent)
case "$pty_final" in
    666*)
        mark "CLAY-PTMX-OK (pts/ptmx=$pty_final, /dev/ptmx -> $(readlink /dev/ptmx 2>/dev/null))"
        ;;
    *)
        mark "CLAY-PTMX-FAIL (pts/ptmx=$pty_final after $pty_tries tries)"
        echo "  no unprivileged process can allocate a PTY; no terminal emulator will work"
        ;;
esac
# /dev/shm: POSIX shm_open() target, and wlroots allocates a shm file per DRM
# format for the dmabuf table -- without it wlroots logs "Failed to allocate shm
# file for format table" and sway then segfaults during renderer setup. Half of
# RAM, floored at 16 MiB so a small VM still fits one 1024x768 frame.
shm_mb=$(awk '/^MemTotal:/{printf "%d", $2/1024/2; exit}' /proc/meminfo 2>/dev/null)
[ -n "$shm_mb" ] || shm_mb=64
[ "$shm_mb" -ge 16 ] 2>/dev/null || shm_mb=16
mount -t tmpfs -o "size=${shm_mb}m,mode=1777,nosuid,nodev" tmpfs /dev/shm 2>/dev/null || true

# --- udev --------------------------------------------------------------------
# Started here because PipeWire's ALSA backend is otherwise blind to hardware.
# spa/plugins/alsa/alsa-udev.c enumerates sound devices through libudev and
# discards any that lack the SOUND_INITIALIZED property, which is written by
# udevd's rules and by nothing else. Device NODES come from devtmpfs; this is
# about the PROPERTIES the audio stack reads. Verified below rather than assumed,
# because the failure mode with udevd missing is completely silent: ALSA shows a
# working card, PipeWire shows none.
if [ -x /usr/lib/systemd/systemd-udevd ] && [ -x /usr/bin/udevadm ]; then
    mkdir -p /run/udev
    /usr/lib/systemd/systemd-udevd --daemon >/dev/null 2>&1
    # Replay 'add' for everything already present (devtmpfs created the nodes
    # before udevd started), then wait for the queue to drain. Bounded, because
    # a hang here would be indistinguishable from a missing udevd.
    udevadm trigger --action=add >/dev/null 2>&1
    udevadm settle --timeout=15 >/dev/null 2>&1
    if [ -d /run/udev/data ] && [ -n "$(ls -A /run/udev/data 2>/dev/null)" ]; then
        mark CLAY-UDEV-OK
    else
        mark "WARN: udevd started but /run/udev/data is empty (PipeWire will not see sound cards)"
    fi
else
    mark "NOTE: udevd not installed -- PipeWire will not enumerate ALSA hardware"
fi

# /etc/machine-id -- the D-Bus bus derives its identity from this, and
# dbus-broker-launch will not start without it. Generated on FIRST BOOT rather
# than baked into the image: a machine-id in the image is identical on every
# machine cloned from it, and D-Bus treats a duplicate id as two machines being
# the same host. /var/lib/dbus/machine-id is the historical location; keep the
# two in step the way dbus/machine-id-setup does.
if [ ! -s /etc/machine-id ]; then
    if [ -x /usr/bin/dbus-uuidgen ]; then
        /usr/bin/dbus-uuidgen > /etc/machine-id 2>/dev/null || true
    fi
    if [ -s /etc/machine-id ]; then
        mkdir -p /var/lib/dbus
        cp -f /etc/machine-id /var/lib/dbus/machine-id
        chmod 444 /var/lib/dbus/machine-id
        mark CLAY-MACHINEID-OK
    else
        mark "WARN: could not generate /etc/machine-id (dbus-uuidgen missing?)"
    fi
fi

hostname "$(cat /etc/hostname 2>/dev/null || echo clay)"

ip link set lo up
ip link set eth0 up

# DHCP (QEMU user net serves 10.0.2.0/24).
#
# dhcpcd, not busybox udhcpc. udhcpc was fine for what it did, and it did it, but it
# is a busybox applet behind a symlink: one shot, no lease persistence, no pidfile, no
# hooks, and it exits when it is done. dhcpcd is a client daemon that stays running,
# renews, and can be told to reconfigure.
#
# dhcpcd does not run a lease SCRIPT; it runs HOOKS named for what just happened, in
# /etc/dhcpcd-hooks/. The bounds are deliberate, and they are the reason this is not
# simply `dhcpcd eth0`:
#   -b     fork into the background, so rc.boot is not blocked by the lease
#   -4     IPv4 only. QEMU's user net serves IPv4 only, and dhcpcd's IPv6 path can sit
#          in accept-dad on a link with no RA: a boot that hangs for seconds and then
#          carries a link-local address. This is a bounded environment, not a general
#          one, so IPv4 is the honest choice and saying so is better than pretending.
#   -t 30  seconds to wait for a lease before giving up. This is the flag that keeps a
#          dead NIC from hanging the boot, which is what the old `-t 5 -T 1` on udhcpc
#          was for -- and it is a TIMEOUT IN SECONDS, not a retry count. dhcpcd's own
#          default is 30, so this states the bound rather than changing it.
#
# NOT -T. The first attempt passed `-T 2`, and `dhcpcd --help` says:
#     [-t, --timeout seconds]        <- a bound
#     ...and -T appears only inside the boolean cluster [-146ABbDdEGgHJKLMNPpqTV],
#     where it means "test the interface by sending a maximum-size discover".
# So `-T` consumes no argument, the `2` after it became a POSITIONAL argument, and
# dhcpcd tried to configure an interface literally named "2". The result was
#     invalid vendor format: eth0
# and no lease, ever. An option that silently reinterprets the next argument as an
# interface name is worth writing down, because the error message points nowhere near
# the cause.
# -b RETURNS IMMEDIATELY, and that is the second trap on this line. The old client was
# `udhcpc -q`, where -q means "quit after obtaining a lease", so it blocked until it had
# an address and the check below could rely on one already being there. `-b` is
# "background": dhcpcd forks and this script carries on immediately, so a straight
# `ip -4 addr show eth0` at this point races the lease and loses. The result was
# eth0 with no address and no route, while dhcpcd went on to get a lease a second later.
#
# So: wait for the lease, bounded, rather than assuming one. 30s is generous for a
# server on the local segment and still bounded, so a dead NIC cannot hang the boot --
# which was the whole point of the retry and backoff flags above.
# setsid, and it is load-bearing. -b forks but does NOT create a new session, so
# dhcpcd stayed in rc.boot's process group with the console as its controlling
# terminal. rc.boot ends with `exit 0`, that session's leader goes away, and the
# terminal hangup reached dhcpcd as SIGHUP. dhcpcd shut down, and a DHCP client
# releasing on exit takes its address and route with it.
#
# The symptom was thoroughly misleading, because the lease had clearly been obtained:
#     /etc/resolv.conf:  nameserver 10.0.2.3     <- written from the lease
#     ip -4 addr show eth0:                        <- nothing
# so the hook had run, the lease had been accepted, and the interface was still
# unconfigured. A missing address with a lease-derived resolv.conf is a daemon that
# ran and then died, not a DHCP failure.
#
# setsid puts dhcpcd in its own session with no controlling terminal, so nothing later
# in the boot can hang it up. chronyd does not need this: it double-forks to daemonise,
# which is why CLAY-CHRONY-OK survives while dhcpcd did not.
setsid dhcpcd -b -4 -t 30 eth0 >/dev/null 2>&1 || true
i=0
while [ $i -lt 30 ]; do
    ip -4 addr show eth0 2>/dev/null | grep -q 'inet ' && break
    i=$((i + 1))
    sleep 1
done

# Time. chronyd synchronises against the NTP servers listed in /etc/chrony.conf and
# then SETS the system clock, which matters now that CLAY has a TLS stack: a clock that
# is whatever the RTC happened to say makes certificate validity checks meaningless.
# The RTC read is left to chrony itself via the `rtcsync` directive, so there is no
# second mechanism here competing with it.
#
# NO FLAG, and the flags are the trap here. From chronyd -h:
#     -q  Set clock and exit
#     -n  Don't run as daemon
#     -d  Don't run as daemon and log to stderr
# `-q` reads like "quiet", "quick" or "daemonise" and is none of them: it makes chronyd
# do ONE synchronisation attempt and exit, and it BLOCKS until that attempt finishes.
# On a network that cannot reach any NTP server it waits out its whole retry schedule --
# and because this is rc.boot, nothing after it ever runs. The symptom was not a chrony
# failure at all:
#     CLAY-CHRONY-START          <- the last boot marker, and then nothing
#     clay-session-run: CLAY-SESSION-NOT-READY after 11s
#     clay-session-run: session exited with status 1
# The NETWORK check below it never printed and the session was never launched, which
# reads as a broken compositor and is really a blocking daemon in the boot script.
# Plain `chronyd` daemonises and returns, which is what an rc script wants.
# /run is a tmpfs that clay-init mounts at every boot, so anything under it is
# GONE the moment the machine powers on. chronyd's rundir -- where it puts
# chronyd.sock and answers chronyc -- is /run/chrony, and nothing that ships in
# the image can create it, because the image's own /run content is discarded.
# Without it chronyd exits and the wait loop below times out:
#     CLAY-CHRONY-FAIL
# which is the honest symptom this step set out to remove.
mkdir -p /run/chrony /var/log/chrony
# NOTE the path. chronyd does NOT use /run/chrony; those strings are compiled into the
# binary as /var/run/chrony/chronyd.sock and /var/run/chrony/chronyd.pid. They resolve
# into /run only because mkunion.sh makes /var/run a symlink to it, and that symlink is
# what fixes the intermittent failure: without it chronyd creates /var/run on the
# PERSISTENT rootfs, its pidfile survives the reboot, and a stale pid that happens to be
# live makes it refuse to start. Creating /run/chrony here is correct precisely because of
# the symlink and useless without it.

# chronyd's own stderr is kept, and printed IF IT FAILS. The old line was
# `chronyd >/dev/null 2>&1`, which is the same mistake clay-session-user made
# with sway until Phase 16 Step 2: the one diagnostic that would have explained a
# 1-in-3 failure was the one stream thrown away. A daemon that starts cleanly
# says nothing, so nothing is printed; a daemon that fails says exactly why.
if ! chronyd 2>/tmp/chronyd.err; then
    mark CLAY-CHRONY-START-FAIL: $(head -1 /tmp/chronyd.err 2>/dev/null)
fi
# Bounded wait for the control socket, because "chronyd started" is a claim worth
# checking rather than assuming. CLAY-CHRONY-OK or CLAY-CHRONY-FAIL, 60s ceiling.
i=0
while [ $i -lt 60 ]; do
    chronyc tracking >/dev/null 2>&1 && break
    i=$((i + 1))
    sleep 1
done
if [ "$i" -ge 60 ]; then
    mark CLAY-CHRONY-FAIL
    # Print chronyd's own error, not just the verdict. A boot that says FAIL and nothing
    # else is a report that cannot be acted on, and this one already cost a phase to be
    # diagnosable.
    sed 's/^/CLAY-CHRONY-ERR: /' /tmp/chronyd.err 2>/dev/null | head -4
else
    mark CLAY-CHRONY-OK
fi

# Firmware transparency. Phase B1 introduces radios, and a radio with no blob and a radio
# with no driver produce the SAME symptom: the interface never appears. That ambiguity is
# exactly the kind that costs a day of blaming the wrong subsystem, so the kernel log is
# scanned for firmware requests that could not be satisfied and each is reported by name.
#
# Deliberately NOT fatal: a missing blob on one chipset must not stop a boot, and must not
# disturb the Ethernet path that already works. This prints the truth and continues.
fwmiss=$(dmesg 2>/dev/null | grep -iE "firmware: (failed to load|request)|Direct firmware load for .* failed" | head -6)
if [ -n "$fwmiss" ]; then
    mark "CLAY-FW-MISSING: the kernel asked for firmware this image does not carry:"
    printf '%s\n' "$fwmiss" | sed 's/^/CLAY-FW-MISSING:   /'
    mark "CLAY-FW-MISSING: a missing blob and a missing driver look identical -- both mean"
    mark "CLAY-FW-MISSING: the interface never appears. Check the driver before the blobs."
else
    mark "CLAY-FW-NONE-MISSING: no unsatisfied firmware requests in the kernel log"
fi

# MODULE LOADING, and it comes first because as of Phase A2 every wireless driver is a module.
#
# They used to be built in, which forced 43 MB of firmware blobs into the initramfs so that
# drivers probing at t=1.9s could reach files that only exist on the rootfs. Making them
# modules removes that constraint: a module is loaded after switch_root, when /lib/modules is
# on a real mounted filesystem, so the whole 214 MB payload is usable and the initramfs goes
# back to being small.
#
# busybox supplies insmod/modprobe/depmod/lsmod/modinfo in this image, so there is no kmod
# package to build. What busybox modprobe needs is modules.dep next to the .ko files, and the
# failure when it is absent is total rather than partial: nothing loads, silently.
_kver=$(uname -r)
if [ -d "/lib/modules/$_kver" ]; then
    mark "CLAY-MODULES: /lib/modules/$_kver present, $(find /lib/modules/$_kver -name \*.ko\* 2>/dev/null | wc -l) modules, modules.dep $(wc -l < /lib/modules/$_kver/modules.dep 2>/dev/null || echo 0) entries"
else
    mark "CLAY-MODULES-MISSING: no /lib/modules/$_kver -- no module can load on this system"
    mark "CLAY-MODULES-MISSING: kernel and module tree must be from the same build"
fi

# --- module validation ---------------------------------------------------------
#
# The contract being checked, stated before the check so the check cannot drift from it:
#
#   For every required driver module, after an explicit load attempt, the module must be
#   LOADED -- present in /sys/module AND listed in /proc/modules -- and every dependency
#   depmod declared for it in modules.dep must also be loaded.
#
# That is the whole contract. It is what "the driver is available to the kernel" means, and
# nothing beyond it is asserted.
#
# WHAT WAS WRONG BEFORE, because it is the reason this block was rewritten:
#
# The previous check trusted `modprobe` exit status and `lsmod`, and its comment asserted that
# "busybox modprobe exits 0 even when the kernel refused the insert". That claim was never
# tested. It is FALSE. A controlled experiment on this exact system established:
#
#     modprobe ath10k_pci        -> rc 0, /sys/module/ath10k_pci PRESENT, whole chain loaded
#     modprobe <nonexistent>     -> rc 1, "module not found"          <-- rc IS informative
#     insmod /nonexistent.ko     -> rc 1, "can't read: No such file"
#
# And from a verified-empty baseline, `modprobe ath10k_pci` alone loaded ath10k_pci, ath10k_core
# and ath. busybox modprobe DOES resolve the dependency chain. The ~386 "Unknown symbol" lines
# that this was blamed for are transient rejections inside modprobe's own resolution, retried
# until they succeed: they appeared in one boot out of seven and were absent from the other six,
# while every required module was loaded on all seven. A module that is "Live" in /proc/modules
# cannot have unresolved symbols, because its dependencies must be present to supply them.
#
# So the old comment described a defect that does not exist, and the real risk was the opposite
# one: a marker whose stated rationale was wrong, which would make a future reader distrust the
# whole boot log. The old check also had two genuine gaps. It never verified that DEPENDENCIES
# were loaded, which is the part most likely to break silently. And it reported a missing module
# FILE as "CLAY-MOD-ABSENT: not present on this machine (normal)" -- conflating a packaging gap
# with a statement about hardware, which are unrelated facts.
#
# PASS / FAIL / UNKNOWN, defined precisely:
#
#   PASS     loading was attempted; the module is in /sys/module AND /proc/modules; and every
#            dependency in modules.dep is loaded.
#   FAIL     any of the above is false, or modprobe returned non-zero, or the module file is
#            absent from the tree (that last is a packaging failure, and is now labelled as one
#            rather than disguised as a hardware observation).
#   UNKNOWN  the question cannot be asked: no module tree, or no readable modules.dep. This is
#            never silently converted into PASS.
#
# The unresolved-symbol count is reported as CLAY-MOD-NOISY and deliberately does NOT affect the
# verdict. Gating PASS on a zero error count would be asserting something that is not part of the
# contract -- a self-healed intermediate rejection does not mean the driver failed to load, and
# the evidence above is that it did not. Asserting beyond the contract produces a test that is
# red for a healthy system, which is worse than no test.
CLAY_MOD_REQUIRED="iwlwifi mt76 mt7921e ath10k_pci ath10k_core ath11k_pci ath12k rtw88_pci rtw88_8821ce rtw89_pci rtw89_8852be btusb"
# depmod records module NAMES in modules.dep with underscores and the kernel registers them the
# same way, so both sides must be compared underscored. Checking /proc/modules for the hyphenated
# filename spelling finds nothing and reports a healthy module as dependency-less -- a false FAIL
# that this rig produced once before it was corrected.
_clay_modname() { echo "$1" | tr '-' '_'; }
_clay_mod_loaded() { [ -d "/sys/module/$1" ] && grep -q "^$1 " /proc/modules 2>/dev/null; }
_clay_mod_ok=0; _clay_mod_fail=0; _clay_mod_unknown=0; _clay_mod_noisy=0

for drv in $CLAY_MOD_REQUIRED; do
    if [ ! -d "/lib/modules/$_kver" ] || [ ! -r "/lib/modules/$_kver/modules.dep" ]; then
        # Rule: missing evidence is UNKNOWN, never PASS.
        mark "CLAY-MOD-UNKNOWN: $drv (no module tree or unreadable modules.dep; cannot determine)"
        _clay_mod_unknown=$((_clay_mod_unknown + 1))
        continue
    fi

    if [ -z "$(find "/lib/modules/$_kver" -name "$drv.ko" 2>/dev/null | head -1)" ]; then
        # A packaging fact, stated as one. The previous marker called this "not present on this
        # machine (normal)", implying a hardware observation it had not made.
        mark "CLAY-MOD-NOFILE: $drv -- no $drv.ko under /lib/modules/$_kver (packaging gap, not a hardware statement)"
        _clay_mod_fail=$((_clay_mod_fail + 1))
        continue
    fi

    # DEPENDENCIES FIRST, read from modules.dep, because the image's modprobe is busybox's
    # applet and does not resolve modules.dep itself.
    #
    # MEASURED at every boot before this (build/scratch/m6/run-r1/daily-serial.log):
    #     CLAY-MOD-NOISY: ath10k_pci loaded, but 80 unresolved-symbol error(s) ...
    #     CLAY-MOD-NOISY: ath11k_pci loaded, but 94 unresolved-symbol error(s) ...
    #     CLAY-MOD-NOISY: mt7921e   loaded, but 88 unresolved-symbol error(s) ...
    #     [    7.112631] mt7921e: Unknown symbol mt7921_mcu_radio_led_ctrl (err -2)
    #
    # None of that is a mismatched build, and each of those was checked before this conclusion
    # was drawn:
    #   * vermagic of ath10k_core.ko and ath10k_pci.ko: both "6.12.110 SMP preempt mod_unload",
    #     both files written 2026-09-20T16:44 by the same build (the kernel is built once, by
    #     scripts/chroot-build-kernel.sh, and staged, not rebuilt per package);
    #   * both symbols ARE exported by ath10k_core.ko -- `modprobe --show-exports` lists
    #     ath10k_coredump_get_mem_layout and ath10k_ce_send_nolock -- so it is not a missing
    #     EXPORT_SYMBOL;
    #   * modules.dep is not stale -- it records
    #     "ath10k_pci.ko: .../ath10k_core.ko .../ath.ko" and the mt76/ath11k equivalents.
    #
    # The cause is the ORDER: `iwlwifi mt76 mt7921e ath10k_pci ath10k_core ...` asks for
    # ath10k_pci before ath10k_core, and nothing resolves it in between because /usr/bin/modprobe
    # in this image is a symlink to busybox (the image ships no kmod), and busybox's modprobe does
    # not walk modules.dep. So the resolution fails, the kernel logs one "Unknown symbol" per
    # unresolved reference, and the driver is only fine once its dependency has been loaded --
    # which happens two lines later, by luck of the list order.
    #
    # Deriving the order from modules.dep instead of fixing the list by hand also means a new
    # driver's dependencies cannot be forgotten the way these were: modules.dep is what the
    # kernel build already computes, and it is the same file the check below verifies against.
    _clay_dep_paths=$(grep "/$(_clay_modname "$drv")\.ko:" "/lib/modules/$_kver/modules.dep" 2>/dev/null | cut -d: -f2)
    # modules.dep lists a module's dependencies with the DEEPEST LAST, and kmod's modprobe walks
    # that list in REVERSE. MEASURED on this tree's modules.dep:
    #     mt7921e.ko:     mt7921-common.ko mt792x-lib.ko mt76-connac-lib.ko mt76.ko
    #     mt76-connac-lib.ko: mt76-common.ko
    # so mt76 is the base that the other three need, and iterating the line left to right loads
    # mt76-connac-lib BEFORE mt76 -- the same failure one level down. Hence PREPEND, not append.
    _clay_dep_order=""
    for _clay_dep in $_clay_dep_paths; do
        _clay_depname=$(_clay_modname "${_clay_dep##*/}"); _clay_depname=${_clay_depname%.ko}
        [ "$_clay_depname" = "$(_clay_modname "$drv")" ] && continue
        _clay_dep_order="$_clay_depname $_clay_dep_order"
    done
    for _clay_depname in $_clay_dep_order; do
        _clay_mod_loaded "$_clay_depname" && continue
        # A dependency that will not load is stated, not swallowed: the `|| true` that this
        # replaced hid the one case where the new code is wrong -- a dependency that cannot be
        # satisfied -- behind a boot that otherwise looked clean.
        if ! modprobe "$_clay_depname" 2>>/tmp/modprobe.deps.err; then
            mark "CLAY-MOD-DEPFAIL: $_clay_depname (dependency of $drv) would not load: $(tr '\n' ' ' < /tmp/modprobe.deps.err 2>/dev/null | cut -c1-70)"
            _clay_mod_fail=$((_clay_mod_fail + 1))
        fi
    done

    modprobe "$drv" 2>"/tmp/modprobe.$drv.err"
    _clay_mod_rc=$?

    if _clay_mod_loaded "$drv"; then
        _clay_depmiss=""
        for _clay_depline in $(grep "/$(_clay_modname "$drv")\.ko:" "/lib/modules/$_kver/modules.dep" 2>/dev/null | cut -d: -f2); do
            for _clay_d in $_clay_depline; do
                _clay_h=$(_clay_modname "$(echo "$_clay_d" | sed 's#.*/##; s#\.ko$##')")
                _clay_mod_loaded "$_clay_h" || _clay_depmiss="$_clay_depmiss $_clay_h"
            done
        done
        if [ -n "$_clay_depmiss" ]; then
            mark "CLAY-MOD-FAIL: $drv is loaded but its declared dependencies are not:$_clay_depmiss"
            _clay_mod_fail=$((_clay_mod_fail + 1))
            continue
        fi
        mark "CLAY-MOD-OK: $drv"
        _clay_mod_ok=$((_clay_mod_ok + 1))
        # Diagnostic only. Counts errors logged for THIS module that self-healed.
        _clay_n=$(dmesg 2>/dev/null | grep -c "\] $drv: Unknown symbol")
        if [ "$_clay_n" -gt 0 ]; then
            mark "CLAY-MOD-NOISY: $drv loaded, but $_clay_n unresolved-symbol error(s) were logged for it during resolution; self-healed, verdict unaffected"
            _clay_mod_noisy=$((_clay_mod_noisy + 1))
        fi
    elif [ "$_clay_mod_rc" -ne 0 ]; then
        mark "CLAY-MOD-FAIL: $drv -- modprobe rc=$_clay_mod_rc and the module is not loaded: $(tr '\n' ' ' < "/tmp/modprobe.$drv.err" 2>/dev/null | cut -c1-80)"
        _clay_mod_fail=$((_clay_mod_fail + 1))
    else
        mark "CLAY-MOD-FAIL: $drv -- modprobe rc=0 but the module is not loaded"
        _clay_mod_fail=$((_clay_mod_fail + 1))
    fi
done
mark "CLAY-MOD-SUMMARY: ok=$_clay_mod_ok fail=$_clay_mod_fail unknown=$_clay_mod_unknown noisy=$_clay_mod_noisy of $(echo $CLAY_MOD_REQUIRED | wc -w) required"

# Wireless bring-up, Phase B1. Reported separately from CLAY-NET-OK on purpose: the wired
# path works and has worked since Phase 12, and a machine with no radio must not be made to
# look broken. So none of this fails the boot and none of it gates CLAY-NET-OK. What it does
# is make the radios state legible, because the alternative is the ambiguity this phase
# exists to remove -- no interface means "no hardware" or "no firmware" or "no driver", and
# all three look identical from the outside.

# Enumerate whatever radios do exist, and say so plainly when there are none.
wifis=$(ls /sys/class/net/ 2>/dev/null | while read -r n; do
    if [ -d "/sys/class/net/$n/wireless" ] || [ -d "/sys/class/net/$n/phy80211" ]; then
        echo "$n"
    fi
done)
if [ -z "$wifis" ]; then
    mark "CLAY-WIFI-NONE: no wireless interface present"
    mark "CLAY-WIFI-NONE: drivers are loaded; there is simply no radio on this machine."
    mark "CLAY-WIFI-NONE: QEMU and most VMs present no wireless device, so this is expected."
else
    for w in $wifis; do
        drv=$(basename "$(readlink -f "/sys/class/net/$w/device/driver" 2>/dev/null)" 2>/dev/null)
        mark "CLAY-WIFI-IF: $w driver=${drv:-unknown}"
        # A radio that is DOWN is a different problem from a radio with no firmware, and
        # conflating the two is how a working card gets reported as broken.
        if ip link show "$w" 2>/dev/null | grep -q 'state DOWN'; then
            if ip link set "$w" up 2>/dev/null; then
                mark "CLAY-WIFI-UP: $w"
            else
                mark "CLAY-WIFI-UP-FAIL: $w could not be brought up"
            fi
        fi
    done
fi

if ip -4 addr show eth0 | grep -q 'inet '; then
    ip -4 addr show eth0 | grep 'inet '
    mark CLAY-NET-OK
else
    mark CLAY-NET-FAIL
fi

# --- system D-Bus bus (Phase 14) ----------------------------------------------
# Started here, before the console login, so that anything later in the session
# finds a bus already present. clay-busd creates the socket and hands it to
# dbus-broker-launch using systemd's LISTEN_FDS convention; the launcher is what
# parses /usr/share/dbus-1/system.conf and turns it into a broker policy.
#
# Not fatal on failure: a machine with no bus is degraded, not unbootable, and
# this script's own console output is how a failure gets reported.

# Replay whatever clay-busd wrote to its error log. Both failure branches below call this,
# because both were silent about the actual cause and both are fatal to iwd in the same way.
bus_report_failure() {
    [ -s /tmp/clay-busd.err ] || return 0
    mark "WARN: clay-busd said:"
    sed 's/^/WARN:   /' /tmp/clay-busd.err
}

if [ -x /usr/bin/clay-busd ] && [ -s /etc/machine-id ]; then
    mkdir -p /run/dbus
    # Readiness is ASKED, not INFERRED.
    #
    # This block previously did two things, and both were answered by the FILESYSTEM:
    #
    #     rm -f /run/dbus/system_bus_socket
    #     /usr/bin/clay-busd ... &
    #     while [ $i -lt 50 ]; do [ -S /run/dbus/system_bus_socket ] && break; ...; done
    #     if [ -S /run/dbus/system_bus_socket ]; then
    #         if dbus-send ... GetId; then OK; else "socket exists but is not answering"; fi
    #     else
    #         "system bus did not create its socket"
    #     fi
    #
    # and neither question was "is the bus usable". dbus-broker-launch creates and binds that
    # socket as its first act and only afterwards opens its config, so the inode is present
    # during the window in which the bus is guaranteed NOT to work -- and it stays present
    # indefinitely after a fatal config error, because the process exits and leaves the file
    # behind. "The socket exists" therefore carries no information at all about the broker.
    #
    # The replacement asks the only question that matters: can a client complete a method call?
    # GetId on org.freedesktop.DBus is the standard liveness call. It names no service that has
    # to exist first, and dbus-daemon itself is what answers it, so a successful reply proves
    # three separate things at once: the broker is running, it parsed its configuration, and a
    # client can connect and get an answer. No test can pass while the bus is unusable.
    #
    # The stale socket is still removed first, but for a different reason than before: not to
    # make a file-existence test meaningful, but because an inode shipped in an image is a file
    # this boot's broker did not create. Leaving it behind is exactly what let a filesystem test
    # report success, and removing it also gives the diagnostic below something honest to say.
    #
    # clay-busd's stderr is captured rather than discarded. Started in the background it has
    # nowhere to go, and >/dev/null 2>&1 made a fatal launch error unreportable -- the console
    # only ever saw the socket the failed launch left behind, so the message named the socket
    # and not the missing config file that caused it. One omission cost a full
    # install/boot/debug cycle to find. Held in a file rather than folded into the console so a
    # chatty broker cannot bury the boot log, and replayed only on failure so the real reason is
    # the last thing printed.
    : > /tmp/clay-busd.err
    rm -f /run/dbus/system_bus_socket
    /usr/bin/clay-busd --scope=system \
        --address=unix:path=/run/dbus/system_bus_socket \
        --config=/usr/share/dbus-1/system.conf 2>>/tmp/clay-busd.err &

    # One predicate, used for both the wait and the verdict, so "ready" means the same thing
    # at both points. Greps for the quoted unique-name that GetId prints; dbus-send exits 0 on
    # a successful reply and non-zero on any failure, so the exit status alone would do, but
    # the empty-output case is guarded explicitly because a bus that hung up mid-call can exit 0
    # with nothing to show.
    bus_is_up() {
        DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket \
            dbus-send --system --print-reply --reply-timeout=3000 \
                --dest=org.freedesktop.DBus /org/freedesktop/DBus \
                org.freedesktop.DBus.GetId 2>/dev/null | grep -q '"'
    }
    i=0
    while [ "$i" -lt 50 ]; do
        bus_is_up && break
        i=$((i + 1))
        sleep 1
    done
    if bus_is_up; then
        mark CLAY-SYSTEM-BUS-OK
    else
        # Socket state is a DIAGNOSTIC here, never the verdict. "present, no reply to GetId"
        # versus "no socket bound" separates "the broker died after binding" from "the broker
        # never started", which are different faults with different causes. The old message
        # reported the diagnostic AS the verdict, which is how a missing config file came to be
        # investigated as a socket problem.
        if [ -S /run/dbus/system_bus_socket ]; then
            mark "WARN: system bus is not answering (socket present, no reply to GetId)"
        else
            mark "WARN: system bus is not answering (no socket bound)"
        fi
        bus_report_failure
    fi
else
    mark "NOTE: clay-busd or /etc/machine-id missing -- no system bus"
fi

# iwd starts HERE, after clay-busd, and that ordering is the entire fix.
#
# It used to start at the top of the wireless section, which is BEFORE the bus comes up, so it
# died with:
#
#     Failed to initialize D-Bus
#
# iwd is a D-Bus service: clay-busd creates the socket and iwd connects to it. Starting the
# client before the broker is not a slow start that resolves itself, it is a refused
# connection, and iwd exits rather than retrying. The address is exported explicitly because
# the socket clay-busd binds is a CLAY site decision, not the compiled-in default iwd assumes.
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket

# The supervisor starts FIRST and unconditionally. Two earlier versions of this block had it
# inside the "a radio exists" branch, which meant that on a machine with no radio -- a guest,
# a VM, a laptop with the radio disabled -- iwd never started and the log said nothing about
# it. That is precisely the false negative to avoid: the absence of a daemon and the absence of
# a radio are different facts, and only one of them was being reported.
IWD=/usr/libexec/iwd
if [ -x "$IWD" ]; then
    # Readiness is the daemon's OWN claim to be serving, not the presence of a process.
    #
    # This used to be `sleep 2; pgrep -x iwd`. A process check proves only that a PID exists,
    # and it was reading PASS off the one condition that matters least: iwd forks, binds its
    # netlink socket and connects to the system bus as a CLIENT, and every one of those steps
    # can fail after the PID appears. That is not hypothetical -- with no system bus iwd exited
    # with "Failed to initialize D-Bus", and a pgrep taken at the wrong moment would have called
    # that a working wireless supervisor.
    #
    # The real question is whether iwd has reached the bus and claimed its well-known name.
    # A ListNames reply containing that name is an assertion BY the daemon that it is up, that
    # its D-Bus client is connected, and that initialisation completed. It transitively proves
    # the bus is answering too, since the call goes to org.freedesktop.DBus on that same bus. An
    # alive-but-useless process cannot make this return success.
    #
    # The name is net.connman.iwd, read off a live system rather than assumed:
    #
    #     dbus-send --system --print-reply --dest=org.freedesktop.DBus \
    #         /org/freedesktop/DBus org.freedesktop.DBus.ListNames
    #     ->  string "net.connman.iwd"
    #
    # It was briefly written as net.wifi, on the assumption that iwd owned a name derived from
    # the wireless stack. It does not, and the effect was a check that could never pass on any
    # machine: every boot reported "iwd is running but never claimed net.wifi" while iwd was
    # healthy and connected. A stricter check is not an improvement if it is stricter than the
    # truth -- it converts a passing subsystem into a permanent false alarm, and the correct
    # response to a red light is to check the light, not to keep staring at it.
    iwd_is_serving() {
        dbus-send --system --print-reply --reply-timeout=3000 \
            --dest=org.freedesktop.DBus /org/freedesktop/DBus \
            org.freedesktop.DBus.ListNames 2>/dev/null | grep -q 'net\.connman\.iwd'
    }
    if iwd_is_serving; then
        _iwdpid=$(pgrep -x iwd | head -1)
        mark "CLAY-WIFI-DAEMON-OK: iwd already serving on the system bus, pid $_iwdpid"
        mark "CLAY-WIFI-DAEMON-VERIFIED: $(readlink -f /proc/$_iwdpid/exe 2>/dev/null || echo unknown)"
    else
        "$IWD" > /tmp/iwd.log 2>&1 &
        # Bounded poll instead of a fixed sleep: stop waiting the moment it is serving, and
        # still finish on a known deadline rather than hanging the boot.
        i=0
        while [ "$i" -lt 15 ]; do
            iwd_is_serving && break
            i=$((i + 1))
            sleep 1
        done
        if iwd_is_serving; then
            _iwdpid=$(pgrep -x iwd | head -1)
            mark "CLAY-WIFI-DAEMON-OK: iwd serving on the system bus as net.connman.iwd, pid $_iwdpid"
            mark "CLAY-WIFI-DAEMON-VERIFIED: $(readlink -f /proc/$_iwdpid/exe 2>/dev/null || echo unknown)"
        else
            # Names WHICH condition failed: alive-but-not-serving and not-alive need different
            # investigations, and collapsing both into "did not stay running" hid that.
            if pgrep -x iwd >/dev/null 2>&1; then
                mark "CLAY-WIFI-DAEMON-FAIL: iwd is running but never claimed net.connman.iwd on the system bus"
            else
                mark "CLAY-WIFI-DAEMON-FAIL: iwd exited without ever claiming net.connman.iwd on the system bus"
            fi
            sed 's/^/CLAY-WIFI-DAEMON-ERR: /' /tmp/iwd.log 2>/dev/null | head -6
        fi
    fi
else
    mark "CLAY-WIFI-NO-DAEMON: no wireless supervisor at $IWD (iwd package absent), so a radio"
    mark "CLAY-WIFI-NO-DAEMON: could never associate even with a working driver"
fi

# Phase 6: as clay-init's CHILD, just return — PID 1 spawns the console
# shell. Legacy path (exec'd directly as PID 1): hand straight to the shell.
if [ "$$" -eq 1 ]; then exec /bin/sh; fi
exit 0
