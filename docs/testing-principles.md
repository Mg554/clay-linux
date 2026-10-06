# CLAY Testing & Evidence Principles

**Status:** project governance. Normative.
**Adopted:** 2026-10-05
**Applies to:** every test, probe, marker, harness, validation run, and status claim in this
project — including work done by an agent.

---

## 0. The foundational principle

> ## Evidence is part of the product.

Everything else in this document is a corollary of that.

CLAY's deliverable is not only a kernel, a package manager and an installer. It is also a body of
**evidence** about whether those things work. That evidence has a half-life: it is only valid if
it was collected honestly, and it is worthless — actively harmful — if it was not.

This is not an abstract position. On this project:

- A `PASS` marker was reported for 12 driver modules on a boot that logged 386 module errors. The
  marker was not lying about its contract, but nobody had checked what the contract was.
- An installer was declared "2.25 minutes per package" from **one** sample of a run that had
  been killed. It was 0.57 s per package. Nine cycles later it was 158 s for all 144.
- A complete, clean install was reported as "the installer stops at 40/144" — repeatedly — for
  over a day. The harness had asked QEMU for 3 GB on a 3 GB host. The guest was OOM-killed with
  no panic, no serial output, and no readable `dmesg`.
- A `P0: wireless drivers cannot load` was opened, written into the readiness matrix, committed,
  and acted upon. It was false. All 12 modules loaded on 9 of 9 boots. The error lines that
  motivated it were transient, self-healing rejections inside the loader.

Every one of those was a failure of **evidence**, not of engineering. Not one was caught by
looking harder at the system. They were caught by insisting on knowing *what a measurement meant*
before believing it.

A distribution that ships an unmeasured claim is worse than one that ships a known bug, because
the bug has an issue tracker and the claim has nothing.

---

## 1. The Testing Contract

> **A test must assert the actual contract of the subsystem — not an implementation detail
> chosen by the tester.**

A contract is the behaviour a consumer of the subsystem is entitled to rely on. An implementation
detail is whatever this particular build happens to do. Asserting the second produces a test
that is either red on a healthy system or green on a broken one, and there is no way to tell
which from the output.

Two corollaries that have already been paid for on this project:

**"Stricter" is not "better."** An assertion is only justified once the asserted condition is
shown to be part of the contract. The module validation asserts *loaded with its declared
dependencies present*. It deliberately does **not** assert *zero unresolved-symbol errors*,
because a self-healed intermediate rejection does not mean the driver failed to load — and the
evidence is that it did not. A marker that is red on a healthy system trains everyone to ignore
red, which is strictly worse than a permissive one.

**Asserting an implementation detail makes the test a hostage to it.** When the check had to run
against the real product code, it was extracted from `/etc/rc.boot` with `sed` rather than copied
into the test. A copy is free to drift from the thing it claims to validate — and that drift is
how a marker ends up carrying a comment asserting a library behaviour nobody ever tested.

---

## 2. Readiness and health

**2.1 — Never treat file existence as service readiness.**
A socket, PID file, device node, or config file proves the file exists. `dbus-broker-launch` binds
its socket and *then* discovers it cannot read its configuration, so the socket is present for
the entire window in which the bus is guaranteed not to work — and stays present forever after a
fatal error. "The socket exists" carried no information whatsoever.

**2.2 — Never treat process existence as service health.**
`pgrep -x iwd` proves a PID exists. `iwd` forks, binds netlink, and connects to the system bus as
a client; every one of those can fail *after* the PID appears. With no system bus, `iwd` exited
with `Failed to initialize D-Bus`, and a `pgrep` at the wrong moment would have called that a
working wireless supervisor. Readiness is now an assertion by the daemon itself: `iwd` claims
`net.connman.iwd` on the system bus, and that is checked.

**2.3 — Never treat command exit status as kernel success.**
This was violated by the project's own documentation for months. A comment in `rc.boot` asserted
that "busybox modprobe exits 0 even when the kernel refused the insert". That claim was never
tested, and the control experiment disproved it: `modprobe <nonexistent>` returns **rc 1** with
`module not found`. The exit status was informative the whole time; the assumption about it was
the defect.

**2.4 — Ask the thing that answers.**
Readiness probes should interrogate the subsystem, not observe its surroundings. `CLAY-SYSTEM-BUS-OK`
is a `GetId` round-trip to `org.freedesktop.DBus`, which proves the broker is running, parsed its
config, and that a client can complete a method call. No filesystem test can establish any of
those three.

---

## 3. Markers

**3.1 — Every PASS marker must have a falsifiable failure path.**
A marker that cannot become FAIL is not a validation marker; it is decoration.

**3.2 — Demonstrate the failure, do not assume it.**
Each failure path is exercised deliberately. For the module validation, against the real
`rc.boot` block:

| Construction | Result | What it proves |
|---|---|---|
| Real tree | `ok=12 fail=0 unknown=0` | happy path |
| Non-existent kernel version | `unknown=12` | missing evidence is **UNKNOWN**, not PASS |
| `modules.dep` naming an unloaded dependency | `CLAY-MOD-FAIL: ... dependencies are not: definitely_not_loaded` | the dependency branch fires and names the cause |
| Required module with no `.ko` | `CLAY-MOD-NOFILE` | a packaging gap is labelled as a packaging gap |
| Empty `modules.dep` | `ok=1 fail=0` | no dependencies declared is not a failure |

**3.3 — A marker must not claim more than it checks.**
The retired module check reported a missing module *file* as `CLAY-MOD-ABSENT: not present on this
machine (normal)` — conflating a packaging fact with a hardware observation it had not made. It is
now `CLAY-MOD-NOFILE`, labelled a packaging gap.

**3.4 — Severity markers state severity.**
`WARN` means degraded. "Zero WARN lines" is only a meaningful release assertion if WARN is
actually reserved for degradation.

---

## 4. Evidence classification

Every result carries exactly one classification. There is no default-to-success.

| Class | Meaning |
|---|---|
| `PASS` | The contract was tested and held, with evidence |
| `FAIL` | The contract was tested and did not hold |
| `UNKNOWN` | Evidence is missing, ambiguous, or could originate outside the system under test |
| `NOT APPLICABLE` | The subsystem does not exist in this configuration |
| `NOT TESTED` | No attempt was made |

**4.1 — Missing evidence is UNKNOWN, never PASS.**
Converting absence of evidence into success is the single most dangerous move available, because
it is invisible in the output. A prior run of this project's own test rig computed an error count
with `dmesg 2>/dev/null | grep -c`, which returns `0` both when there are no matches and when
`dmesg` fails and the error is discarded. Those are opposite findings with identical output. It
was re-measured with a readability positive control before the `0` was believed.

**4.2 — When evidence is ambiguous, say UNKNOWN and name the missing observation.**

---

## 5. Simulated versus physical

**5.1 — Every hardware-dependent feature must distinguish simulated validation from physical
validation.** QEMU success is never proof of real-hardware functionality.

**5.2 — What QEMU cannot certify, stated concretely.**
No radio, no Bluetooth adapter, no real GPU, no audio codec, no USB device, no NVMe/SATA/SD
controller, no suspend/resume path. `CLAY-WIFI-NONE: no wireless interface present` is
**correct and expected** — it is evidence that CLAY's detection logic works and that the absence
is environmental. It is **not** evidence that Wi-Fi works.

**5.3 — Naming the boundary is mandatory, not optional prose.**
The `ping`-succeeded standard is explicitly rejected. "Associated", "got a lease" and "carried
traffic" are three different claims; a validation plan that stops at the first two has not
established the third.

---

## 6. Performance

**6.1 — A single observation is not a benchmark.**
Timings are reported as *single-sample observation* until repeated. Median, p95 and max require a
distribution. The "2.25 min/package" figure was one sample of a killed run; the real distribution
over 144 packages is median 0 s, p95 2 s, max 67 s, total 158 s.

**6.2 — Report the spread, not the headline.** A max without a median hides the shape entirely.

---

## 7. Host versus guest

**7.1 — Host failure must never be reported as guest failure.**

The failure modes that have masqueraded as product defects on this project, all of them host-side:

| Host failure | Guest symptom it produced |
|---|---|
| QEMU asked for `-m 3072` on a 3 GB host | Guest OOM-killed mid-install: no panic, no serial output, no readable `dmesg` |
| QEMU `SIGKILL`ed with no guest `sync` | Durable boot log truncated; two working subsystems reported dead |
| A pre-boot snapshot used to judge post-boot writes | A marker that existed reported absent |
| `dmesg 2>/dev/null` discarding a failure | An error count of `0` that meant "could not measure" |
| `pkill -f` matching the invoking shell's own command line | The harness killed itself; the run died with no output |
| A 7.5 GB scratch image written to a 1.5 GB `/tmp` tmpfs | Harness died mid-run; read as an install failure |
| A 0 MB zombie counted as a stale VM | Preflight refused every subsequent run |
| 10.6 KB of script pushed through a ~4 KB tty buffer | Heredoc terminator never matched; **0 bytes of evidence** |

**7.2 — Classify before concluding.** When a run misbehaves, establish whether the fault is in the
host, the harness, or the guest, and record which. A run that cannot make that distinction must
not produce a conclusion at all.

**7.3 — Preflight is mandatory.** The harness must verify it can back the VM it is about to
launch — memory, disk, no stale processes — and **refuse to start** rather than produce a
resource-starved run whose failure will be read as a product defect. The gate carries a selftest
that must be observed rejecting the historical bad configuration.

---

## 8. Test infrastructure is production-critical infrastructure

**8.1 — The harness, probes, markers, logs and evidence collection are part of the engineering
system.** A broken harness produces both false defects and false successes. It gets reviewed,
tested and versioned like product code.

**8.2 — Evidence must survive the channel that produced it.**
The kernel writes to the same serial console as userspace, and the two streams interleave **by
the byte**. `CLAY-SESSION-READY` was observed arriving as:

```
clay-session-run: CLAY-SESSION-R[   11.698604] ath10k_pci: Unknown symbol ath10k_ce_a
EADY (sway IPC s[   11.702900] ath10k_pci: Unknown symbol ath10k_warn (err -2)
```

Never contiguous on the wire. No de-interleaving can recover it, because the interleaving happens
mid-token. Consequences, now enforced as practice:

- Boot markers are appended to `/var/log/clay-boot.log` on the installed disk, read from the host
  with `debugfs`. The console is corroboration, never the sole witness.
- The installer's state log lives on its own virtio disk for the same reason.
- Experiment evidence is written by the guest to a disk, `sync`ed and `umount`ed **before** QEMU
  is killed, then read host-side. A pre-boot snapshot cannot witness a post-boot write.
- Bulk data does not travel over a console. Scripts are delivered on an `mke2fs -d` image, with
  byte counts verified host-side and guest-side.

**8.3 — A test that cannot fail loudly should be fixed before its result is believed.**
An empty extraction that reported five empty cases — reading as "no problems found" rather than
"the test never ran" — now aborts below a minimum line count.

---

## 9. Diagnosis and verdicts

**9.1 — A diagnostic message is not automatically a functional failure.**
386 `Unknown symbol` lines on a boot whose modules all loaded is a **diagnostic integrity issue**,
not a functional one. The two are reported separately, and conflating them produced a false P0.

**9.2 — A clean functional result does not automatically invalidate a diagnostic problem.**
The end state being correct does not make the noise acceptable. It was reported as an open
diagnostic issue while the functional verdict stood on its own evidence.

**9.3 — Do not turn an unexplained observation into a root cause without a reproducer.**
The load-order race behind those messages is **not confirmed**. It is the most consistent
explanation for why identical boots produce 0 or 386 errors, and confirming it requires
loader-internal instrumentation that has not been done. It is recorded as unconfirmed.

**9.4 — Reproduce before concluding.** An intermittent finding needs multiple clean runs. The
module contract was confirmed on 9 boots; the error storm was characterised across 9 and remains
intermittent.

---

## 10. Retraction

**10.1 — When a hypothesis is disproven, remove it from the active architecture and test
documentation rather than continuing to optimise around it.**

A disproven hypothesis left in place is worse than one never written, because it keeps shaping
work. The module P0 was retracted in the matrix, in the failure-recovery matrix's findings, and
in the comment that had asserted the false busybox behaviour — and the retraction is *recorded*,
not silently deleted, because the reasoning error is the reusable lesson.

**10.2 — A retraction must be specific about what was wrong with the reasoning.**
"Wrong" is not a lesson. The specific failure was: *counting error lines without ever checking
whether the module ended up loaded.*

---

## 11. Reporting

**11.1 — Report blockers honestly.** Never claim unverified success.
**11.2 — A single run is not a result.** Not for performance, not for reliability.
**11.3 — Distinguish a fix from a retraction.** They are different outcomes and must not share
vocabulary.
**11.4 — Name what was not tested.** Absence of a test is not absence of a problem.
**11.5 — Prefer measured statements to confident ones.** "12/12 modules loaded on 9 of 9 clean
boots" is checkable. "Module loading works" is not.

---

## 12. Enforcement

These principles are not advisory. A change that violates one is not ready, and the violation is
to be recorded rather than quietly fixed.

**Self-check before reporting any result:**

1. What is the contract I asserted, and is it the subsystem's contract rather than my
   implementation detail?
2. Can this marker FAIL? Have I watched it fail?
3. Is missing evidence being reported as success anywhere in my output?
4. Have I distinguished simulated from physical?
5. Have I excluded host and harness failure?
6. Is this a single observation being presented as a benchmark?
7. Did the harness destroy, interleave, or truncate the evidence I am relying on?
8. Am I optimising around a hypothesis that was disproven?

---

## 13. Provenance

| Principle group | Origin |
|---|---|
| §1–§4, §11 | Hardened during the B1 closure and module-loader investigation, 2026-10-05 |
| §5 | Phase 2 hardware validation planning |
| §6 | The single-sample installer timing error |
| §7 | The host-memory incident and six subsequent harness defects |
| §8 | Serial interleaving destroying markers; un-synced guest truncation; tty buffer overflow |
| §9 | The diagnostic-versus-functional conflation that produced a false P0 |
| §10 | The retraction of that P0 |

Every principle here was added because breaking it produced a wrong conclusion that was
temporarily believed. That is the test for whether a rule belongs in this document: not whether
it is good practice in general, but whether this project has actually been harmed by its absence.

**Related documents.** These reference this file as the single source of truth for testing rules
and do not restate them:

- [`docs/release-readiness-matrix.md`](release-readiness-matrix.md) — subsystem status
- [`docs/hardware-validation-plan.md`](hardware-validation-plan.md) — physical validation
- [`docs/security-audit.md`](security-audit.md) — exploratory security audit
- [`docs/failure-recovery-matrix.md`](failure-recovery-matrix.md) — failure and recovery testing
- [`docs/module-loader-investigation.md`](module-loader-investigation.md) — worked example of
  these principles catching a false P0
- [`docs/diagnostic-error-storm.md`](diagnostic-error-storm.md) — worked example of §9, keeping a
  diagnostic and a functional verdict separate
- [`docs/hardware-validation-procedure.md`](hardware-validation-procedure.md) — the eleven-stage
  physical validation procedure required by §5
- [`docs/security-remediation-design.md`](security-remediation-design.md) — §1–§4 designs for
  signature verification, the privilege model, and kernel hardening
- [`docs/repo-hygiene.md`](repo-hygiene.md) — §8.2/§11.3, an assessment acted on without deleting
  anything
- [`docs/hardware-validation-lab-report.md`](hardware-validation-lab-report.md) — lab inventory,
  the firmware-compatibility finding, and why stages 1-11 are `NOT TESTED`
- [`CONTRIBUTING.md`](../CONTRIBUTING.md) — contribution entry point
