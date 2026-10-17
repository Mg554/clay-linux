# CLAY — Daily-Driver Roadmap

Status: agreed priority order. Written after Phase 17 proved the system renders pixels
(see `scripts/verify-gfx.sh` and `docs/decisions/0012`), and before any of it is built.

This document records **what is missing**, measured rather than estimated, and the order
in which the work should be done. Every "no" below was checked against the shipped image
or the kernel config, not inferred.

## The order, and why

```
A1  clay-install            ─┐ unblocks every hardware test
A2  linux-firmware          │
B1  Wi-Fi drivers + manager  │ the two things that stop a laptop from being usable
C1  display manager         │
C2  web browser             ─┘
```

A1 first because **nothing else can be validated without it**. Every driver, every
desktop component, every firmware blob is currently testable only inside QEMU. An
installer converts the project from "a system that boots in a VM" to "a system that can be
tested on the machine it is meant for", and it is the precondition for measuring anything
in Phase B honestly rather than by inference.

A2/B1 next because wireless is the single most common reason a laptop is unusable, and
CLAY currently has **no vendor Wi-Fi driver at all** — `cfg80211` is built in and nothing
speaks to any actual chipset.

C1/C2 after that, because a desktop you cannot log into graphically and cannot browse the
web with is a demonstration, not a daily driver.

D (trustworthiness) follows. It is what makes the system *trusted* rather than merely
usable, and it is deliberately not first: an unmeasured system on a laptop that cannot
boot is a worse problem than a measured one on a laptop that can.

---

## Phase A — Installable

Nothing else can be tested on hardware until this exists.

| # | Task | State |
|---|---|---|
| A1 | `clay-install`: partition, ext4 root, ESP, deploy packages, install GRUB2, generate `fstab` | **implemented** — `rootfs/usr/sbin/clay-install`, shipped in the image and used to install onto a real disk (`scripts/verify-daily-loop.sh` installs and then boots the target) |
| A2 | `linux-firmware` as a package (Wi-Fi/BT blobs) | **implemented as a derived subset** — the `firmware` `.clay` ships 540 entries, regenerated from a pinned upstream commit by `scripts/fetch-firmware.sh` (not the ~500 MB upstream tarball) |
| A3 | First-boot wizard: user, password, timezone, hostname | accounts are hand-written in the image |
| A4 | `fsck` of `/` at boot | **zero references in the tree.** A power cut can leave ext4 needing repair that nothing performs |

## Phase B — Hardware breadth

SUPERSEDED (M7): `CONFIG_MODULES` is no longer disabled. Modules were turned ON in Phase A2,
when the wireless drivers had to be loadable so they stop probing before the root filesystem
exists (`scripts/chroot-build-kernel.sh:337`). MEASURED in the current image:
`lib/modules/6.12.110/kernel/drivers/net/wireless/ath/ath10k/ath10k_pci.ko` (108 440 bytes) is
a real loadable module, and `modprobe` is used at boot. So "every driver must be `=y`" is no
longer the constraint: drivers can be modules, and a kernel's size is no longer the price of
breadth. The cost that replaced it is the one ath10k is currently paying (see M7 NOTES §C1).

| # | Task | State |
|---|---|---|
| B1 | Wi-Fi: `iwlwifi`, `mt7921e`, `ath10k`, `rtw88`; `wpa_supplicant` or `iwd`; NetworkManager | `cfg80211` built in, **no vendor driver**, no manager |
| B2 | GPU: `amdgpu`, `i915`, `nouveau` | **none.** Software rendering only |
| B3 | Wired NIC: `rtl8169`, `r8169`, `igc` | only `e1000` |
| B4 | Bluetooth: `btusb` + `bluez` | none |
| B5 | USB3, SD, audio and input breadth | thin |
| B6 | Secure Boot: shim + signed kernel/modules | absent |

## Phase C — A usable desktop

| # | Task | State |
|---|---|---|
| C1 | Display manager / graphical login | only serial `agetty`; the session auto-starts as a fixed user |
| C2 | Web browser | **none** |
| C3 | File manager, text editor, image viewer | none |
| C4 | Settings panel (network, display, users) | none |
| C5 | Screen lock (`swaylock`) | none — a daily driver must lock |
| C6 | `LANG=C` → a UTF-8 locale | foot warns on every launch |
| C7 | Notifications, clipboard, power/brightness | partial (`pw-cat`) |
| C8 | Finish the boot splash | implemented and shipping (`clay-splash` runs at boot, logs `no connectors after 30000ms` and continues without a display); `docs/decisions/0013` **does not exist** — the decisions stop at 0012 |

## Phase D — Trustworthiness

Nothing measures or verifies the running system today.

| # | Task | State |
|---|---|---|
| D1 | `SMEP`, `SMAP`, `CET_IBT`, `FORTIFY_SOURCE` | stack canaries and ASLR only |
| D2 | `dm-verity` + verified root | absent |
| D3 | Secure Boot, signed kernel and modules | absent |
| D4 | SELinux or AppArmor | compiled into the kernel, **not present in the image** |
| D5 | Encrypted root (LUKS) | absent |
| D6 | Firmware updates (`fwupd`) | absent |
| D7 | `stable` channel with phased rollouts | absent |

## Phase E — Supportability

| # | Task |
|---|---|
| E1 | Crash reporting and a working bug-report path |
| E2 | Hardware compatibility database |
| E3 | Live USB / rescue mode |
| E4 | Hardware test matrix in CI |

---

## What already exists

Worth stating plainly, because the roadmap above is a long list of absences and it should
not be mistaken for a list of defects in what is there.

- 138 signed packages, `verify-signing.sh` 148/148
- Hermetic, sha-pinned sources; no network inside the chroot; reproducible from a clean
  checkout
- 100% file-ownership cleanliness, with 12 overlaps *declared with named winners* rather
  than suppressed
- A real C PID 1 (`clay-init`): mounts, reaps, respawns, and handles power signals
- Verified clean shutdown — writers stopped, filesystems detached, `/` remounted read-only
- A **visually verified** graphical desktop: sway, swaybar, a rendered `foot` window,
  anti-aliased glyphs, on a real framebuffer

The foundation is the hard part and it is largely done. What the roadmap above describes is
accumulation — drivers, applications, and years of hardware reality — not a rewrite.

## Honest scale

A daily-driver Linux represents roughly 15–20 years of work across thousands of
contributors. Phases A through C are achievable in a focused effort. D and E are a
multi-year programme, not a phase. Anyone told otherwise is selling something.