# 0005 — Phase 14 Step 3: the session runs unprivileged

Date: 2026-09-27
Status: accepted, implemented and verified (24/24 in-guest checks)

## The decision

The desktop session no longer runs as root. `clay-init` still starts things the
same way, but the compositor and everything in the session now belong to the
unprivileged `clay` user.

## Why it was possible at all

The obvious objection is that a real session needs the DRM render node and the
input devices, which are `root:input` and not accessible to a normal user. That
objection is false here, and the reason is `seatd`.

**seatd is a proxy, not a device-permission scheme.** It runs as root, and a
client asks it to open a device; seatd does the open and passes the file
descriptor across the socket. wlroots does not bypass it: `backend/meson.build`
hard-errors with *"Session support is required for the DRM or libinput
backends"* without libseat, so every device the compositor touches already comes
through the proxy. The compositor never opens a device at all.

That reduces "unprivileged session" to three small pieces of policy:

1. **Connect permission, granted by group.** seatd 0.9.3 already has `-u`/`-g` to
   chown its socket, and it chmods to `0770`. Connecting to a unix socket needs
   **write** permission on the inode, so group-write is the whole mechanism, and
   `clay` being in `input` is what supplies it. World-writable would have been
   simpler and strictly worse: it hands every local user the keyboard and mouse.
2. **One component that genuinely needs device access.** PipeWire does not go
   through seatd — libasound opens `/dev/snd/*` itself — so `/dev/snd` is
   `audio:0660`, set by a udev rule. Without it the session enumerates a
   perfectly good sound card it then cannot open, and comes up silently mute.
3. **A per-user runtime directory**, mode 0700, which is also what stops another
   local user pre-creating the session bus socket.

## What the compositor must NOT be given

`/dev/input` deliberately stays `root:root 0600`.

libinput ships `80-libinput-device-groups.rules`, whose entire job is to set
`GID=input MODE=0660` on event nodes. That is right for a normal distribution,
where the compositor is what opens them. Here it is wrong: since `clay` is in
`input`, the grant would let *any* process in the session — a browser, a terminal
— read every keystroke from every keyboard on the machine and inject input. That
hands back most of what unprivileging the compositor was supposed to take away.

`90-clay-seat.rules` therefore undoes it at `90-`, and the ordering is the whole
mechanism: later rules win for `GROUP` and `MODE`. Verified in the guest: all
`/dev/input/event*` are `crw------- root root`, and an explicit `connect`/`open`
as `clay` is refused.

## `clay-privdrop`, and why not `su`

Dropping privileges means three separate things, and the third is the one that is
easy to miss: `setgroups()`. The seatd socket is `root:input 0770`, so the
session user's `input` membership is the *only* thing that lets sway reach the
seat. A drop that sets only uid and gid leaves the process with its primary group,
the socket is unreachable, and the compositor dies with "no seat" while every
device and permission looks correct.

Nothing installed does this correctly:

| tool | why not |
|---|---|
| busybox `su` | `Cannot drop the controlling terminal` without a tty |
| busybox `chpst -u` | sets uid and gid, **not** supplementary groups |
| `/usr/bin/setpriv` | a symlink to busybox; its applet has no `--reuid`/`--init-groups` at all |
| `runuser` | util-linux's is not installed by our build |

So `clay-privdrop` is in-tree C, like `clay-init` and `clay-busd`. It reads the
supplementary groups from `/etc/group` with `getgrouplist()` — keeping
`/etc/group` the single source of truth for the group that grants seat access,
the group that grants sound access, and the group seatd chowns to — and it
verifies after dropping that `setuid(0)` no longer succeeds.

## Portals: frontend, backend, and a dependency neither of them controls

`xdg-desktop-portal` owns `org.freedesktop.portal.Desktop`; `xdg-desktop-portal-wlr`
is a backend implementing `ScreenCast` and `Screenshot`. Both are required.

**The backend is started from the sway config, not from `clay-session-user`.** It
is a Wayland *client*: it connects to `$WAYLAND_DISPLAY` to register the screencopy
protocol. Started before sway it dies with `wayland: failed to connect to
display`, and the failure is nearly invisible — the frontend still owns the portal
name and still advertises `org.freedesktop.portal.ScreenCast`, but every call
answers *"No portal implementation"*.

**No `portals.conf` is needed.** The frontend scans
`$datadir/xdg-desktop-portal/portals/*.portal` and matches `UseIn` against
`$XDG_CURRENT_DESKTOP`; `wlr.portal` lists `sway`. `portals.conf` only overrides.

### Screenshot is unavailable, and it is upstream's structure

`xdg-desktop-portal.c:281` exports `portal.Screenshot` only if a backend also
implements `org.freedesktop.impl.portal.Access`:

```c
implementation  = find_portal_implementation ("org.freedesktop.impl.portal.Access");
implementation2 = find_portal_implementation ("org.freedesktop.impl.portal.Screenshot");
if (implementation != NULL && implementation2 != NULL)
    export_portal_implementation (connection, screenshot_create (…));
```

`Access` is the permission-prompt side, provided only by the gtk, kde and gnome
portals; `wlr.portal` ships `Interfaces=Screenshot;ScreenCast`. So on CLAY the
frontend omits `Screenshot` entirely. `ScreenCast` needs no `Access` backend and
works.

This is **not** treated as a bug to be worked around, and specifically not by
patching the `if`. It is a missing feature: a desktop needs *someone* to ask the
user for permission, and faking that would be worse than having no screenshot
portal. It closes with `xdg-desktop-portal-gtk` in Phase 15, when GTK arrives.
Adding it sooner was considered and rejected: it is three more packages and a long
build for an interface the step did not ask for, and `ScreenCast` — the headline
wayland portal — already works end to end.

## Three bugs found on the way, all of them silent

These are recorded because each produced a *plausible* wrong conclusion, which is
what made them expensive.

### `/run` was not a tmpfs

`clay-session` asserted in a comment that "`/run` is a tmpfs mounted by
clay-init". It was not. `/run` was an ordinary directory on the read-write ext4
root, so runtime state survived every reboot: stale `sway-ipc.<uid>.<pid>.sock`
and `*.lock` files accumulated, and a stale `/run/seatd.sock` inode still
advertised `SO_ACCEPTCON` with no process behind it — so `connect()` failed with
`ENXIO` ("No such device or address") while `lstat` said there was a socket there.
That reads as a permissions problem and sends you looking in the wrong place.

Now mounted in `clay-init`'s `pseudo_fs()`. `/run` is empty in the image, so the
tmpfs shadows nothing, and `clay-session` *checks* the mount and reports a
fallback rather than assuming the invariant it used to only claim.

### A startup race between `rc.boot` and the session

`clay-init` spawns `rc.boot` and `clay-session-run` as **siblings** and waits for
neither. `clay-session-run` exists precisely to wait for rc.boot's milestones —
it already waited for `/dev/pts` and `/dev/shm` — but not for `/etc/machine-id`,
which `rc.boot` generates on first boot and which `dbus-broker-launch` refuses to
start without.

So the session bus came up on some boots and not others, with no other change to
explain it, and the failure mode is silent by nature: no error anywhere, just a
missing socket, and a session where portals, media keys and notifications quietly
did nothing. The machine-id is now in `clay-session-run`'s precondition list, with
a second bounded wait at the point of use.

### The session config rewrite silently matched nothing

`session.conf` indents its `<listen>` element by two spaces (it is nested inside
`<busconfig>`), so the obvious `s|^<listen>…|…|` never matched — it exited 0
having changed nothing. The bug survived two phases because the substitution is
normally *masked*: `clay-busd` hands `dbus-broker` a socket by activation, so the
config line is only a fallback, and it only matters if the activation path ever
stops working. The pattern now tolerates leading whitespace, and the result is
grepped for the expected path, which is the only thing that turns a silent
non-substitution into an error.

## Audio readiness, and the same mistake twice

Both the audio stack and the portal frontend start in a **background subshell**
and are not waited for. Waiting for the default sink in Phase 14 Step 2 pushed
startup past `clay-session-run`'s 40s budget and the session was declared
NOT-READY; a GUI that never appears is worse than a desktop that appears a few
seconds before its mixer. The portal probe was briefly on the critical path and
moved off it for the same reason — a desktop that appears late is a bug, and
`xdg-desktop-portal` is additive.

## Kernel: `CONFIG_FUSE_FS`

`fuse3` is a hard build dependency of `xdg-desktop-portal`
(`subdir('document-portal')` is unconditional), and the Document portal mounts
through FUSE. defconfig does not set `CONFIG_FUSE_FS`, and without it there is no
`/dev/fuse`, so every FUSE mount is impossible. One config line, and the portal
stack becomes functional rather than merely present.

Two packaging obstacles fell out of that:

- **`fuse3` cannot be installed in the chroot.** `util/install_helper.sh` ships a
  static `/dev/fuse` character device, and `mknod(2)` of a character device is not
  permitted in a user namespace — the install step fails with `Operation not
  permitted`. It is also redundant: `CONFIG_DEVTMPFS_MOUNT=y` means the kernel
  creates the node. Patched out, with the `fusermount3` setuid bit (the part that
  matters) untouched.
- **`xdg-desktop-portal` hard-requires flatpak on Linux.** `dependency('flatpak',
  required: host_machine.system() in ['linux'])` with no option to disable it,
  unlike its five siblings `systemd`, `geoclue` and `libportal` which are all
  `required: get_option(...)`. The apparent escape hatch, `-Dflatpak-interfaces-dir`,
  cannot work: the value goes to `files()` in `data/meson.build`, which rejects any
  path outside the source tree, and the XML it names is not in the tarball at all.
  The patch adds the `flatpak` feature option the others already have.

## Dead weight, honestly labelled

`bubblewrap` is a `find_program('bwrap', required: <linux is always true>)` for a
path that only records sandbox info in the icon validator; `json-glib` is declared
at `meson.build:103` and referenced by nothing at all. Neither is optional in any
sense, so both are built — but the second is a dead hard dependency upstream, and
the first is one more package for a code path CLAY will not use.
