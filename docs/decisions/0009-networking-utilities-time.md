# 0009 — A DHCP client, a trust store, and two packages fighting over `libudev`

Status: accepted (Phase 16 Step 1, 126 → 133 packages)
Follows 0008 (toolchain, icon stack, rendering).

The step was four tidy items. Two of them turned out to be understated — one of
them by a factor of six — and the verification produced a finding that is not a
defect in anything built here but is the most interesting thing in the step.

## "Ship `mpc`"-style understatement, again: CLAY had no CA bundle at all

The curl item was "unblock and build curl, now backed by your working OpenSSL".
curl built, linked against OpenSSL 3.5.7, and would have failed **every** TLS
request, because the image had:

```
/etc/ssl/certs                    MISSING
/usr/share/ca-certificates        MISSING
/etc/ssl/certs/ca-certificates.crt MISSING
```

No trust anchors. A curl with no CA store does not degrade — it fails
verification on every peer, so the user reaches for `-k`, and the failure mode
looks like "TLS is broken" rather than "there is nothing to trust". The same
shape as the compiler that could only compile `int main`.

It cannot come from the curl tarball either: curl has not shipped a `cacert.pem`
since 2019 and its INSTALL documentation tells you to fetch one. It comes from
**curl.se**, which **publishes a sha256 for the file that matches the download**:

```
a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505  cacert.pem
```

That is a better provenance story than Debian's `ca-certificates` repack: the
bundle is maintained by the curl project and its integrity is verifiable exactly
like every other pin in `versions.md`. 121 roots, Mozilla data current as of
2026-09-25, installed to `/etc/ssl/certs/ca-certificates.crt` — the path both
OpenSSL's `openssl.cnf` and curl probe by default, so nothing needs `--cacert`.

Deliberately *not* reproduced: `ca-certificates`' own layout of
`/usr/share/ca-certificates/<org>/<name>.crt` plus a regenerating
`update-ca-certificates`. That needs perl and a regeneration hook and buys
nothing when the bundle is one verified file.

## `busybox` was shadowing iproute2, and nobody had noticed for thirteen phases

`/usr/bin/ip` was a symlink to `busybox`, and `/usr/bin` precedes `/usr/sbin` in
the session's `PATH`, so **iproute2 7.2.0's real `ip` at `/usr/sbin/ip` was
unreachable by default.** Found because `ip -V` — the cheapest possible probe of
which `ip` answered — reported `BusyBox v1.38.0`. `ip monitor`, `ip -j` and every
other iproute2-only feature had been unavailable since Phase 2, in an image that
contained a package providing them, with nothing failing.

Resolution lives in `mkunion.sh`, and **placement is load-bearing**: it runs
immediately after the usrmerge fold (`/bin` → `/usr/bin`), not with the other
whole-image fixups. busybox ships its applets as `./bin/<applet>`, which only
become `/usr/bin/<applet>` when that fold copies them, so a check placed earlier
finds nothing to remove and silently does nothing. The first attempt at this was
placed earlier and did exactly that.

The list is one name. iproute2 7.x ships `ip` and `tc` but has **dropped
`route`**, so busybox keeps `route`; same for `ifconfig` (net-tools, deprecated
rather than replaced), `ping` and `traceroute` (iputils and traceroute, neither
built) and `arping`.

## `dhcpcd` replaced busybox `udhcpc`, and three things went wrong on the way

CLAY has used `udhcpc` since Phase 12 and it worked. It is a busybox applet
behind a symlink, with no lease persistence, no pidfile, no control socket and
no hooks. `dhcpcd` is a real client daemon. Replacing it surfaced three separate
problems, each of which presented as something it was not.

**1. `chronyd -q` hung the boot, and it looked like a broken compositor.**

Not dhcpcd at all — chrony, whose line is *before* the network check in
`rc.boot`. From `chronyd -h`:

```
-q  Set clock and exit
-n  Don't run as daemon
-d  Don't run as daemon and log to stderr
```

`-q` reads like "quiet", "quick" or "daemonise" and is none of them: it makes
chronyd do **one** synchronisation attempt and **blocks** until it finishes. On a
network that cannot reach an NTP server it waits out its whole retry schedule —
and because this is `rc.boot`, nothing after it ever ran:

```
CLAY-CHRONY-START          <- the last boot marker, and then nothing
clay-session-run: CLAY-SESSION-NOT-READY after 11s
clay-session-run: session exited with status 1
```

The network check never printed and the session was never launched. Plain
`chronyd` daemonises and returns, which is what an rc script wants. There is now
a bounded readiness wait that prints `CLAY-CHRONY-OK` or `CLAY-CHRONY-FAIL`.

**2. `-T 2` made dhcpcd try to configure an interface named `2`.**

`dhcpcd --help` says `-t, --timeout seconds` and lists `-T` only inside the
boolean cluster `[-146ABbDdEGgHJKLMNPpqTV]`, where it means "test the interface".
So `-t 5` was a **five-second timeout** (not five retries, as `udhcpc`'s `-t`
meant) and `-T 2` consumed no argument, leaving `2` as a *positional* argument —
an interface name. The result was:

```
invalid vendor format: eth0
```

and no lease, ever. An option that silently reinterprets the next argument as an
interface name is worth writing down, because the error message points nowhere
near the cause.

**3. The lease was obtained, and then thrown away.** The missing address came with
`/etc/resolv.conf: nameserver 10.0.2.3` — the *lease-provided* nameserver — so
the hook had run and the lease had been accepted, and the interface was still
unconfigured. `-b` forks but does **not** create a new session, so dhcpcd stayed
in `rc.boot`'s process group with the console as its controlling terminal. When
`rc.boot` ended with `exit 0`, the session leader went away and the hangup reached
dhcpcd as SIGHUP; a DHCP client releasing on exit takes its address and route
with it. `setsid` fixes it. chronyd does not need this — it double-forks to
daemonise, which is why `CLAY-CHRONY-OK` survived while dhcpcd did not.

A fourth trap, worth recording because it is a *regression* rather than a bug:
`dhcpcd -b` returns immediately, so the straight `ip -4 addr show eth0` that
follows races the lease and loses. The old `udhcpc -q` blocked until it had an
address, so the check could rely on one existing. There is now a bounded 30 s
wait for the lease, which preserves the property the old flags provided.

## The finding: two packages ship `libudev.so`, and the shim has never been used

`lspci` and `lsusb` both abort:

```
Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109,
function udev_hwdb_get_properties_list_entry(). Aborting.
```

One root cause, two victims, and it is **not** a bug in anything built for this
step. Two packages ship the same shared object:

| package | files |
|---|---|
| `libudev-zero` 1.0.5 | `libudev.a`, `libudev.so`, `libudev.so.1` — no versioned soname |
| `sdlib` 257.13 | `libudev.so`, `libudev.so.1`, **`libudev.so.1.7.10`** |

Packages are extracted in name order, `libudev-zero` before `sdlib`, so **sdlib's
full systemd libudev overwrites the shim.** The image proves it:

```
/usr/lib64/libudev.so.1 -> libudev.so.1.7.10     <- only sdlib ships this name
libudev.pc: Version: 257                        <- sdlib's, not 1.0.5
strings libudev.so.1.7.10 | grep libudev-hwdb   <- 3 matches
```

`libudev-zero` exists to be a *minimal* libudev for libinput, deliberately
without systemd's baggage. It has never been the libudev in the image. Neither
`pkg-closure.sh` nor `verify-repo.sh` notices, because both check dependency
*names* and neither tracks file *ownership* across packages — which is a real gap
in the repo tooling, not just an oversight here.

The abort is then triggered by a second, independent fact: **CLAY has no udev
database at all.**

```
/usr/share/hwdata    absent
/usr/share/misc/pci.ids  absent
/etc/udev/hwdb.d    absent
```

systemd's libudev asserts when the hwdb lookup has no database, rather than
returning NULL the way a cache miss should. Anything that queries hwdb dies, and
both of these do: `lspci` (names come from the database) and `lsusb` (model
strings do). `setpci` works — it only reads a register — and `setpci -s 0.0
VENDOR_ID` returns `8086` with PCI config space plainly readable. The hardware is
there; the enumeration path is what breaks.

**Not fixed here, deliberately.** Deciding which `libudev` is canonical is a real
packaging decision with consequences either way — sdlib's is what libinput has
been linking against for phases and works, while libudev-zero's is the documented
intent — and the alternative fix is to ship `hwdata`, which is another data
package. Both belong in their own step. The honest state is recorded instead:
`lspci --version` and `lsusb --version` run, `setpci` reads registers, PCI and
USB devices are enumerable through sysfs, and full enumeration through the
libudev path aborts.

## Five build systems, and one of them is a Makefile that says "just run make"

- **dhcpcd 10.5.2, chrony 4.9, curl, libusb** — autotools with a pre-generated
  `configure`
- **usbutils 019** — meson (no `meson_options.txt` at all, so no flags)
- **pciutils 3.15.0** — a hand-written `Makefile`; the README says *"Just run
  `make` to compile the package"*. It also carries **libpci** in its own `lib/`
  subdirectory, so one tarball gives both `lspci`/`setpci`/`ls-vpd` and the
  library, and there is no separate libpci package.

Two of those need more than a flag:

**dhcpcd and chrony cannot be built out-of-tree.** `auto()` builds in `build/`
and neither supports it. dhcpcd ships a literal `Makefile` (not `Makefile.in`)
and its configure writes `config.mk` beside it, so out-of-tree the configure
*appears to succeed* — it prints a full variable summary — and then
`make: *** No targets specified and no makefile found`. chrony's configure is
hand-written and contains **zero** references to `srcdir`; it regenerates its
Makefiles with a bare `sed ... $f.in > $f`, so out-of-tree it dies at the very
end, after reporting a perfectly good feature summary:
`../configure: line 1142: Makefile.in: No such file or directory`. Its tarball
does ship `Makefile.in` and has no `configure.ac`, so autoreconf is neither
needed nor available (the chroot has no autotools at all).

**pciutils' Makefile hardcodes `CC=cc` in its non-cross branch**, and CLAY ships
no `/usr/bin/cc` — so the build died at `make[1]: cc: No such file or directory`.
That symptom names a missing program and says nothing about why. It is fixed at
the source rather than worked around: **`/usr/bin/cc` is now a symlink to `gcc`
inside the gcc package.** `cc` is the name every build system assumes exists,
autoconf merely falls back to it, and two builds in this one step were lost to
its absence. A compiler without `cc` is a compiler with a trap in it.

The same step also made **gcc live-install** into the chroot. Its block was the
one that installed to `$STAGE` only, so the chroot's compiler was not the gcc
package at all but an accumulation in `rootfs/usr/bin` from some earlier run,
invisible because `/rootfs/` is git-ignored — and that is why the `cc` symlink
had no effect on dhcpcd, which configures inside the chroot and never saw it.

## CLAY_LIVE, for the third time

`usbutils` reported `Dependency "libusb-1.0" not found` even though the libusb
package plainly ships `/usr/lib64/pkgconfig/libusb-1.0.pc`. `auto()` stages and
packs but does not live-install, so the `.pc` existed in `$STAGE` and not in the
chroot root where pkg-config looks. Same trap as `mpfr`/`mpc` in Phase 15 Step 3.
The rule is now stated three times in the driver, which is three times too many:
**if package B consumes package A's `.pc` inside the same driver run, A must be
live-installed.** The durable fix is to make `auto()` live-install by default, or
to have the closure check detect a missing `.pc` in the chroot; neither is done.

## Chrony: honest about what a local reference clock is

`/etc/chrony.conf` lists the real pool and servers, and adds
`local stratum 10`. That is not a fallback bolted on after a failure — it is
what makes the file honest under QEMU, which **does not relay UDP to the
public internet**. A chronyd on this network will never complete a query to
`pool.ntp.org` and will sit at "Not synchronised" until it gives up. Any test
asserting the clock synchronised to an external source would be asserting
something impossible.

`local stratum 10` is chrony's designed answer: a reference clock activated only
when no real source has been reachable for a while, at stratum 10 so a client can
tell it is terrible. Observed: `Reference ID : 7F7F0101`, offsets at zero.

## What could not be verified, and why that is the correct answer

**TLS certificate verification.** QEMU's user-mode network relays nothing to the
public internet, so there is no TLS peer and no CA that could have signed for it.
What is verified: curl is linked against OpenSSL, the trust store holds 121
roots, **OpenSSL itself parses them** (`openssl storeutl -noout -certs`, not a
count of `BEGIN CERTIFICATE` markers, because the question is whether OpenSSL can
*read* the store), and curl is the process that would use it. A successful
handshake here would be asserting something false.

**A real HTTP request** is served from *inside* the guest rather than from a
server on the host. The first attempt ran one on the host and curled
`10.0.2.2:8731`, expecting slirp to forward it; slirp refused, and the test was
measuring QEMU's port-forwarding rather than curl. A loopback request between two
processes in the same image is the smaller, more honest claim: curl speaks HTTP
over a socket to a real server, returning `<!DOCTYPE HTML>` and HTTP 200, and
failing cleanly with exit 7 on a dead port.

## The D-Bus question, answered precisely

The request was for "unprivileged or system-managed interface control **over
D-Bus**". Neither `dhcpcd` nor chrony speaks D-Bus, and no small daemon does, so
that part of the goal is not met and is not claimed. What CLAY does expose over
the session bus is `org.freedesktop.portal.NetworkMonitor`, served by the Phase 15
portal stack, and `NetworkMonitor.GetStatus` answers — that is the real D-Bus
network-status surface and it is verified working. Interface *configuration*
remains root-and-script, which is consistent with how CLAY already runs
everything else: root, with privileges dropped deliberately at the boundary.

## Also fixed or added

- **`libudev` version reported 257 to pkg-config**, and `usbutils` requires
  `>= 196`, so that dependency happened to be satisfied — by the package that
  should not be the one in the image, which is a happy accident rather than a
  design.
- `dhcpcd` is built `--disable-privsep` because CLAY's `/etc/passwd` contains
  only `root` and `clay`: there is no `nobody`, no `_dhcpcd`, no system accounts
  at all, so configure stops with *"No suitable user found for Priviledge
  Separation!"*. Running as root matches CLAY's own model anyway — seatd,
  pipewire and sway all do. A distro that cannot drop privileges should gain a
  `nobody` account, and that is the follow-up.
- **chrony's client and daemon install to different directories**: `/usr/sbin/chronyd`
  but `/usr/bin/chronyc`. An assertion that looked for both under `sbin` would
  have "passed" the build only by being wrong about where it had just installed
  them.
- `libpci` ships only the soname `libpci.so.3`, not the `libpci.so` development
  symlink, so `-lpci` will not link. Runtime `dlopen` and lspci's own use are
  fine.

## Verification

**25/27** Phase 16 Step 1 in-guest checks, with the 2 failures sharing the single
`libudev` cause above and reported as failures rather than redefined to pass.

- DHCP: `dhcpcd` running with a pid, lease, address `10.0.2.15/24`, default route
  via `10.0.2.2`, resolver from the lease; `CLAY-NET-OK`; `udhcpc` gone
- DNS: real names resolve through the lease's nameserver
- `ip` is iproute2 7.2.0, not busybox
- curl: OpenSSL-backed, 121 roots, OpenSSL parses them, real HTTP 200 over a
  socket, clean exit 7 on a dead port
- `lspci` and `lsusb` run and report versions; USB devices and an xHCI controller
  are enumerable via sysfs; `setpci` reads registers
- time: `chronyd` running, `chronyc tracking` answering with reference
  `7F7F0101` and zero offsets
- D-Bus: `NetworkMonitor` exported, `GetStatus` answers
- **24/24** Phase 15 regression checks, no regression from 7 new packages
- dependency closure over **133 packages**, `verify-repo` **16/0**,
  `fetch-sources` **136 verified / 0 failed**, 133 packages and 133 signatures
