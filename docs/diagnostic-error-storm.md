# Diagnostic Error Storm — Classification

**Status: ATTRIBUTION CONFIRMED. Internal mechanism UNKNOWN.**
**Classification: diagnostic integrity issue. NOT a functional failure. Does not block hardware
validation.**

Date: 2026-10-05

Governing rules: [`testing-principles.md`](testing-principles.md) §9.1–§9.4 (a diagnostic is not
a functional failure; a clean result does not invalidate a diagnostic problem; no root cause
without a reproducer).

The module loader investigation is **closed** and is not reopened here. This document answers a
narrower question: the modules load on every boot, so why does the boot log carry up to 386
`Unknown symbol` lines on some boots and none on others?

---

## 1. Findings

| Question | Answer | Confidence |
|---|---|---|
| Exact emitter | **`rc.boot`'s explicit `modprobe` loop** | **CONFIRMED** |
| Do kernel autoloading messages originate them | **No** | **CONFIRMED** |
| Does udev trigger another load | **No** | **CONFIRMED** |
| Are two load attempts **concurrent** | **No — sequential retries** | **CONFIRMED** |
| Do the messages correspond to transient failed attempts | **Yes** | **CONFIRMED** |
| Exact timestamp / ordering | Per-module bursts, 11.03 s → 13.62 s, matching the loop order | **CONFIRMED** |
| Why the count varies 0 ↔ 386 between identical boots | — | **UNKNOWN** |
| Can it be reproduced deterministically | **No** | **CONFIRMED** (it is intermittent) |

## 2. Evidence

All captured in-guest and read from the host via `debugfs`, so serial interleaving could not
affect the record.

### 2.1 There is no wireless hardware, so the kernel has no reason to autoload

```
lspci devices matching any driver family shipped by CLAY:   (none)
lspci total devices:                                          10
USB devices matching those families:                          (none)
```

CLAY ships drivers for Qualcomm/Atheros, MediaTek, Realtek and Intel. **No device on this machine
matches any of them.** The kernel calls `request_module()` when a driver needs a subsystem it
lacks; with no matching hardware, there is nothing to trigger it.

### 2.2 The kernel autoloaded nothing at all

```
kernel lines matching request_module|insmod|load_module:  count: 0
```

Not one. Whatever loaded these modules, it was not the kernel's own module autoloading.

### 2.3 udev saw no wireless device

```
udevd running:                     yes
udev database entries created:     203
entries naming a wireless/net device: (none)
```

udev populated 203 entries and **none** of them reference `ath10k`, `mt7921`, `rtw88`, `rtw89`,
`iwlwifi` or `bluetooth`. udev is active and is not the source.

### 2.4 The bursts are sequential and follow the loop order exactly

`rc.boot`'s driver list is:

```
iwlwifi mt76 mt7921e ath10k_pci ath10k_core ath11k_pci ath12k
rtw88_pci rtw88_8821ce rtw89_pci rtw89_8852be btusb
```

Observed error bursts, in order, with no overlap between them:

| Module | First | Last |
|---|---|---|
| `mt7921e` | 11.028859 | 11.281978 |
| `ath10k_pci` | 11.434898 | 11.685862 |
| `ath11k_pci` | 11.859668 | 12.238300 |
| `rtw88_pci` | 12.670483 | 12.802958 |
| `rtw88_8821ce` | 12.894272 | 12.910937 |
| `rtw89_pci` | 13.015316 | 13.105736 |
| `rtw89_8852be` | 13.264016 | 13.299090 |
| `btusb` | 13.467518 | 13.620275 |

Every burst begins after the previous one has finished, and they appear in the order the loop
lists them. **This is a sequential loop issuing one `modprobe` at a time — it is not two callers
racing.** A concurrent second loader would interleave timestamps inside a burst, not produce
clean non-overlapping windows in list order.

### 2.5 Each burst precedes a successful load

For the representative driver, `modprobe ath10k_pci` from a verified-empty baseline:

```
exit 0, no stdout, no stderr
dmesg delta +80, in TWO rounds:
  round 1   52.298566 .. 52.393362
  --- 10.5 ms gap, no interleaving ---
  round 2   52.403929 .. 52.495758
/sys/module/ath10k_pci: PRESENT
/proc/modules:          ath10k_pci, ath10k_core, ath — all Live
```

The rounds are separated by ~10 ms with nothing interleaved. Sequential retry, confirmed
numerically rather than asserted.

## 3. Mechanism, and the limit of what is known

**Confirmed:** the sequence per driver is *attempt → kernel rejects with unresolved symbols →
dependencies get loaded → retry succeeds*. The emitter is `rc.boot`'s loop. The attempts are
sequential. The end state is correct.

**Not confirmed — and this is where honesty matters:** why some boots produce 386 lines and others
produce **zero**.

The same command from the same verified-empty baseline produced 80 error lines in one experiment
and **0** in another (`dmesg delta = 0`, no new kernel output). Both ended with the module loaded.
A deterministic loader bug cannot behave that way.

Establishing the variable would require instrumenting busybox `modprobe`'s internal resolution
order — which means reading or tracing the busybox binary, or strace-like facility CLAY does not
currently have. **That work has not been done, so no mechanism is claimed.**

The earlier suggestion that this was a race between `rc.boot` and kernel autoloading is
**withdrawn**: §2.2 shows the kernel autoloaded nothing, and §2.4 shows the bursts are sequential
and loop-ordered. There is no second caller in evidence. That hypothesis was offered before the
attribution was measured, and it does not survive the measurement.

## 4. Intermittency across boots

| Boots | Unknown-symbol lines | Modules loaded |
|---|---|---|
| 5 consecutive clean boots | 0 | 12/12 |
| 1 clean boot (dmesg control) | 0 | 12/12 |
| 1 clean boot (experiment lab) | 386 | 12/12 |
| 1 clean boot (marker integration) | 386 | 12/12 |
| 1 clean boot (this attribution run) | 386 | 12/12 |
| 1 falsifiability run | 386 (8 modules noisy) | 12/12 |

**Every boot loaded every module.** The functional verdict is independent of the error count, and
that is now demonstrated rather than asserted: boots with 386 lines and boots with 0 produce
identical module state.

## 5. Why this is a real problem anyway

The system is correct. The *evidence* is not, and that is worth fixing on its own merits:

A boot log containing 386 `Unknown symbol (err -2)` lines from eight drivers reads as a
catastrophic failure. It is indistinguishable, to any reader including every future agent, from
the kernel being unable to load its wireless stack. That is not hypothetical — **it is exactly
what happened.** This P0 was investigated in good faith, written into the readiness matrix,
committed, and acted upon before anyone checked whether the modules ended up loaded.

So the cost of this noise was not a broken subsystem. It was an entire investigation of a healthy
one, plus a false P0 in the project's own status documents.

`CLAY-MOD-NOISY` now reports the condition truthfully — loaded, N errors logged, self-healed,
verdict unaffected — so the log states the fact instead of implying a fault.

## 5a. What is computable without booting: the noisy SET, not the noisy COUNT

**Status: the set of modules capable of emitting the noise is determined. The round-count
variable remains UNKNOWN. Nothing here is suppressed.**

Added after the PCI-alias remediation, because that remediation changed the input and the
question deserved to be re-asked against a tree whose driver configuration is now known.

`scripts/diagnostic-storm-analysis.sh` derives the noisy set from two files that are on hand —
`modules.dep` and `rc.boot`'s `CLAY_MOD_REQUIRED` list — with no boot at all. The rule:

> A module in the loop emits unresolved-symbol errors if and only if, at the moment the loop
> reaches it, some module it depends on is not yet loaded.

Evaluated in loop order, with each module's dependencies counted as resident once `modprobe`
has loaded them:

| Module | Verdict | Reason |
|---|---|---|
| `iwlwifi` | CLEAN | no declared dependency — **see the caveat below** |
| `mt76` | CLEAN | no declared dependency |
| `mt7921e` | CAN-NOISY | at reach: `mt7921_common`, `mt792x_lib`, `mt76_connac_lib` absent |
| `ath10k_pci` | CAN-NOISY | at reach: `ath10k_core`, `ath` absent |
| `ath10k_core` | CLEAN | deps already resident via the earlier `ath10k_pci` entry |
| `ath11k_pci` | CAN-NOISY | at reach: `mhi`, `ath11k`, `qmi_helpers` absent |
| `ath12k` | CLEAN | deps already resident via `ath11k_pci` |
| `rtw88_pci` | CAN-NOISY | at reach: `rtw88_core` absent |
| `rtw88_8821ce` | CAN-NOISY | at reach: `rtw88_8821c` absent |
| `rtw89_pci` | CAN-NOISY | at reach: `rtw89_core` absent |
| `rtw89_8852be` | CAN-NOISY | at reach: `rtw89_8852b`, `rtw89_8852b_common` absent |
| `btusb` | CAN-NOISY | at reach: 6 bluetooth/crypto deps absent |

**Predicted 8 CAN-NOISY. Observed: 8 of 12 noisy.** The set is determined by the loop order and
`modules.dep`, and is the same on every boot — which is consistent with the observation that the
*count* varies while the *set* does not.

### The caveat that makes this weaker than it looks

`iwlwifi` is CLEAN in this table for the wrong reason. It has no declared dependencies because
its opmode objects were never compiled: `CONFIG_IWLMVM` is unset (the symbol was misspelled
`IWL_MVM` — see the PCI-alias remediation). The `iwlwifi` Makefile says it should carry
`cfg/{7000,8000,9000,22000,ax210,bz,sc,dr}.o` and `fw/{paging,smem,init}.o` once `IWLMVM` is on,
which would give it dependencies and make it CAN-NOISY like the rest.

**So the 8-of-8 agreement is a match against a tree with a known defect in it.** It is not
evidence that the rule holds in general. The script prints this caveat on every run rather than
being tuned until it agrees.

### What is still UNKNOWN, and is not going to be claimed

The **round count**. The storm analysis records `modprobe ath10k_pci` from a verified-empty
baseline producing 80 error lines in two rounds on one run and **0** lines in one round on
another. The commands differ only by a `-v` flag busybox ignores; the baseline is identical; both
runs ended with the module loaded. A deterministic resolution order cannot produce both outcomes
from identical inputs, so something outside the command differs — and nothing measured so far
identifies what.

That is the residual of [`testing-principles.md`](testing-principles.md) §9.3: an unexplained
observation is not a root cause. **No mechanism is proposed.** The withdrawn
"race with kernel autoloading" hypothesis is **not** reinstated: §2.2 shows the kernel autoloaded
nothing and §2.4 shows the bursts are sequential.

### No suppression, and why

Loading each module's dependencies before the module itself — a topological walk of
`modules.dep` instead of a flat list — would eliminate the rejected first attempts and with
them the noise. That is worth doing **for diagnosability only**, and it is explicitly **not**
claimed to change any functional outcome, because the modules already load on every boot.

It is **not** done here, for the reason §9.3 gives: suppressing the symptom while the
round-count variable is unexplained is treating a measurement rather than a cause. Worse, the
variability is the finding — a boot that emits 386 lines and a boot that emits 0 are the same
system, and removing the noise would remove the only evidence that the two paths exist.

## 7. Harness integrity

| Check | Result |
|---|---|
| Evidence transport | Guest → virtio disk → host `debugfs`. Immune to serial interleaving |
| `lspci` reliability | Total device count returned (10), so the tool worked; the full inventory listing did not render in capture. The **assertion** — no device matching any shipped family — is from the match query and is unaffected |
| Host failure excluded | Preflight passed; no OOM, no stale QEMU, guest synced and unmounted before snapshot |
| Attribution basis | Positive **and** negative controls: the absence of wireless hardware and of autoload events is what *excludes* autoloading, rather than its absence being assumed |

**One rig gap, recorded rather than hidden:** the "round structure" gap-analysis subsection
printed no output (its `grep`/`awk` pipeline did not match). The conclusion it was meant to
support — sequential, not concurrent — is instead established by the per-module spans in §2.4
and the 10.5 ms inter-round gap in §2.5, both of which are captured. The failed subsection is
not load-bearing.

## 8. Related

- [`module-loader-investigation.md`](module-loader-investigation.md) — the closed functional
  investigation whose false premise this noise produced
- [`release-readiness-matrix.md`](release-readiness-matrix.md) — module loading, retracted then
  confirmed
- [`testing-principles.md`](testing-principles.md) — §9, why a diagnostic and a functional
  verdict are reported separately
