# CLAY Release Readiness Matrix

Status: **Defect remediation phase. Five defects remediated, three deliberately bounded; the
release picture below reflects that, and every row states what was measured.**
Generated: 2026-10-05 · remediation section added 2026-10-06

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

What genuinely remains unmet. Items 2 and 3 are the pre-remediation state and are marked
accordingly — the audit that produced this list is preserved, and §1a records what changed.

1. **No physical radio has ever been validated.** Module *loading* is proven; *association*,
   firmware matching and driver behaviour against real silicon are UNKNOWN and cannot be
   resolved without hardware. **Still true, and still the top blocker.**
2. **Package signatures are generated and never verified.** `clay-install` performs no
   signature check, so the supply chain is unauthenticated while appearing verified.
   **REMEDIATED** — see §1a. Verified against 8 negative controls; the old GPG format was
   itself unverifiable on CLAY (no `gpg`/`gpgv`/`sqv` on the installed root).
3. **No privilege path for an ordinary user** (no PAM, no sudo/doas) and **no recovery path**.
   The absence of an escalation path is the intended single-administrator model, not a defect —
   see [`privilege-model.md`](privilege-model.md). **The recovery path is still missing** and
   remains a desktop-usability blocker.
   **The published credential is REMEDIATED** — see §1a.
4. **No reproducible-build check and no SBOM.** Still true.
5. **NEW — the image has not been rebuilt since the remediation.** The curation fix, the
   `IWLMVM` fix and the signature scheme all require a rebuild that has not run. Until it does,
   the shipped artifacts do not contain the fixes. See §1a, "What is NOT claimed".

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

## 1a. Defect remediation phase — the current picture

Recorded here because a reader arriving at §2 and §4 would otherwise find a matrix whose
findings have been remediated, with no sign that anything changed. The remediation section is
placed before the historical tables for that reason; the historical rows are left as they were,
because a retracted or superseded finding is evidence and this project's own principles say so
(§10.1: record retractions, do not delete them).

| # | Defect | Was | Now | Evidence |
|---|---|---|---|---|
| A | iwlwifi firmware curation dropped 173 of 199 upstream blobs, silently | FAIL | **FIXED in the pipeline** | [`docs/firmware-inventory.tsv`](firmware-inventory.tsv) + `scripts/verify-firmware-curation.sh` (17 pass, 1 fail — see below) |
| **H** | **Installer image has no way in; documented install procedure impossible** | **FAIL — NEW, blocks B1** | — | Both accounts ship locked (`root:!`, `clay:!`); `rc.boot` has no first-boot credential setup; `clay-install` is a plain `set -eu` script, not setuid, and nothing auto-invokes it, so it needs a root shell that cannot be obtained. `docs/union-linux-handbook.md` still documents `Password: clay`, which cannot work. See [`docs/installer-auth-architecture.md`](installer-auth-architecture.md) |
| B | Firmware/kernel version skew for the lab device | FAIL | **RESOLVED — it was not skew** | The driver requests `iwlwifi-6000g2b-6.ucode` (`IWL_DEVICE_6035` → `IWL6030_FW_PRE`), which upstream carries. Status EXACT. The earlier "legacy name `iwlwifi-6000-6.ucode`" chain is not reproducible from source. `scripts/firmware-device-trace.sh` (21 pass) |
| C | iwlwifi PCI id table empty; 0 aliases | FAIL | **FIXED — rebuilt and verified in the image** | `CONFIG_IWL_MVM` → `IWLMVM` misspelling. The release candidate was rebuilt clean and the **image itself** now carries **291** `pci:v00008086d` aliases, `iwlmvm.ko` (was absent), and `modules.dep` = `iwlmvm.ko: …/iwlwifi.ko`; the image `.ko` is byte-identical to the build tree. `8086:088e` remains uncovered (`CONFIG_IWLDVM` unset — a deliberate, asserted product decision). Verified in [`docs/release-candidate-verification.md`](release-candidate-verification.md) §4 |
| D | No package signature verification at install | FAIL | **FIXED** | `scripts/verify-package-signatures.sh`, 35 pass, 8 controls |
| E | Published plaintext credential on both accounts | FAIL | **FIXED for the credential; daemon reduction PENDING** | `docs/privilege-model.md`, `scripts/verify-privilege-model.sh` (22 pass) |
| F | Intermittent unresolved-symbol storm | OPEN | **SET determined; round-count variable still UNKNOWN** | `docs/diagnostic-error-storm.md` §5a, `scripts/diagnostic-storm-analysis.sh` |
| G | Full regression after the above | **NOT RUN** | — | See §1b |

### What is NOT claimed

Three things in the table above are less finished than "FIXED" suggests, and stating them here
is the point of this section:

- **A.** The curation logic and its gate are correct and tested. The **image still carries the old
  payload** — 15 of the required blobs present, 22 absent. The firmware package must be rebuilt.
- **C.** Superseded by the release-gate measurement, and the correction matters. The build script
  requests `IWLMVM`; re-verified against the **current tree** it produces **291** Intel aliases and a
  292-entry table, so the source-level fix is real and already present. What is missing is the
  *artifact*: the `kernel-modules` package and the image still carry the Oct 3 module with 0 aliases,
  and `iwlmvm.ko` — which the current tree does build — is absent from both, so no Intel device can
  work. Separately, `CONFIG_IWLDVM` is still unset, so the lab device `8086:088e` remains uncovered
  at any build state. Measured in [`docs/release-gate-v0.1.0.md`](release-gate-v0.1.0.md) §3–§4.
- **B.** The lab device's firmware is satisfiable. **24 other families are not** — `bz-a0-*`,
  `sc-a0-*`, `ma-a0-*`, `br-a0-*`, `dr-a0-*`, `gl-b0-fm-b0` have no blob under the name this
  kernel requests, because the firmware tree renamed them after 6.12.110 was cut. Those devices
  do not work and the limitation is recorded per family in the inventory. Resolving it needs a
  firmware repin or a kernel bump; neither is authorised by evidence yet.

### §1b. Regression status after remediation

| Gate | Result |
|---|---|
| `scripts/verify-firmware-curation.sh` | **17 pass, 1 FAIL** — the FAIL is C5, the staged image lacking the new blobs. Real product state, not a test artefact |
| `scripts/verify-firmware-device-trace.sh` | **21 pass, 0 fail** |
| `scripts/verify-pci-aliases.sh` | Re-run at the release gate against two trees: **shipped package → 33 pass, 3 FAIL, 2 skip** (0 aliases, vacuous-census guard fires); **current build tree → 33 pass, 2 FAIL, 2 skip** (291 aliases). The 2 remaining FAILs are traced in [`docs/release-gate-v0.1.0.md`](release-gate-v0.1.0.md) §6: one is a harness artifact (`drv.o` lacks `MODULE_LICENSE`, so standalone `modpost` aborts), one is a real gap (no cfg-object build gate). Earlier rows saying "29 pass, 4 FAIL" predate this measurement |
| `scripts/verify-package-signatures.sh` | **EXIT 0** — re-verified at the release gate; 7 rejection controls hold, and a correctly-signed repack is ACCEPTED, so the rejections are the signature rather than the repack |
| `scripts/verify-privilege-model.sh` | **EXIT 0** — re-verified; plaintext absent from `/etc/shadow` and the install log; the no-password path leaves the account LOCKED (rc=9) |
| `scripts/check-docs.py` | **PASS** — 40 files, links checked; 0 documents restating rules |
| `scripts/diagnostic-storm-analysis.sh` | analysis only; 8-of-8 prediction with the defect caveat |
| Full install + boot (5-cycle B1) | **NOT RUN** |
| Standalone boot, module contract, system bus | **NOT RE-RUN** |
| Live service privilege uids | **NOT RUN** — `--live` requires a booted CLAY |
| Physical hardware, any stage | **NOT TESTED** — see [`hardware-validation-lab-report.md`](hardware-validation-lab-report.md) §6 |

A PASS is not claimed for anything not re-run. The four FAILs above are the honest state, and
they are the argument for doing the rebuild next.

## 2. Confirmed FAIL — real defects with evidence

| Subsystem | P | STATUS | EVIDENCE | TEST METHOD | BLOCKER | NEXT TEST |
|---|---|---|---|---|---|---|
| **Kernel module loading** | **P0 (retracted)** | **NO DEFECT — premise refuted** | 9 clean boots: 12/12 required modules loaded with every declared dependency, **including the boots that emitted 386 `Unknown symbol` errors**. From a verified-empty baseline, `modprobe ath10k_pci` alone loads the whole three-module chain (rc 0, no stderr). Control: `modprobe <nonexistent>` → rc 1 "module not found", so the exit status *is* informative | `debugfs` read of a guest-written evidence disk; 5-boot clean reproduction; deliberate baseline removal then reload | **None.** See `docs/module-loader-investigation.md` | The residual is the *intermittent* error storm. **Note:** the earlier suggestion that it is a race with kernel autoloading is **withdrawn** — the kernel autoloaded nothing and the bursts are sequential. Its noisy *set* is now determined; its round-count variable is UNKNOWN. See §1a and `docs/diagnostic-error-storm.md` §5a. |
| **iwlwifi PCI alias / automatic binding** | **P0** | **FAIL in the shipped artifact; FIXED in the tree** | Measured in `clay.img` itself: `modules.alias` has 134 lines, `ath10k_pci`=9 / `ath11k_pci`=3 / `mt7921e`=6 (controls), **`iwlwifi`=0, Intel `v00008086d`=0**; `iwlwifi.ko` has the table symbol but no `alias=` lines; `iwlmvm.ko` absent, so `modules.dep` shows no dependency and no Intel device can probe. Rebuilt metadata from the **current** tree: **291** Intel aliases, `modules.dep` = `iwlmvm.ko: …/iwlwifi.ko`, matching vermagic. The shipped `.ko` is dated Oct 3 and **predates** fixes `dbf0366`/`e4e4194` (Oct 6) — a stale artifact, not a source defect. `CONFIG_IWLDVM` remains unset, so the lab device `8086:088e` is uncovered at any build state (`cfg/6000.o` ABSENT vs `cfg/7000.o` PRESENT) | `scripts/verify-pci-aliases.sh` run against **both** trees; modinfo/readelf/depmod inspection of the real `.ko`; `debugfs` read of the image's own `modules.alias`. Negative control on a **copy** with the aliases stripped: census correctly FAILs while the three positive controls still pass | **`rtw88_pci` and `rtw89_pci` are NOT defects** — no id table by design; the per-chip modules carry the aliases | **REBUILD MODULES → `modules_install` → repack `kernel-modules` → `mkunion`.** That alone should deliver the 291 modern aliases and `iwlmvm.ko`. Then decide `CONFIG_IWLDVM` for the 153 legacy IDs (spec in [`docs/pci-alias-contract-trace.md`](pci-alias-contract-trace.md)). Both need root; `modroot` currently holds 0 `.ko` |
| **Unresolved-symbol error noise** | P2 | **OPEN — narrowed, not a functional defect** | Emitted in 2 of 9 boots, ~386 lines, always self-healing. A healthy boot looks catastrophically broken, which is what sent this project chasing a phantom P0. **Narrowed since:** the SET of modules capable of emitting it is determined — 8 of 12, predictable from `modules.dep` and the loop order alone (`scripts/diagnostic-storm-analysis.sh`). The **round-count variable remains UNKNOWN** | Same evidence as above, plus the static analysis in [`diagnostic-error-storm.md`](diagnostic-error-storm.md) §5a | The round count; a deterministic resolution order cannot produce both 80 and 0 lines from an identical baseline | A topological walk of `modules.dep` would remove the noise — **not done**, because suppressing an unexplained variable treats a measurement rather than a cause |
| **Module-validation truthfulness** | **P0 (RESOLVED)** | **RESOLVED** | The retired marker printed `CLAY-MOD-OK` for modules whose *first* load attempt was rejected, which read as "12 OK lines on a boot with 386 module load failures". That framing was itself wrong: the modules did load, so the marker was not lying about its contract — but its documented rationale was false, asserting a busybox behaviour the control disproved | `docs/module-loader-investigation.md`; falsifiability exercised against the real rc.boot block: real tree `ok=12`, bad kver `unknown=12`, unloaded dep `FAIL`, missing `.ko` `NOFILE` | — | Replacement validation passes on every clean boot; see the investigation for the contract and for why the error count is deliberately excluded from the verdict |
| **Boot-marker durability** | P1 | **FIXED — verified 5/5** | Marker observed as `CLAY-SESSION-R[ 11.698604] ath10k_pci: Unknown symbol …` / `EADY (sway IPC s…` — never contiguous on the wire | Single boot, kernel printk interleaving userspace on the same tty | Root cause: kernel console spam interleaves **by the byte**; de-interleaving is impossible because it happens mid-token | `rc.boot` and `clay-session-run` append every marker to `/var/log/clay-boot.log`; the harness reads it from the installed disk with `debugfs`. 31 lines read from disk on all 5 cycles |

## 3. NOT VALIDATED — no evidence either way

| Subsystem | P | STATUS | EVIDENCE | TEST METHOD | BLOCKER | NEXT TEST |
|---|---|---|---|---|---|---|
| **iwlwifi firmware completeness** | **P0** | **SUPERSEDED — see §1a** | The finding as recorded was: 4 of 17 families have no blob the kernel requests; the lab device `8086:088e` maps to `iwl6035_2agn_cfg` → requests `iwlwifi-6000-6.ucode` while CLAY ships `6000-4`; root causes the curation regex and firmware/kernel name skew. **Two halves of this are now corrected.** The curation defect is real and fixed. The skew claim for the lab device is **not reproducible**: `iwl6035_2agn_cfg` names `IWL_DEVICE_6035`, whose `.fw_name_pre` is `IWL6030_FW_PRE` = `iwlwifi-6000g2b` with api_max 6, so the request is `iwlwifi-6000g2b-6.ucode` — which upstream carries and which is now selected. Status EXACT. The 24 genuinely divergent families are recorded in [`firmware-inventory.tsv`](firmware-inventory.tsv) | `scripts/firmware-device-trace.sh` walks every hop from the pinned source; `scripts/firmware-curation.py` derives the family list from the kernel's own `MODULE_FIRMWARE` declarations | Lab device now satisfiable; 24 newest-generation families (`bz-a0-*`, `sc-a0-*`, `ma-a0-*`, `br-a0-*`, `dr-a0-*`, `gl-b0-fm-b0`) still unsatisfiable — the firmware tree renamed them after 6.12.110. Needs a repin or a kernel bump | **Rebuild the firmware package and the image**, then re-run `verify-firmware-curation.sh` C5 |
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
| Display manager | P2 | **ABSENT BY DESIGN** | No `lightdm`/`gdm`/`sddm`; `clay-session-run` starts sway directly | None for the stated MVP | — |
| Browser | P3 | **ABSENT** | None in the package set | None for the stated MVP | — |
| Package management | P1 | **PRESENT, NOT RE-VERIFIED** | `clay-pkg` now verifies with the same Ed25519 scheme against the same trust anchor as `clay-install` (it previously used a gpg keyring that does not exist on CLAY). `verify-installed` re-derives every manifest hash and states that no detached signature can be re-verified there, because packages are not retained | Not exercised end-to-end on the installed disk in this phase | Install/remove/rollback on the installed root, incl. the signature failure path |
| Package updates | P2 | **UNVERIFIED** | `clay-repo-server` present; `clay-pkg upgrade` exists | No update has been performed | Test against a local repo |
| Recovery | P1 | **MISSING** | No rescue/live media path; ISO boot is blocked (`EFI_NOT_FOUND`, no legacy BIOS path) | **A user who breaks the boot cannot recover without another machine** | Decide the recovery story before claiming desktop usability |
| Logging | P2 | **PARTIAL** | `/var/log/clay-boot.log` now written by `rc.boot`; `systemd-journal` is a *host* service, not in CLAY | No persistent system log across boots | Decide log retention and on-disk format |
| Time synchronisation | P2 | **PASS** | `CLAY-CHRONY-OK` | chronyd starts | — |
| ISO / live media | P2 | **BLOCKED** | `mkiso.sh` exists; El Torito `EFI_NOT_FOUND`; no legacy BIOS boot | Not on the MVP critical path | Fix only if live media is promoted to P1 |
| Reproducibility | P1 | **PARTIAL** | Pinned versions in `docs/versions.md`; salts documented so hashes rerun bit-identically | No second independent build compared byte-for-byte | Build twice into separate trees and diff |
| Supply-chain integrity | P0 | **REMEDIATED — see §1a** | 144/144 packages re-signed with the Ed25519 scheme; `clay-install` verifies every package before extraction and again at extraction, against a trusted keyring deployed from the running system rather than from the medium. Verified: modified payload, modified manifest, garbage signature, missing signature, empty signature, untrusted-but-valid signer, truncated signature, substituted signature — all rejected; a trusted signature accepted | `scripts/verify-package-signatures.sh`, 35 pass / 0 fail, driving the installer's own `verify_package()` extracted with `sed`. End-to-end: a tampered package is REJECTED, extraction refused (rc 1), payload absent from the target | — | **Not yet exercised in a full QEMU install.** No release-key ceremony or rotation policy exists — this is a development key |
| Privilege management | P1 | **MODEL DEFINED — see §1a** | Intended model: single administrator, no escalation path by design, unprivileged graphical session (already uid 1000), dedicated service users where the service supports it. **Both accounts now LOCKED** in the release configuration; `clay-install` sets the credential on the installed root and refuses without one. Daemons `chronyd` and `iwd` are evaluated as not needing uid 0 and are **NOT yet dropped** | `scripts/verify-privilege-model.sh`, 22 pass / 0 fail / 7 skip. The credential step is the shipped code block, extracted with `sed` | **No PAM**, so no session limits and no lockout — an architectural gap, not a missing package. **No recovery path** | Boot a CLAY and re-run with `--live` to read `/proc/<pid>/status` for the five services; then decide whether to drop `chronyd`/`iwd` privileges |
| Hardware compatibility | P0 | **UNTESTED** | — | See Phase 3 | Hardware lab |

## 5. Notable hygiene findings (not blockers)

- `rehearsal-v0.1.0/` is a **43 GB stale tree** (31 packages, dated ~Sept 23) against a current
  144-package build. Untracked in git. Not touched — it may be intentional, but it is 43 GB of
  confusion and should be archived or deleted deliberately.
- `INSTALL_START` logs `root=` **empty**, because it is emitted before `mount_root` is known.
  Cosmetic, but it makes the one line an operator reads first slightly misleading.
