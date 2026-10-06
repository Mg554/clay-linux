# Contributing to CLAY

CLAY is built from source by script, and validated by measurement. This file is the entry
point; it deliberately contains no rules of its own.

## Before you change anything

**Read [`docs/testing-principles.md`](docs/testing-principles.md).** It is the project's
governing document for testing, evidence and reporting, and it is normative rather than
advisory.

It exists because this project has repeatedly reached confident, well-intentioned, *wrong*
conclusions — an installer declared slow from a single sample of a killed run, a complete
install reported as a stall for over a day, a P0 opened and committed on a premise that turned
out to be false. Every one of those was a failure of evidence, not of engineering. The
principles are the accumulated corrections, and each section records the incident that produced
it.

## Ground rules for any change

- **Do not "fix" a problem whose existence has not been demonstrated.** A plausible story about a
  failure is not a root cause. Get a reproducer first.
- **Do not optimise around a hypothesis that has been disproven.** Remove it from the
  architecture and the test documentation instead. Retractions are recorded, not deleted —
  the reasoning error is the reusable part.
- **Measure before and after.** A change without before/after evidence is an opinion.
- **Report blockers honestly, including your own.** A harness defect reported as a guest failure
  costs more time than the bug it was mistaken for.
- **Update the documentation that your change invalidates.** Stale docs are a defect, not a
  chore.

## Where things live

| Path | Purpose |
|---|---|
| `scripts/` | Every build, fetch, packaging and assembly step is a script. No unexplained magic. |
| `rootfs/` | Hand-written site policy. `/etc/rc.boot`, `clay-install`, `clay-session-run` |
| `src/` | In-tree components: `clay-init`, `clay-busd`, `clay-pkg`, `clay-repo-server`, `clay-splash` |
| `docs/` | Governance, plans, audits and matrices |
| `packages/` | Built `.clay` packages and their `.sig` files |
| `docs/versions.md` | Pinned upstream versions and checksums |

## Reference documents

| Document | Read it for |
|---|---|
| [`docs/testing-principles.md`](docs/testing-principles.md) | **Governing document.** Testing contract, evidence classification, host/guest separation |
| [`docs/release-readiness-matrix.md`](docs/release-readiness-matrix.md) | What is verified, what is untested, what blocks a release |
| [`docs/hardware-validation-plan.md`](docs/hardware-validation-plan.md) | What QEMU cannot prove, and how real hardware will be tested |
| [`docs/security-audit.md`](docs/security-audit.md) | Exploratory security findings. **Audit only — nothing in it is implemented** |
| [`docs/failure-recovery-matrix.md`](docs/failure-recovery-matrix.md) | Failure and recovery scenarios, and which are honestly still unmeasured |
| [`docs/module-loader-investigation.md`](docs/module-loader-investigation.md) | A worked example: how a false P0 was caught, and the three harness bugs found alongside it |
| [`docs/diagnostic-error-storm.md`](docs/diagnostic-error-storm.md) | Separating a diagnostic-integrity problem from a functional verdict |
| [`docs/hardware-validation-procedure.md`](docs/hardware-validation-procedure.md) | The eleven-stage physical hardware procedure, and what QEMU cannot prove |
| [`docs/security-remediation-design.md`](docs/security-remediation-design.md) | Designs for signature verification, the privilege model, and kernel hardening. **Design only — §1 and §2 are now implemented; §3 (kernel hardening) is not** |
| [`docs/privilege-model.md`](docs/privilege-model.md) | The intended privilege model, the credential remediation, and the per-daemon privilege evaluation |
| [`docs/remediation-report.md`](docs/remediation-report.md) | What the remediation phase changed, what it proved, and what remains UNKNOWN or untested |
| [`docs/firmware-inventory.tsv`](docs/firmware-inventory.tsv) | The reviewed contract between the pinned kernel and the pinned firmware. `fetch-firmware.sh` re-derives it and refuses to build on drift |
| [`docs/repo-hygiene.md`](docs/repo-hygiene.md) | Disposition of the 43 GB rehearsal tree — assessed, nothing deleted |
| [`docs/hardware-validation-lab-report.md`](docs/hardware-validation-lab-report.md) | What the lab hardware is, why the bench is blocked, and the iwlwifi firmware-compatibility finding |
| `scripts/check-docs.py` | Documentation-graph coherence check. Run it after editing any of the above |

## Commit messages

State what was measured, not only what changed. A good commit body answers: what was the
evidence before, what is it now, and what remains unknown. Record retractions as explicitly as
fixes — a commit that quietly removes a wrong claim leaves the next reader to re-derive it.
