# CLAY Release Readiness Matrix

Status: **Phase 1 complete — 5/5 consecutive clean cycles. Phase 2 audit delivered.**
Generated: 2026-10-05

## Phase 1 result: 5/5


> **Governing document.** This document does not restate the project's testing rules; they live
> in one place and are enforced from there: [`docs/testing-principles.md`](testing-principles.md).
> If anything below appears to state a testing rule differently, that is a defect in this file —
> report it rather than following the local wording.

| Cycle | Result | Wall | Durable boot log | Markers | WARN |
|---|---|---|---|---|---|
| 1 | PASS | 856 s | 31 lines | 14 | 0 |
| 2 | PASS | 866 s | 31 lines | 14 | 0 |
| 3 | PASS | 1018 s | 31 lines | 14 | 0 |
| 4 | PASS | 829 s | 31 lines | 14 | 0 |
| 5 | PASS | 870 s | 31 lines | 14 | 0 |

Each cycle is a complete wipe → install → standalone cold boot, asserting: `INSTALL_EXIT rc=0`,
144/144 `PACKAGE_END`, `e2fsck rc=0`, the four release-gating markers read from
**`/var/log/clay-boot.log` on the installed disk**, a `GetId` round-trip for the bus, iwd's
`net.connman.iwd` bus registration, and zero WARN lines. Serial is corroboration only.

Every row states what was *observed*, not what is intended. A row is PASS only when the
evidence is a real end-to-end check. "The daemon started" is explicitly not accepted as
evidence of a working subsystem, because the two most important findings in this audit were
exactly subsystems that reported success while being broken.

## Priority definitions

| P | Meaning |
|---|---|
| **P0** | Must work. Without it there is no product, or the product is unsafe. |
| **P1** | Required for a usable desktop. Absence makes the system not shippable as a desktop. |
| **P2** | Important. Absence is a known, documented limitation. |
| **P3** | Optional / future. |

## Minimum viable release

CLAY's minimum viable release, as measured by this audit, is:

> A self-hosted toolchain that produces a signed package set; an installer that writes a
> filesystem which boots unattended to a graphical session as an unprivileged user; a working
> kernel with **loadable** wireless and Bluetooth drivers; a system bus that actually serves
> D-Bus clients; and a documented, honest statement of what is not yet covered.

Everything else — browser, display manager, ISO, package *updates* — is P2 or P3 and is
**not** on the critical path. No implementation of those is authorised by this document.

Prerequisite 1 is **MET and was previously reported as unmet in error**: every wireless driver
does load, with all declared dependencies, on every clean boot measured — see
`docs/module-loader-investigation.md`, which retracts the earlier claim.

Prerequisite 2 is **now met**: the module validation was redesigned to state its contract and
demonstrated to fail, not merely to pass.

What genuinely remains unmet, and is what should gate a release:

1. **No physical radio has ever been validated.** Module *loading* is proven; *association*,
   firmware matching and driver behaviour against real silicon are UNKNOWN and cannot be
   resolved without hardware.
2. **Package signatures are generated and never verified.** `clay-install` performs no
   signature check, so the supply chain is unauthenticated while appearing verified.
3. **No privilege path for an ordinary user** (no PAM, no sudo/doas) and **no recovery path**.
   Both are desktop-usability blockers.
4. **No reproducible-build check and no SBOM.**

---

## 1. Verified PASS

| Subsystem | P | STATUS | EVIDENCE | TEST METHOD | BLOCKER | NEXT TEST |
|---|---|---|---|---|---|---|
| Installer completion | P0 | **PASS** | `EXTRACTION_COMPLETE 144/144` + `INSTALL_EXIT rc=0` on the durable log disk | 5× full install from `clay.img` via serial, state read from a 4th virtio disk with `debugfs` | — | Repeat after any package change |
| Installer durability | P0 | **PASS** | `e2fsck rc=0` on the target root partition after every install | Host-side `dd` + `e2fsck -fy`, independent of the installer's own log | — | — |
| Installed-disk boot | P0 | **PASS** | `GNU GRUB` → `CLAY-INIT-UP` → `CLAY-INSTALLED-ROOT-OK` from `target.img` **alone** (no system disk, no packages disk) | Cold boot with only `target.img` attached | — | — |
| Graphical session | P1 | **PASS** | `CLAY-SESSION-READY` (sway IPC socket up) | Same standalone boot | — | — |
| System bus (DBus) | P0 | **PASS** | `CLAY-SYSTEM-BUS-OK`, verified by a `GetId` round-trip to `org.freedesktop.DBus` | `dbus-send` probe on the system bus, not a socket-existence test | — | — |
| DBus config deployment | P0 | **PASS** | `/usr/share/dbus-1/system.conf` present on the installed root; installer `die`s if absent | `debugfs` stat on the installed root + installer hard check | — | Negative test: remove the config, confirm the install fails loudly (Phase 5) |
| `iwd` daemon | P1 | **PASS** | `CLAY-WIFI-DAEMON-OK: iwd serving on the system bus as net.connman.iwd` | `ListNames` on the system bus — iwd's own claim to be serving, not `pgrep` | — | — |
| Firmware payloads | P1 | **PASS** | `CLAY-FW-NONE-MISSING`; 444 blobs + `regulatory.db` present | Boot-time check that no firmware blob is missing | — | — |
| Userspace hardening | P1 | **PARTIAL** | Global `-fstack-protector-strong -fstack-clash-protection -fcf-protection`, `-D_FORTIFY_SOURCE=3`, `-Wl,-z,relro -Wl,-z,now` in `scripts/chroot-pkg-all.sh` | Read the build flags; not yet independently measured on the installed binaries | — | Phase 4: verify `checksec`-style properties on the *installed* binaries, not just the build flags |

## 2. Confirmed FAIL — real defects with evidence

| Subsystem | P | STATUS | EVIDENCE | TEST METHOD | BLOCKER | NEXT TEST |
|---|---|---|---|---|---|---|
| **Kernel module loading** | **P0 (retracted)** | **NO DEFECT — premise refuted** | 9 clean boots: 12/12 required modules loaded with every declared dependency, **including the boots that emitted 386 `Unknown symbol` errors**. From a verified-empty baseline, `modprobe ath10k_pci` alone loads the whole three-module chain (rc 0, no stderr). Control: `modprobe <nonexistent>` → rc 1 "module not found", so the exit status *is* informative | `debugfs` read of a guest-written evidence disk; 5-boot clean reproduction; deliberate baseline removal then reload | **None.** See `docs/module-loader-investigation.md` | The residual, still-open item is the *intermittent* error storm (0 or 386 lines across identical boots, most consistent with a race between rc.boot's loop and kernel autoloading). Not confirmed, and it does not affect the end state |
| **Unresolved-symbol error noise** | P2 | **OPEN — not a functional defect** | Emitted in 2 of 9 boots, ~386 lines, always self-healing. A healthy boot looks catastrophically broken, which is what sent this project chasing a phantom P0 | Same evidence as above | Mechanism unconfirmed; needs loader-internal instrumentation | Fix for diagnosability only |
| **Module-validation truthfulness** | **P0 (RESOLVED)** | **RESOLVED** | The retired marker printed `CLAY-MOD-OK` for modules whose *first* load attempt was rejected, which read as "12 OK lines on a boot with 386 module load failures". That framing was itself wrong: the modules did load, so the marker was not lying about its contract — but its documented rationale was false, asserting a busybox behaviour the control disproved | `docs/module-loader-investigation.md`; falsifiability exercised against the real rc.boot block: real tree `ok=12`, bad kver `unknown=12`, unloaded dep `FAIL`, missing `.ko` `NOFILE` | — | Replacement validation passes on every clean boot; see the investigation for the contract and for why the error count is deliberately excluded from the verdict |
| **Boot-marker durability** | P1 | **FIXED — verified 5/5** | Marker observed as `CLAY-SESSION-R[ 11.698604] ath10k_pci: Unknown symbol …` / `EADY (sway IPC s…` — never contiguous on the wire | Single boot, kernel printk interleaving userspace on the same tty | Root cause: kernel console spam interleaves **by the byte**; de-interleaving is impossible because it happens mid-token | `rc.boot` and `clay-session-run` append every marker to `/var/log/clay-boot.log`; the harness reads it from the installed disk with `debugfs`. 31 lines read from disk on all 5 cycles |

## 3. NOT VALIDATED — no evidence either way

| Subsystem | P | STATUS | EVIDENCE | TEST METHOD | BLOCKER | NEXT TEST |
|---|---|---|---|---|---|---|
| **iwlwifi firmware completeness** | **P0** | **FAIL — found by static analysis** | 4 of 17 iwlwifi families have no blob the kernel requests. Lab device `8086:088e`/`8086:4060` maps to `iwl6035_2agn_cfg` → driver requests `iwlwifi-6000-6.ucode`, CLAY ships `6000-4`. Root causes: curation regex `iwlwifi-(\d+)-(\d+)\.ucode$` drops 172 of 190 upstream files; and the pinned firmware revision postdates the kernel's legacy name. `CLAY-FW-NONE-MISSING` cannot detect this — no radio means no request | `docs/hardware-validation-lab-report.md` §2: kernel-source firmware constants vs shipped blobs; upstream listing at the pinned tag | **Wi-Fi unusable on affected devices**, incl. the lab's. Not repairable without a firmware repin or kernel bump | Build gate comparing kernel-requested vs provided filenames |
| System bus persistence | P1 | **PASS (new evidence)** | 24/24 `GetId` round-trips over 6 minutes on an installed disk; socket present throughout | 15 s sampling for 6 min, presence and a real reply recorded separately | — | Extend B1 regression to sample the bus after boot, not only assert the marker |
| Wi-Fi radio association | P0 | **UNTESTABLE IN QEMU** | `CLAY-WIFI-NONE: no wireless interface present` — correct and expected; QEMU exposes no radio | Marker only | **No radio exists in the VM.** This is a property of the test environment, not of CLAY | Phase 3 hardware plan. Nothing can be concluded about association until then |
| Bluetooth | P1 | **UNVERIFIED** | `btusb` present in module tree; no adapter in QEMU | Module load only — and `btusb` is one of the 8 that fails to load | Same module-ordering P0 | Hardware plan |
| GPU | P1 | **PARTIAL** | Session reaches `CLAY-SESSION-READY` via virtio-gpu | Marker only | virtio-gpu is not a real GPU; no DRM driver exercised | Hardware plan. Check `glxinfo`/`vulkaninfo` equivalents on real hardware |
| Audio | P1 | **UNVERIFIED** | No PipeWire/ALSA device enumeration observed; `rc.boot` notes PipeWire needs udev enumeration | Marker only | No audio device in QEMU; PipeWire is not in the package set | Hardware plan |
| USB | P1 | **UNVERIFIED** | `e1000`, `ehci`, `uhci`, `xhci` built in; no USB device tested | Module presence only | No USB device passed through | Hardware plan |
| Storage | P1 | **PARTIAL** | Install to virtio-blk works; `e2fsck rc=0`; 200 MB write with fsync = 2 s; 500 small files < 1 s | Benchmarks on the same disk | Only virtio-blk + ext4 exercised. No NVMe, no SATA, no SD | Hardware plan |
| Suspend/resume | P2 | **UNTESTED** | `CONFIG_ACPI_SLEEP=y`, `CONFIG_HIBERNATE` present in config | Config inspection only | Never exercised | Hardware plan |
| Power management | P2 | **UNTESTED** | `cpufreq`, `acpi_cpufreq` built in | Config inspection only | Never exercised | Hardware plan |

## 4. MISSING — required by the brief, absent from the product

These are recorded as findings. **None is authorised for implementation by this document.**

| Subsystem | P | STATUS | EVIDENCE | BLOCKER | NEXT TEST |
|---|---|---|---|---|---|
| Self-hosted toolchain | P0 | **PRESENT, NOT RE-VERIFIED** | `binutils`, `gcc` (2 passes), `glibc`, `meson`, `ninja`, `cmake` built from source by `scripts/`; `verify-hello.sh` exists | Not re-run this session; `verify-all.sh` not executed | Run `scripts/verify-all.sh` and record output |
| Init / userspace | P0 | **PASS (thin evidence)** | `clay-init` reaches PID 1, spawns agetty on ttyS0, runs `rc.boot`, respawns on failure | Markers | — | — |
| Privilege management | P1 | **MISSING** | No `sudo`, no `doas`, no `su` with a tested policy anywhere in `inst-stage` | **An ordinary user has no path to root.** This is a desktop usability blocker, not a nicety | Decide the mechanism; do not import `sudo` casually |
| Display manager | P2 | **ABSENT BY DESIGN** | No `lightdm`/`gdm`/`sddm`; `clay-session-run` starts sway directly | None for the stated MVP | — |
| Browser | P3 | **ABSENT** | None in the package set | None for the stated MVP | — |
| Package management | P1 | **PRESENT, NOT RE-VERIFIED** | `clay-pkg` (552 lines, shell): `install remove upgrade list info verify search rollback`; 24 signature-related lines | Not exercised end-to-end on the installed disk | Install/remove/rollback on the installed root, incl. signature failure path |
| Package updates | P2 | **UNVERIFIED** | `clay-repo-server` present; `clay-pkg upgrade` exists | No update has been performed | Test against a local repo |
| Recovery | P1 | **MISSING** | No rescue/live media path; ISO boot is blocked (`EFI_NOT_FOUND`, no legacy BIOS path) | **A user who breaks the boot cannot recover without another machine** | Decide the recovery story before claiming desktop usability |
| Logging | P2 | **PARTIAL** | `/var/log/clay-boot.log` now written by `rc.boot`; `systemd-journal` is a *host* service, not in CLAY | No persistent system log across boots | Decide log retention and on-disk format |
| Time synchronisation | P2 | **PASS** | `CLAY-CHRONY-OK` | chronyd starts | — |
| ISO / live media | P2 | **BLOCKED** | `mkiso.sh` exists; El Torito `EFI_NOT_FOUND`; no legacy BIOS boot | Not on the MVP critical path | Fix only if live media is promoted to P1 |
| Reproducibility | P1 | **PARTIAL** | Pinned versions in `docs/versions.md`; salts documented so hashes rerun bit-identically | No second independent build compared byte-for-byte | Build twice into separate trees and diff |
| Supply-chain integrity | P0 | **PARTIAL — see Phase 4** | 144/144 packages have `.sig`; sources checksum-verified (13 verification sites in `fetch-sources.sh`) | **`clay-install` contains no signature verification.** Packages are signed and never checked | Phase 4 audit report |
| Hardware compatibility | P0 | **UNTESTED** | — | See Phase 3 | Hardware lab |

## 5. Notable hygiene findings (not blockers)

- `rehearsal-v0.1.0/` is a **43 GB stale tree** (31 packages, dated ~Sept 23) against a current
  144-package build. Untracked in git. Not touched — it may be intentional, but it is 43 GB of
  confusion and should be archived or deleted deliberately.
- `INSTALL_START` logs `root=` **empty**, because it is emitted before `mount_root` is known.
  Cosmetic, but it makes the one line an operator reads first slightly misleading.
