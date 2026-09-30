# 0011 — a release freeze is mostly finding what the earlier steps decided by accident

**Status:** accepted (Phase 16 Step 3)
**Relates to:** 0009 (the `libudev` collision), 0010 (invisible defects)

Phase 16 Step 3 was meant to verify things. It found five, and four of them had been
decided by accident long before, which is the shape of what a freeze actually surfaces.

## 1. `libudev.so.1` had two owners since Phase 13

`libudev-zero` (a 98 KB stub) and `sdlib` (systemd's real 5.2 MB `libudev`) both shipped
`libudev.so.1`. Extraction runs in name order, so `libudev-zero` < `sdlib` and the real
library silently overwrote the stub every time. **Both `pkg-closure.sh` and
`verify-repo.sh` compare dependency *names* and cannot see file ownership**, so this was
invisible to every check in the repository.

The consequence was not a build failure. Five binaries need `libudev` and four of them work
perfectly with the real library. The fifth failed, and not on the soname:

```
unable to initialize usb spec
Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109
```

`lsusb` enumerates through udev (`libusb` is deliberately built `--disable-udev`), and the
real systemd `libudev` opens the hardware database while doing it. There was no database.

**Resolved by deleting the redundant owner, not by picking a winner.** The stub was a
placeholder for a library that arrived later and works; its only remaining effect was the
collision. `sdlib` is the sole owner, and `libinput`, `sway` and `usbutils` declare it. The
database is systemd's own `hwdb.d/*.hwdb`, 34 files, taken from the tree already unpacked
for `sdlib` and compiled by the image's own `udevadm hwdb --update` into an 11 MB
`hwdb.bin` — the fifth whole-image index, built in `mkunion.sh` for the same reason as the
other four.

`lsusb` now lists four devices with real vendor names. `lspci` lists ten.

## 2. `ncurses` and `ncursesw` claimed 3830 of the same paths

Found by the new ownership check, one step after being introduced by it. Phase 16 Step 2
built ncurses twice from one tarball, and `make install` installs *everything* both times,
so the wide package claimed the entire terminfo database, all seven programs, the man pages
and the headers — all of which the narrow package also owned, with different bytes.

The split is now enforced rather than assumed: the wide package is pruned to the 24 files
that are genuinely its own, and the three `htop` needs are asserted to survive the prune.
Three separate mistakes got fixed on the way, and all three looked like success:

- the keep-list put `usr/include/*` in it, so 18 header collisions were being kept on purpose
- `find -type f` skips **symlinks**, and ncurses installs most of what it shares as
  symlinks — 3017 real files went and all 816 survivors were links
- the pre-prune assertion was on files that the prune itself removed

## 3. The dependency checks could not see ownership, so they now do

`mkunion.sh` walks the package manifests and fails if any path is claimed twice. Twelve real
overlaps existed and each is now **declared with a named winner and a reason**, because a
check that reports a collision nobody intends to fix trains you to ignore it:

- 8 busybox applets under `./bin` — the real tools win, which `mkunion`'s applet pass
  already did, but only *after* extraction
- `login`/`su` — shadow's are setuid; busybox's cannot authenticate
- `uptime` and its man page — procps-ng's, because `ps` and `uptime` must agree
- `terminfo/f/foot` — foot's, because foot is what was tested against it
- three man pages — `manpages`, which exists to supersede them

## 4. `poweroff`, `reboot` and `halt` did nothing at all

They were busybox applets. BusyBox's `poweroff` calls `reboot(2)` directly; as root that
succeeds, but they are not PID 1, and CLAY's PID 1 is `clay-init`, which is what has to stop
the services, unmount, remount `/` read-only and only then call `reboot(2)`.

In practice they did not even manage that:

```
$ poweroff
root@clay:~#
```

The shell got its prompt back, which is the worst possible failure mode — it looks like it
worked. Replaced with three real scripts that signal PID 1 with the signals `clay-init`
actually handles (SIGTERM → poweroff, SIGINT → reboot), and refuse if PID 1 is not init.

## 5. The shutdown was not clean, even once it worked

`clay-init` did `sync()` and then `reboot(2)`. `sync()` flushes the page cache and leaves
every filesystem **mounted**, so ext4 is still dirty and the next boot says:

```
EXT4-fs (vda2): recovery complete
```

That message is the evidence, and it was observed on a real boot of a filesystem that had
been synced and then rebooted. A shutdown that syncs without unmounting is not clean however
carefully it syncs. `clay-init` now stops the services that write, detaches the
pseudo-filesystems in reverse mount order, remounts `/` read-only — the step that actually
marks ext4 clean — and *reports* whether that worked.

Verified by rebooting inside a single QEMU instance, which is the only way to see it:

```
init: syncing and rebooting
EXT4-fs (vda2): re-mounted e6533b21-... ro.
reboot: Restarting system
Linux version 6.12.110 ...                    <- second boot
EXT4-fs (vda2): mounted filesystem ...        <- and no "recovery" line: 0 occurrences
```

`verify-signing.sh`, which predates this step, already asserted `guest: init power-off
SIGTERM to PID 1` and passed both before and after — which is worth noting as a reminder
that a check can be green for the wrong reason.

## And the PTY, again

0010 recorded that the `/dev/pts/ptmx` reversion was *defended against, not understood*.
This step found the cause, and it is embarrassing: **rc.boot's `mount -t devpts` was a
silent no-op.** The kernel mounts devpts itself with `mode=620`, a second mount of the same
type over it changes nothing, and `|| true` hid the failure. So the `mode=0666` option
added in 0010 was being discarded, and the chmod fixed the node that existed while the
superblock kept re-creating it at 620.

`umount -l /dev/pts` before the mount. `ensure_pty` now reports the superblock's `mode=`
next to the node's, because "it is 666" and "it will be 666 again" are different claims
and only the second one is worth anything.

## What the freeze is

- `verify-repo.sh` 18/18, `pkg-closure.sh` 138 packages, `fetch-sources.sh` 141 pins,
  `verify-signing.sh` 148/148
- disk image boots from raw media on real UEFI firmware: GRUB 2.14 → `clay-init` as PID 1 →
  real root on `/dev/vda2` → network → login, 6/6
- guest suites: Step 1 27/27, Step 2 34/34, Phase 15 regression 24/24
- 7 build gates in `mkunion.sh`, each verified non-vacuous by breaking it on purpose

**Not a standalone ISO.** CLAY's release artefact is a GPT disk image with a UEFI ESP, and
that is what is verified. An ISO that boots to a desktop on its own is a different feature,
not a verification: the root filesystem is ext4 on a partition, and an ISO would need the
initramfs to mount a filesystem-in-a-file through a loop device, which nothing in the
current boot path does. `xorriso` is available if that is wanted next.
