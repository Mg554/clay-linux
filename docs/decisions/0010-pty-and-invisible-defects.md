# 0010 — a terminal emulator cannot open a PTY, and nothing tells you

**Status:** accepted (Phase 16 Step 2)
**Supersedes:** nothing
**Relates to:** 0008 (renderer choice), 0009 (the `tty` group was empty)

## The symptom

`foot` — which was already built, already linked, and already bound to `Mod4+Return` —
would not start. The session came up, sway ran, swaybar ran, the panel drew, the session
bus answered. And:

```
$ foot
 err: wayland.c:1822: failed to connect to wayland; no compositor running?
 err: terminal.c:1195: failed to open PTY: Permission denied
```

The second message is the real one, and it is the only reason this document exists. The
first is a red herring: a probe launched before sway's backend exists produces it too, and
the two are indistinguishable from outside. Several diagnostic runs chased the wrong one.

## Why it happened: three separate things, each plausible, none sufficient

`/dev/ptmx` is a character device `crw--w---- root:tty` — mode **0620**. The group has
**write but not read**. `open("/dev/ptmx", O_RDWR)` needs both, so a member of group
`tty` still gets `EACCES`.

Three separate contributors had to be dealt with:

**1. `tty` was an empty group.** `/etc/group` had `tty:x:5:` with no members. Fixed in
`scripts/init-etc.sh`. On its own this changes nothing — see below — but it is required,
because the mode is group-owned.

**2. `ptmxmode=0666` does not set the mode of `/dev/ptmx`.** This is the genuinely
confusing part, and it is documented in util-linux's own man page. There are two devices:

| device | created by | mode source | observed |
|---|---|---|---|
| `/dev/ptmx` | devtmpfs, when the ptmx driver registers | hardcoded 0620 root:tty | `crw--w----` |
| `/dev/pts/ptmx` | the devpts superblock | the `ptmxmode=` mount option | `crw-rw-rw-` |

So the mount option looks like it fixed the thing and did not. `/proc/mounts` listed
`ptmxmode=666` while the master was 0620, which is a contradiction that reads like a
kernel bug and is just two devices.

**3. A `chmod` alone is not enough, and this is the part not fully explained.** With a
verified `chmod 0666` in `rc.boot` — a bounded retry loop that *checks the result* and
prints `CLAY-PTMX-OK` — the mode was still 0620 when the session came up:

```
rc.boot:            pts/ptmx 666   (verified, says so)
clay-session-run:   pts/ptmx 666   (verified, says so)
~35s later:         pts/ptmx 620 root:tty
```

Changing the devpts mount from `mode=0620` to `mode=0666` did not stop it either, which is
the part that should have stopped it: `mode=` is the superblock's default for the nodes it
creates, so any node *it* created would be 0666. The re-creating actor was never
identified, and a manual chmod at the later point held indefinitely, so it is not a
periodic reset either.

## What was done, and what that says about the fix

Three things, none of which is a complete explanation, all of which are cheap:

1. `clay` added to group `tty` (`init-etc.sh`).
2. `/dev/ptmx` made a symlink to `pts/ptmx`, which is what util-linux prescribes and what
   every distribution ends up with — arranged by udev there. CLAY has no udev rules
   daemon, so it is arranged where the device appears.
3. devpts mounted with `mode=0666` instead of `mode=0620`, so a node created by devpts
   cannot come out group-writable-only.
4. The invariant is **asserted and reported** at three points in `clay-session-run`
   (session start, session ready, session +8s), because the reversion happens inside the
   20–35s window in which the session comes up.

Point 4 is the honest part. The response here is *not* "understand the actor" — not with
this much evidence — but "stop depending on it". The invariant is trivial to re-assert and
catastrophic to lose, and a check that reports on every boot is worth more than a theory
that is wrong. The trade-off of `mode=0666` (any process can read another's terminal) is
stated in `rc.boot` rather than left implicit; on a multi-user box `0620` is the better
default and only the assert-and-retry approach is correct.

## The general lesson, which cost more than the bug

**`sh -n` is not a content check, and neither is a passing test suite.**

The failure mode here is silent in a way that is worth generalising. The desktop is
*healthy*: the compositor runs, the panel runs, the session bus answers, the network is up.
Nothing anywhere reports an error. A terminal simply never opens, and a user has no way to
distinguish "my distro is broken" from "this is a Linux thing".

That is why every one of these is now a build or boot gate rather than a note:

| gate | catches |
|---|---|
| `mkunion.sh`: `sway --validate` on the staged config | a config error above the keybindings, which sway swallows and which removes every binding below it |
| `mkunion.sh`: every ELF `DT_NEEDED` resolves | a binary that cannot start; found `ar`/`ranlib` needing an unpackaged `libfl.so.2` |
| `clay-session-run`: `ensure_pty` × 3, each reporting | this defect |
| `verify-repo.sh`: `rc.boot` still starts dhcpcd and chronyd | an index-based splice that deleted 99 lines of `rc.boot` and passed `sh -n` |
| `verify-repo.sh`: the driver's heredoc body parses | an unbalanced `if` that made 240 lines of the driver unreachable |

The last two are checks against *my own* mistakes rather than the image's, and they are
here because the mistake rate was the problem: during this step, an index-based line splice
destroyed 99 lines of `rc.boot`, and a second splice joined a `fi` to the next line so that
an `if` swallowed 240 lines of the packaging driver. Both passed every syntax check
available. Neither was caught until a build or a boot failed, and the second cost a full
build cycle to diagnose.

## What is still not understood

The `pts/ptmx` reversion. It is asserted against, not explained, and the comment in
`rc.boot` says so in those words so the next reader does not mistake a defence for a
diagnosis.
