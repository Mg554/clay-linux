# Defect Remediation — Final Report

**Status: five defects remediated and gated; three bounded with stated limits; full
regression NOT re-run. Nothing here is claimed beyond what was measured.**

Governing rules: [`testing-principles.md`](testing-principles.md). This report does not restate
them. Its job is to say what was measured, what changed, and what remains unknown.

---

## A. Defect matrix

| # | Defect | Baseline (measured) | Fix | Test | Result |
|---|---|---|---|---|---|
| **A** | iwlwifi curation dropped 173 of 199 upstream blobs silently | `199 upstream files -> 26 kept`, exit 0; 172 of 190 `.ucode` matched by no rule | `scripts/firmware-curation.py` derives the family list from the kernel's own `MODULE_FIRMWARE()` declarations, selects newest-per-family, refuses any unclassifiable file; `docs/firmware-inventory.tsv` is the reviewed per-family contract, re-derived and enforced on every build | `scripts/verify-firmware-curation.sh` | **17 pass / 1 FAIL** |
| **B** | Firmware/kernel version skew | Claimed: driver requests `iwlwifi-6000-6.ucode`, CLAY ships `6000-4` | **None needed — the claim was wrong.** The driver requests `iwlwifi-6000g2b-6.ucode`, which upstream carries. No repin, no kernel bump, no symlink | `scripts/firmware-device-trace.sh` | **21 pass / 0 fail** |
| **C** | `iwlwifi.ko`, `rtw88_pci.ko`, `rtw89_pci.ko` carry zero PCI aliases | `modinfo` alias count 0; positive control `ath10k_pci`=9, `ath11k_pci`=3, `mt7921e`=6 | `--module IWL_MVM` → `--module IWLMVM` (the symbol did not exist); build now asserts object count, device-table size, and a minimum alias count. `rtw88_pci`/`rtw89_pci` are **correct by design** — exemption asserted, not assumed | `scripts/verify-pci-aliases.sh` | **29 pass / 4 FAIL** |
| **D** | No package signature verification at install | Tampered payload installed; `INSTALL COMPLETE.`; exit 0; **0 signatures on the medium** | Ed25519 signature scheme; `clay-install` verifies before extraction *and* at extraction, fail-closed, against a trusted keyring deployed from the running system; `pkg-closure.sh` and `mkpkg.sh` now fail rather than skip | `scripts/verify-package-signatures.sh` | **35 pass / 0 fail** |
| **E** | Published plaintext credential; all daemons uid 0 | Both accounts seeded with hashes of `clay`; plaintext and the exact `openssl` invocation published in `docs/versions.md` | Both accounts **locked** (`!`); `clay-install` sets the credential on the installed root and refuses without a decision; fresh random salt per install. Daemons evaluated per-daemon, **not** changed | `scripts/verify-privilege-model.sh` | **22 pass / 0 fail / 7 skip** |
| **F** | Intermittent unresolved-symbol storm | 0 ↔ 386 lines; 12/12 modules loaded on every boot | **None — deliberately.** The noisy *set* is now determined; the round-count variable stays UNKNOWN | `scripts/diagnostic-storm-analysis.sh` | 8-of-8 prediction, **with a defect caveat** |
| **G** | Full regression | 5/5 clean cycles (pre-remediation) | — | — | **NOT RUN** |

## B. Security matrix

| Control | Before | After | Evidence |
|---|---|---|---|
| Package signature verification | none on the install path; 0 `.sig` on the medium | every package verified pre-flight and at extraction; any `REJECTED`/`UNKNOWN` is a hard stop | 8 controls, all observed; `verify-package-signatures.sh` 35/0 |
| Signature scheme | GPG RSA-4096 — unverifiable on CLAY (`gpg`/`gpgv`/`sqv` all absent) | Ed25519 via `openssl pkeyutl`; openssl already in the package set, **no new dependency** | `versions.md`, `security-remediation-design.md` §1 |
| Trust anchor | none | `/usr/lib/clay/trusted-keys/*.pub`, deployed from the **running system**, never from the medium; a directory, so rotation needs no mechanism | `clay-install`, `mkunion.sh`; the trust-path argument is in the commit body |
| Build-time enforcement | `pkg-closure.sh` printed "no signing key; skipping" and **exited 0**; `mkpkg.sh` touched an empty `.sig` | both now **fail** without a key; `mkpkg.sh` verifies each signature it writes | `verify-package-signatures.sh`, final three sections |
| Second install path | `clay-pkg` verified via a gpg keyring that does not exist — unreachable code on every CLAY | same scheme, same trust anchor as `clay-install` | `src/clay-pkg/clay-pkg.sh` |
| `verify-installed` truthfulness | claimed to verify signatures; checked 3 files existed; reported "OK (state intact)" for a tampered system | re-derives every manifest hash; states that no detached signature can be re-verified there | same file, §5 |
| Console credential | `clay` on both accounts, published with its hash command | **locked**; `clay-install` refuses without an explicit credential decision, before touching any device | `verify-privilege-model.sh` 22/0 |
| Salt policy | fixed salts (`CLAYSALT`, `CLAYUSR1`), chosen for reproducibility | fresh random salt per install — the credential is deliberately **not** reproducible | `init-etc.sh`, `clay-install` |
| Empty-password handling | not considered | explicitly refused; an empty hash field means "no password required" and is an auth bypass | `clay-install`, asserted by the test |
| `udevd` privilege | uid 0 | uid 0 — **evaluated and justified**, it creates device nodes | `privilege-model.md` §4 |
| `dhcpcd` privilege | uid 0 | uid 0 — needs `CAP_NET_ADMIN`/`CAP_NET_RAW` | same |
| `chronyd` privilege | uid 0 | uid 0 — **does not need it**; mechanism known (`-u`), **not applied** | same, §5 |
| `iwd` privilege | uid 0 | uid 0 — **does not need it**; **not applied** | same |
| `sway` privilege | uid 1000 | uid 1000 — **untouched** | same |
| File capabilities | 0 binaries | unchanged | not in scope |
| Kernel module signing | off | unchanged — deferred until the package path is trusted end to end | `security-remediation-design.md` §3.2 |

## C. Regression results

| Gate | Result |
|---|---|
| Installer (5-cycle B1) | **NOT RUN** |
| Module validation | **NOT RE-RUN** — no boot |
| System bus contract | **NOT RE-RUN** — no boot |
| Boot, filesystem, network | **NOT RE-RUN** — no boot |
| Firmware curation | 17 pass, **1 FAIL** (C5: staged image lacks 22 required blobs) |
| Firmware device trace | 21 pass, 0 fail |
| PCI aliases | 29 pass, **4 FAIL** (all four: the kernel was not rebuilt) |
| Package verification | 35 pass, 0 fail |
| Privilege model | 22 pass, 0 fail, 7 skip |
| Diagnostic storm analysis | runs; 8-of-8 with the defect caveat |
| Documentation graph | **PASS** — 38 files, 82 links, 0 documents restating rules |
| Physical hardware | **NOT TESTED** — see §H |

## D. Remaining UNKNOWNs

1. **The diagnostic storm's round-count variable.** `modprobe ath10k_pci` from an identical
   verified-empty baseline gives 80 error lines on one run and 0 on the next. A deterministic
   resolution order cannot do both. **No mechanism is proposed.** The withdrawn
   "race with kernel autoloading" hypothesis is **not** reinstated.
2. **Whether any hardware binds.** Nothing here loads a driver on a radio.
3. **Whether the firmware fixes reach real devices.** Satisfiability is established statically;
   association, scanning and traffic are not.
4. **Whether `chronyd`/`iwd` actually run unprivileged on a CLAY kernel.** Mechanism known,
   unmeasured.
5. **Whether the signature gate holds through a full install.** The gate function and the
   refusal path are tested directly; a QEMU install against a signed medium was not run.
6. **The 24 divergent firmware families.** Not a mystery — a measured limitation. Those
   devices do not work and no blob exists under the name this kernel requests.

## E. Remaining blockers, by kind

**CLAY defects, still open**

- The image has not been rebuilt, so the shipped artifacts lack three of the five fixes.
  This is the next action, and the four `verify-pci-aliases.sh` FAILs are the evidence for it.
- 24 iwlwifi families unsatisfiable at this pin pair. Needs a firmware repin or a kernel bump;
  neither is authorised by evidence yet.
- `chronyd`/`iwd` still run as uid 0.
- No PAM, so no session limits and no lockout. Architectural gap, not a missing package.
- No recovery path.
- Dead setuid surface (`newuidmap`/`newgidmap`) still present.
- `clay-pkg verify-installed` cannot re-verify signatures — packages are not retained.

**Environmental blockers**

- The lab's `wlo1` is the host's only uplink and `enp0s25` has no carrier. Physical
  validation is blocked until an independent uplink exists or a second machine is available.
  Not attempted; it would require the host owner's authorisation.
- The host has 3.7 GB RAM with ~700 MB free. A 5-cycle install+boot regression is not
  reliably runnable here.

**Hardware not tested** — all eleven stages, §H.

## F. Files changed

```
scripts/firmware-curation.py               NEW   selection + kernel/firmware inventory
scripts/fetch-firmware.sh                  MOD   curation, inventory gate, pin note
sources/linux-firmware-20260916-subset.tar.xz  MOD  regenerated: 67,687,172 -> 72,868,656 bytes
scripts/verify-firmware-curation.sh        NEW   C1–C5 with negative arms
scripts/firmware-device-trace.sh           NEW   PCI id -> cfg -> family -> blob, per hop
scripts/verify-firmware-device-trace.sh    NEW   21 checks
docs/firmware-inventory.tsv                NEW   61 families: EXACT / FALLBACK / DIVERGENT
docs/versions.md                           MOD   firmware pin; credential; signing scheme
scripts/chroot-build-kernel.sh             MOD   IWLMVM; object/table/alias gate
scripts/verify-pci-aliases.sh               NEW   loss localisation + installed-tree census
scripts/generate-signing-key.sh            MOD   Ed25519 + trusted keyring deployment
scripts/mkpkg.sh                           MOD   sign + self-verify; refuse unsigned
scripts/pkg-closure.sh                      MOD   mandatory verification
scripts/verify-package-signatures.sh       NEW   8 negative controls + cross-checks
rootfs/usr/sbin/clay-install               MOD   verification gate; credential; keyring deploy
rootfs/usr/lib/clay/trusted-keys/*.pub    NEW   the trust anchor CLAY ships
rootfs/etc/shadow                          MOD   both accounts locked
scripts/init-etc.sh                        MOD   lock the seed; document why
scripts/mkunion.sh                         MOD   stage the trusted keyring; assert it exists
src/clay-pkg/clay-pkg.sh                   MOD   same scheme; honest verify-installed
scripts/verify-privilege-model.sh           NEW   credential + lock assertions
docs/privilege-model.md                    NEW   the model, the finding, per-daemon evaluation
scripts/diagnostic-storm-analysis.sh        NEW   the computable half of the storm question
docs/diagnostic-error-storm.md             MOD   §5a added; suppression explicitly declined
docs/release-readiness-matrix.md           MOD   §1a remediation state, §1b regression status
docs/walkthroughs.md                       MOD   superseded signing and credential claims
CONTRIBUTING.md                            MOD   document graph updated
```

## G. Commits

| Hash | Purpose |
|---|---|
| `7c7c535` | `fix(firmware):` stop the curation rule from discarding 173 of 199 blobs |
| `bca1bce` | `fix(firmware):` the lab device is EXACT, not version-skewed |
| `dbf0366` | `fix(modules):` IWLMVM was misspelled, so iwlwifi's PCI id table was empty |
| `d526b05` | `security(packages):` verify signatures before extraction, fail closed |
| `81da83e` | `security(auth):` no account ships with a published password |
| `cbdcf70` | `docs(storm):` the noisy SET is computable; the round-count variable stays UNKNOWN |
| `9e7cba9` | `docs(matrix):` record the remediation state, including what is NOT claimed |

## H. Physical validation status

**NOT TESTED. Zero of eleven stages executed. No hardware was touched.**

The lab topology is the blocker and it is environmental, not a CLAY defect:

```
wlo1      the host's only internet uplink
enp0s25   NO-CARRIER
tailscale all peers offline
```

Passing the radio through would remove the host's sole network path and disrupt services
belonging to other users of this shared machine. That requires the host owner's explicit
authorisation and was not attempted. Bluetooth is USB and does not carry the uplink, so it is
the one device that could plausibly be passed through — but a shared host's USB topology is
not this project's to reshape.

Unblocking needs one of: an independent uplink plus authorisation; a second machine with CLAY
installed natively (cleanest, changes nothing about any host's connectivity); or a USB Wi-Fi
adapter on a machine with independent connectivity.

The eleven-stage procedure is unchanged in
[`hardware-validation-procedure.md`](hardware-validation-procedure.md) and resumes unchanged
when an uplink exists.

**One thing this phase established that the hardware lab will want:** the lab device
`8086:088e` requests `iwlwifi-6000g2b-6.ucode`, and that blob is now selected by the corrected
curation. Whether it then loads on silicon is UNKNOWN, and this phase did not and could not
test it.

## I. Honest closing note

Three of the five fixes are in the source and not in the product. `verify-pci-aliases.sh`
reports 4 FAILs and `verify-firmware-curation.sh` reports 1, and those FAILs are the honest state
of the tree rather than defects in the fixes. **A PASS here would have meant either not looking
or looking at the wrong layer.**

The most useful thing found during this phase was not a defect at all: it was that four
independent test rigs each produced a *wrong answer* rather than an error — a `cp` that
clobbered a signature with the package, an `openssl` invocation that failed on a pipe and
rejected a genuine package, a `grep` that matched nothing and reported a fix as still present,
and a modpost invocation whose collision made a healthy tool look broken. Each would have been
read as a finding about CLAY. They are recorded in the commits because the next rig will
contain a version of one of them.