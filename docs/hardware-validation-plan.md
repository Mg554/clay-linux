# CLAY Hardware Validation Plan

Status: **plan only — no hardware lab exists yet. No hardware-specific fix is authorised until
it does.**

## The rule this document exists to enforce

**QEMU validation and hardware validation are different activities with different meanings, and
conflating them produces false confidence.**

CLAY has been validated exclusively under QEMU with `virtio-gpu`, `virtio-blk`, `e1000` and no
radio. That environment exercises the *installer*, the *filesystem*, the *boot chain* and the
*bus*. It cannot exercise a single physical device class. Specifically:

> No radio, no Bluetooth adapter, no real GPU, no audio codec, no USB device, no NVMe/SATA/SD
> controller, and no suspend/resume path exists inside QEMU.

Therefore the marker `CLAY-WIFI-NONE: no wireless interface present` is **correct and
expected**. It is evidence that CLAY's detection logic works and that the absence is
environmental. It is **not** evidence that Wi-Fi works, and it must never be reported as such.

Anything gated on hardware is listed below as **BLOCKED — needs lab**. Nothing in this document
has been validated, and no claim about these subsystems may be made until the corresponding
test has an observed result.

## What QEMU *can* legitimately certify

| Area | Why QEMU is sufficient |
|---|---|
| Installer correctness | Logical partitioning, file extraction, manifest handling |
| Filesystem integrity | `e2fsck`, clean unmount, fsync behaviour |
| Boot chain | GRUB → firmware → kernel → init → session, on a disk with no host help |
| Userspace init | PID 1, getty, service ordering, D-Bus readiness |
| Package integrity | Signature, manifest, dependency ordering (all logical) |
| Resource ceilings | Install completes at **384 MB** guest RAM; measured, not assumed |

## What only hardware can certify

### 1. Wi-Fi — P0, and currently **doubly blocked**

Blocked by two independent defects, in order:

1. **Module ordering (software).** `busybox modprobe` does not honour `modules.dep`, so
   `mt7921e`, `ath10k_pci`, `ath11k_pci`, `rtw88_*`, `rtw89_*` and `btusb` all fail on first
   load with 386 `Unknown symbol` errors. A radio will enumerate at the PCI level and then
   produce **no driver**, so `ip link` will show nothing and the failure will look like "no
   network". This must be fixed and re-verified in QEMU *before* the lab is booked, or the lab
   session will be wasted diagnosing a known software bug.
2. **Radio association.** Genuinely untestable without a radio and an AP.

Minimum hardware matrix — at least one device from **each** family CLAY ships drivers for,
because each has a distinct dependency chain and a distinct firmware layout:

| Family | Driver | Why it must be tested separately |
|---|---|---|
| Intel | `iwlwifi` | Needs firmware from `/usr/lib/firmware/intelwifi`; largest firmware payload |
| Qualcomm Atheros | `ath10k_pci` | Needs `ath10k_core`; firmware under `ath10k/` |
| Qualcomm Atheros | `ath11k_pci` | Needs `mhi`, `ath11k`; different firmware layout |
| MediaTek | `mt7921e` | Needs 4 modules (`mt7921-common`, `mt792x-lib`, `mt76-connac-lib`, `mt76`); **no firmware exists upstream — this device can never work** |
| Realtek | `rtw88_*` | Needs `rtw88_core`; several variants |
| Realtek | `rtw89_*` | Needs `rtw89_core` + `rtw89_8852b_common` |

Test procedure per device:

1. `lspci -nn` confirms the device is seen by the kernel.
2. `lsmod` shows the driver **and** every dependency from `modules.dep`.
3. `ip link show` shows a wireless interface (not just a PCI device).
4. `iw dev` enumerates the PHY and its interface.
5. `fwupdmgr get-devices` / a firmware check confirms no blob is missing.
6. `iwctl` finds the daemon **via the bus** (`net.connman.iwd` present) — not via `pgrep`.
7. `iwctl scan` returns networks.
8. Associate to a real AP; obtain a DHCP lease; **transfer a large file** (Wi-Fi success is not
   "associated" — it is "carried traffic").
9. Reboot and repeat association with no manual intervention.

### 2. Bluetooth — P1, blocked by the same module-ordering defect

`btusb` is one of the eight failing modules. Requires: adapter enumeration, `btmgmt info`,
pairing with a real device, and an audio profile if that is claimed as supported.

### 3. GPU — P1

virtio-gpu is not a GPU. Test: `DRM` device node appears, `sway` reports a real renderer, a
GL application runs, and **no software fallback** (`llvmpipe`/`kms_swrast`) is used silently.
Mesa's EGL path already had one real failure (`libLLVM-17.so` missing) that virtio-gpu did not
reliably reproduce — this is exactly the class of bug that hides until real hardware.

### 4. Audio — P1

No device in QEMU. Test: ALSA/PipeWire enumerates a codec, playback and capture both work, and
volume control is functional. Note `rc.boot` already warns that PipeWire will not enumerate
hardware without udev data.

### 5. USB — P1

Test: USB 2.0 and USB 3.x devices of several classes (mass storage, HID, video), hotplug and
cold-boot enumeration, and a device that requires a quirk.

### 6. Storage — P1

Test beyond virtio-blk: NVMe (if `CONFIG_BLK_DEV_NVME` is enabled — **verify**), SATA, USB
storage, and SD. For each: cold boot enumeration, sustained write with fsync, and correct
unmount on power loss.

### 7. Suspend / resume — P2

Test: suspend from a GUI session, resume to the same session, network reassociation after
resume, and whether the clock re-syncs. Note `CONFIG_ACPI_SLEEP=y` is set but this has never
been exercised.

### 8. Power management — P2

Test: CPU governor behaviour, frequency scaling, and battery status on a laptop.

## Lab prerequisites before the first session

1. The module-ordering P0 is fixed and re-verified **in QEMU**. Non-negotiable.
2. `CLAY-MOD-OK` reports truthfully, so a driver that fails to load says so.
3. A scripted capture harness that records serial **and** a durable on-disk log, because
   kernel printk destroys console markers by interleaving mid-token.
4. At least two machines, so a failed flash can be recovered.
5. A written expectation for every test **before** running it, so a passing result cannot be
   reinterpreted afterwards.

## Explicitly out of scope for hardware validation

No hardware-specific workaround will be written until a failure is observed on real hardware
and reproduced in a lab. Guessing at device quirks from datasheets is how a distribution ends
up with a firmware-blob pile and no explanation for any of it.
