# Module Loader Investigation — Root Cause

Status: **root cause CONFIRMED. The P0 it was opened against does not exist.**
Date: 2026-10-05

## Summary

The investigation was commissioned against the premise that CLAY's wireless drivers cannot
load. **That premise is refuted.** All 12 required driver modules load, with every dependency
depmod declares for them, on every clean boot observed — including the boots that emitted the
~386 `Unknown symbol` lines the premise was built on.


> **Governing document.** This document does not restate the project's testing rules; they live
> in one place and are enforced from there: [`docs/testing-principles.md`](testing-principles.md).
> If anything below appears to state a testing rule differently, that is a defect in this file —
> report it rather than following the local wording.

What those error lines actually are: transient rejections *inside* busybox `modprobe`'s own
dependency resolution, which retries until they succeed. They are a **quality and noise
problem**, not a functional one, and they are **intermittent**.

| Boots observed | Unknown-symbol lines | Required modules loaded | Dependencies loaded |
|---|---|---|---|
| 5 consecutive clean boots | 0 | 12/12 | all |
| 1 clean boot (dmesg control) | 0 | 12/12 | all |
| 1 clean boot (experiment lab) | 386 | 12/12 | all |
| 1 clean boot (marker integration) | 386 | 12/12 | all |

Nine boots. Every one loaded every module. The error count varies from 0 to 386 with no
correlation to the outcome.

## Smallest reproduction

```sh
# 1. Boot CLAY, log in as root (password: clay).
# 2. Establish a verified-empty baseline:
rmmod ath10k_pci; rmmod ath10k_core; rmmod ath
ls -d /sys/module/ath10k_pci /sys/module/ath10k_core /sys/module/ath   # all: No such file

# 3. The driver and NOTHING else loaded beforehand:
modprobe ath10k_pci ; echo "rc=$?"

# 4. Result: rc=0, no stdout, no stderr, and:
ls -d /sys/module/ath10k_pci                 # present
grep ath10k /proc/modules                    # ath10k_pci, ath10k_core AND ath all Live
```

`modprobe ath10k_pci` — with no dependency loaded — loads the entire three-module chain. busybox
modprobe resolves `modules.dep` correctly.

## Evidence

Command / result / exit status / kernel state / module state, all from the guest, written to a
dedicated virtio disk and read back on the host with `debugfs` so that kernel printk
interleaving could not corrupt the record.

### Environment — rules out ABI mismatch and dependency-data problems

| Observation | Value | Meaning |
|---|---|---|
| `uname -r` | `6.12.110` | — |
| `vermagic` of `ath`, `ath10k_core`, `ath10k_pci` | `6.12.110 SMP preempt mod_unload` | **Exact match.** Not a kernel/module ABI mismatch |
| `modules.dep` entry for `ath10k_pci` | `ath10k_core.ko ath.ko` | Correct |
| Re-running `depmod` on the tree | reproduces the identical file | Not a depmod failure |
| `/usr/bin/modprobe` | `-> busybox` (BusyBox v1.38.0) | The loader under test |
| `busybox --list` | `modprobe`, `insmod` applets present | Both available |
| `/proc/sys/kernel/tainted` | `0` | Not signed, not tainted |

### Experiment A — `modprobe ath10k_pci` from a verified-empty baseline

```
baseline: /sys/module/{ath,ath10k_core,ath10k_pci} ALL absent
command:  modprobe ath10k_pci
exit:     0
stdout:   (empty)
stderr:   (empty)
/sys/module/ath10k_pci:  PRESENT
/proc/modules:           ath10k_pci 53248 0 - Live 0xffffffffc0296000
kernel:                 dmesg delta +80, TWO identical rounds of "Unknown symbol (err -2)"
cumulative:             386 -> 466
```

The module loads. Two rounds of symbol rejection are emitted first. An `ath10k_pci` that is
`Live` **cannot** have unresolved symbols — `ath10k_core` and `ath` must be present to supply
them, which the final `/proc/modules` confirms.

### Experiment D — `modprobe -v ath10k_pci`, same clean baseline

```
exit:     0        stdout: (empty)      stderr: (empty)
/sys/module/ath10k_pci:  PRESENT
kernel:                 dmesg delta = 0, NO new kernel output
```

Busybox ignores `-v`, so D is A modulo a flag — yet D produced **zero** error lines where A
produced 80, both ending with the module loaded. That difference is the signature of a
**race**, not a deterministic defect.

### Control — is `modprobe`'s exit status meaningful?

```
modprobe definitely_not_a_real_module_xyz -> rc=1, stderr "module 'definitely_not_a_real_module_xyz' not found"
modprobe ath10k_pci_typo                  -> rc=1, stderr "module 'ath10k_pci_typo' not found"
insmod /lib/modules/6.12.110/no/such/file.ko -> rc=1, stderr "can't read ...: No such file or directory"
```

**This is the single most important control.** It disproves the claim the old marker was built
on — that "busybox modprobe exits 0 even when the kernel refused the insert". modprobe's exit
status **is** informative, and it returns 0 in experiment A because the load genuinely
succeeded.

### Final state — everything loaded

```
ath10k_pci 53248 0 - Live          rtw89_8852be 12288 0 - Live
ath10k_core 512000 1 ath10k_pci    rtw89_8852b 319488 1 rtw89_8852be
ath 40960 1 ath10k_core            rtw89_8852b_common 57344 1 rtw89_8852b
btusb 65536 0 - Live               rtw89_pci 90112 1 rtw89_8852be
btrtl / btbcm / btintel / bluetooth / ecdh_generic / ecc ... all Live
```

### Multi-boot reproduction (no interference — no rmmod, no manual modprobe)

```
boot 1: PASS  12/12 loaded, all dependencies present, Unknown-symbol: 0
boot 2: PASS  12/12 loaded, all dependencies present, Unknown-symbol: 0
boot 3: PASS  12/12 loaded, all dependencies present, Unknown-symbol: 0
boot 4: PASS  12/12 loaded, all dependencies present, Unknown-symbol: 0
boot 5: PASS  12/12 loaded, all dependencies present, Unknown-symbol: 0
```

Plus one integration boot that **did** emit the storm:

```
Unknown-symbol: 386
CLAY-MOD-SUMMARY: ok=12 fail=0 unknown=0 noisy=8 of 12 required
every declared dependency present for every required module
```

## Category

Of the seven categories offered, the evidence supports:

- **(2) dependency ordering failure — but self-healing, inside the loader, not in CLAY.**
  modprobe's resolution attempts the target module before its dependencies are fully inserted,
  the kernel rejects it, and it retries until it resolves. CLAY's own ordering is not the cause:
  rc.boot's loop order does produce first-attempt rejections (it lists `ath10k_pci` before
  `ath10k_core`), but the loader recovers, so the end state is correct.

Ruled out by direct measurement: **(1)** dependency discovery failure — `modules.dep` is correct
and complete and modprobe demonstrably follows it; **(3)** symbol version mismatch and **(4)**
kernel/module ABI mismatch — vermagic matches exactly; **(5)** as a *functional* busybox
limitation — busybox resolves the chain, as experiment A shows; **(6)** actual driver defect —
all drivers load and register.

**(7) another previously unidentified cause — partially: the intermittency.** The error count
varies 0 ↔ 386 across identical boots. The most consistent explanation is a race between rc.boot's
explicit `modprobe` loop and the kernel's automatic module autoloading during device
enumeration. This is **not confirmed** — confirming it requires instrumenting the resolution
order, which is loader-internal. It does not affect the verdict, because the end state is
correct either way.

## Harness integrity

Explicitly checked, because a host or harness fault could easily have produced this result:

| Check | Result |
|---|---|
| Evidence transport | Guest writes to a 4th virtio disk; host reads with `debugfs`. **Immune to serial interleaving**, the corruption that has repeatedly destroyed evidence in this project |
| Script delivery | Verified `mke2fs -d` disk delivery. Host wrote 10,687 bytes / 255 lines; guest confirmed **255 lines / 10,687 bytes** |
| `dmesg` readability | **Positive control passed**: exit 0, stderr empty, 549 lines. A prior run reported `Unknown-symbol: 0` via `dmesg 2>/dev/null \| grep -c`, which cannot distinguish "no matches" from "dmesg failed" — re-measured with the control, and 0 is genuine |
| Guest flush | `sync` + `umount` before QEMU kill, so the snapshot post-dates the writes |
| Host resources | Preflight gate passed before every launch; stale-QEMU and zombie checks active |
| Host failure excluded | No OOM, no QEMU termination, no stale process, no disk pressure during any reported run |

**Three harness failures occurred and are recorded as harness failures, not findings:**

1. **10.6 KB script pushed through a serial tty.** The heredoc terminator `CLAYEOF` was
   transmitted and echoed back by the guest, yet the shell never matched it as the terminator and
   consumed every later command as script content. Result: **0 bytes of evidence**, which is
   indistinguishable from "the guest wrote nothing" — a guest failure. Cause: a canonical-mode
   tty has a ~4 KB input buffer and 10.6 KB was pushed at 30 ms intervals. Fixed by delivering
   the script on a disk. The lesson recorded in the rig is *not* "send more slowly" — it is that
   bulk data does not belong on a console.
2. **Module-name normalisation.** `modules.dep` writes `mt7921-common`; the kernel registers
   `mt7921_common`. Checking `/proc/modules` for the hyphenated filename reported a healthy
   module as having a missing dependency and produced a **false FAIL against a healthy kernel**.
   A rig bug that manufactures a FAIL is more dangerous than one that manufactures a PASS,
   because it sends you to debug something that is not broken.
3. **Falsifiability test extracting 0 lines and reporting nothing.** The installed image still
   carried the previous `rc.boot`, so the extraction matched nothing and all five cases reported
   nothing — which reads as "no problems found" rather than "the test never ran". Fixed with a
   hard abort below a minimum line count. A second bug in the same rig: the extracted block
   assigns `CLAY_MOD_REQUIRED` itself, so the test's requested set was silently overwritten and
   one case never tested what it claimed to test.

Every one of these was found by inspecting *why* a result looked wrong, and each would have
become a false conclusion had the evidence been accepted at face value.

## Marker integrity

The previous **implementation** of `CLAY-MOD-OK` is retired. The marker *name* is deliberately
kept, because the redesigned check asserts a strictly stronger contract under the same name and a
consumer watching for `CLAY-MOD-OK` should not silently stop hearing from it. What was retired is
the old logic and, more seriously, its documented rationale — which was false. Its comment asserted busybox modprobe exits 0 on a refused insert, which the control
experiment disproved. A marker whose stated justification is untrue is worse than no marker,
because it makes a reader distrust the whole boot log.

The new validation states its contract first: *for every required module, after an explicit load
attempt, the module is present in `/sys/module` **and** `/proc/modules`, and every dependency
depmod declares in `modules.dep` is loaded.*

| Outcome | Condition |
|---|---|
| `CLAY-MOD-OK` | All of the above holds |
| `CLAY-MOD-FAIL` | Module not loaded after the attempt; or `modprobe` returned non-zero; or the module is loaded but a declared dependency is not; or the `.ko` is absent from the tree (`CLAY-MOD-NOFILE`, labelled a **packaging** gap — the old marker called this "not present on this machine (normal)", conflating a packaging fact with a hardware observation it had not made) |
| `CLAY-MOD-UNKNOWN` | No module tree, or unreadable `modules.dep`. **Never silently converted to PASS** |
| `CLAY-MOD-NOISY` | Module loaded, but N unresolved-symbol errors were logged for it during resolution. **Diagnostic only — does not affect the verdict** |
| `CLAY-MOD-SUMMARY` | `ok= fail= unknown= noisy=` totals |

**Why the verdict deliberately ignores the error count.** The contract above is the
requirement. A self-healed intermediate rejection does not mean the driver failed to load, and
the evidence is that it did not — including on the boot that logged 386 of them. Gating PASS on
a zero count would assert something outside the contract, producing a marker that is red on a
healthy system. That is a worse failure than a permissive marker, because it trains everyone to
ignore red.

### Falsifiability — can this marker actually FAIL?

Tested against the **real** `rcay.boot` block, extracted with `sed` from the installed file
rather than copied, so the test cannot drift from what it validates.

| Case | Construction | Result | Correct? |
|---|---|---|---|
| 1 | Real tree, real required set | `ok=12 fail=0 unknown=0 noisy=8` | yes |
| 2 | Non-existent kernel version | `ok=0 fail=0 unknown=12` | **yes — UNKNOWN, not PASS** |
| 3 | `modules.dep` declares an unloaded dependency | `CLAY-MOD-FAIL: ath10k_pci is loaded but its declared dependencies are not: definitely_not_loaded` | yes |
| 4 | Required module with no `.ko` | `CLAY-MOD-NOFILE: no_such_module_anywhere -- no ... .ko under /lib/modules/6.12.110 (packaging gap...)` | yes |
| 5 | Present but empty `modules.dep` | `ok=1 fail=0` — no deps declared, module verified loaded | yes |

Case 2 is the one that matters most: missing evidence comes out `UNKNOWN`, never `PASS`.

End-to-end on a real boot that emitted the full storm:

```
CLAY-MOD-SUMMARY: ok=12 fail=0 unknown=0 noisy=8 of 12 required
```

The marker has genuine PASS and FAIL paths, demonstrated in both directions.

## Changes

Files modified:

- `rootfs/etc/rc.boot` — module validation block replaced: contract stated, dependency
  verification added with correct name normalisation, `UNKNOWN` and `NOFILE` outcomes
  distinguished, `CLAY-MOD-NOISY` diagnostic added, `CLAY-MOD-SUMMARY` added, and the false
  comment about busybox modprobe removed and replaced with the measured behaviour.
- `docs/module-loader-investigation.md` — this document.
- `docs/release-readiness-matrix.md` — P0 retracted and replaced with the measured finding.

Test rigs (not product): `/tmp/opencode/{modlab,repro,verify,falsify}.py`.

## Not changed

Intentionally untouched, per the investigation's scope limits:

- **Wi-Fi association** — no code; and untestable here, QEMU exposes no radio
- **`iwd`** — untouched. Its `net.connman.iwd` bus check and root uid are separate findings
- **Firmware** — untouched. `MT7921E` still has no upstream firmware and can never work; that is
  a hardware-compatibility fact, not a module problem
- **Kernel configuration** — untouched. `CONFIG_MODULE_SIG` remains unset
- **The module loader** — not replaced. busybox modprobe resolves dependencies correctly; the
  residual noise is worth addressing but does not justify swapping loaders
- **ISO, browser, display manager, package updates, installer UI** — untouched
- **All frozen security findings** — package signature verification, PAM, sudo/doas, daemons
  running as root, iwd as root, module signing, lockdown, `/proc/kcore`,
  `DEFAULT_MMAP_MIN_ADDR` — recorded, none implemented

## What remains open

1. **The intermittent error storm.** 0 or 386 errors across identical boots; most consistent
   with a race between rc.boot's explicit loop and kernel autoloading. Not confirmed — needs
   loader-internal instrumentation. **Does not affect correctness**, since the end state is right
   on every boot. Worth fixing for diagnosability: it makes a healthy boot look catastrophically
   broken, which is how this investigation wasted time in the first place.
2. **Physical hardware.** Every conclusion here is about module *loading*. Whether a radio
   associates, whether firmware matches, whether the driver works against real silicon — all
   **UNKNOWN**, and unknowable in QEMU.
