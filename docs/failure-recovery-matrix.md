# CLAY Failure / Recovery Test Matrix

Status: **plan with current evidence — NOT yet executed.** Every row is marked with what is
known today; the ACTUAL RESULT column is honest about being unmeasured unless the row was
actually exercised.

No product code is to be changed on the strength of this document alone. Where a row implies a
gap, that gap is recorded; fixing it requires the release-readiness matrix to have identified
it first.

## Method note


> **Governing document.** This document does not restate the project's testing rules; they live
> in one place and are enforced from there: [`docs/testing-principles.md`](testing-principles.md).
> If anything below appears to state a testing rule differently, that is a defect in this file —
> report it rather than following the local wording.

These tests must be run through the **durable log disk**, never inferred from the serial
console. Two reasons, both observed:

1. Kernel printk interleaves with userspace output **by the byte**, so console markers arrive
   split mid-token (`CLAY-SESSION-R[ 11.698604] ath10k…` / `EADY (sway IPC s…`).
2. A guest that dies leaves no console evidence at all — that is exactly how the 3 GB
   host-memory problem masqueraded as an installer hang for many cycles.

Each row must record the state log, the exit code, and a host-side filesystem verdict.

---

## 1. Interrupted installation

| | |
|---|---|
| **EXPECTED** | Install aborts. Target filesystem is left mounted or dirty. `INSTALL_FAILED` or no terminator appears in the state log. Host can still read the target and run `e2fsck`. |
| **ACTUAL** | **Unmeasured.** However, the EXIT trap was a genuine defect until this session: `trap cleanup EXIT` silently overwrote `trap clay_install_exit_trap EXIT`, so the state log ended at `EXTRACTION_COMPLETE` on a successful install **and** on a crash. Now fixed and verified: a clean run emits `INSTALL_EXIT rc=0`. The failure path is still untested. |
| **RECOVERY** | Re-run `clay-install` to the same target. |
| **DATA LOSS** | Yes — target disk only. Nothing else is touched. |
| **BOOTABLE AFTER** | No. Target is mid-write. |
| **TEST** | `SIGKILL` the installer ~30 s into extraction. Assert the state log has a terminator or is detectably truncated. |

## 2. Power loss during installation

| | |
|---|---|
| **EXPECTED** | Same as #1, plus filesystem journal replay on next mount. |
| **ACTUAL** | **Unmeasured.** Note the journal decision was **reversed** this phase: `mkfs.ext4` on the target no longer passes `-O ^has_journal`, so the root filesystem is now journaled. That change is untested under real power loss — it was made to protect the install, and nothing has yet confirmed it works. |
| **RECOVERY** | `e2fsck -fy`, then re-run install. |
| **DATA LOSS** | Yes for the in-flight package. |
| **BOOTABLE AFTER** | No. |
| **TEST** | `kill -9` QEMU mid-extraction (equivalent to power loss for a raw image). Then `e2fsck` the target and record whether the journal replays cleanly. |

## 3. Disk full

| | |
|---|---|
| **EXPECTED** | Install fails loudly. `clay-install` must not report success on a full filesystem. |
| **ACTUAL** | **Unmeasured, and this is a live risk in this harness.** The regression harness itself ran out of `/tmp` earlier: a 7.5 GB partition image was written to a ~1.5 GB tmpfs, filling it to 80% mid-run and killing the harness. That is the exact failure mode this row is about, observed in the test rig rather than the product. Fixed in the harness (scratch moved to `/mnt/WD`, images created sparse); **the product behaviour is still unmeasured.** |
| **RECOVERY** | Free space, re-run. |
| **DATA LOSS** | Target only. |
| **BOOTABLE AFTER** | No. |
| **TEST** | Fill the target filesystem deliberately, then install. Assert a non-zero exit and a terminator in the state log — **not** `INSTALL_EXIT rc=0`. |

## 4. Corrupted package

| | |
|---|---|
| **EXPECTED** | Manifest read fails loudly; extraction aborts; that package is not silently skipped. |
| **ACTUAL** | Partially verified by construction. Manifest reads were changed from silent to fatal this phase, and loud empty-manifest diagnostics were added — but no test has yet fed an actually corrupt archive. |
| **RECOVERY** | Re-fetch the package. |
| **DATA LOSS** | Target partial. |
| **BOOTABLE AFTER** | No. |
| **TEST** | Truncate a `.clay` file mid-archive and install. |
| **NOTE** | Per project rule, `.clay` is an **XZ-compressed tar**. A `gzip -dc` based corruption test would be testing the wrong format. |

## 5. Missing package

| | |
|---|---|
| **EXPECTED** | Missing dependency is reported by name, with what depends on it. Install refuses rather than producing a half-working system. |
| **ACTUAL** | **Unmeasured.** `topo_order` performs a host-side check (144 packages ordered in 6 passes, 0 unsatisfied dependencies) but that validates the *complete* set. A set with a package removed is untested. |
| **RECOVERY** | Add the package, re-run. |
| **DATA LOSS** | Target partial. |
| **BOOTABLE AFTER** | No. |
| **TEST** | Remove a leaf package, install, assert the installer names it. |

## 6. Invalid manifest

| | |
|---|---|
| **EXPECTED** | Loud, specific failure naming the file. Never a silent skip. |
| **ACTUAL** | Loud empty-manifest diagnostics exist. Malformed-manifest behaviour untested. |
| **RECOVERY** | Fix or remove the package. |
| **DATA LOSS** | Target partial. |
| **BOOTABLE AFTER** | No. |
| **TEST** | Corrupt `.clay/manifest` contents. |

## 7. Filesystem corruption

| | |
|---|---|
| **EXPECTED** | Journal replays on mount; `e2fsck` reports and repairs. |
| **ACTUAL** | Every successful install ends with `e2fsck rc=0`, which proves the *clean* path 5× per regression run. The *corrupt* path is untested. |
| **RECOVERY** | `e2fsck -fy`. |
| **DATA LOSS** | Depends on extent. |
| **BOOTABLE AFTER** | Usually, if the damage avoids `/boot`. |
| **TEST** | Write garbage into the middle of the root partition, mount, observe. |

## 8. Network loss

| | |
|---|---|
| **EXPECTED** | `dhcpcd` fails or times out; boot continues; `CLAY-NET-OK` absent; **system still reaches a login prompt**. Network must not gate the boot. |
| **ACTUAL** | **Unmeasured.** `dhcpcd -b -4 -t 30 eth0` has a 30 s timeout and rc.boot does not appear to gate on success, so the expected behaviour is probably right — but "probably" is not a measurement. |
| **RECOVERY** | Automatic once the link returns. |
| **DATA LOSS** | None. |
| **BOOTABLE AFTER** | **Yes** — this is the property that matters most and it is unverified. |
| **TEST** | Boot with the QEMU NIC disconnected. Assert login prompt reached. |

## 9. Dependency failure

| | |
|---|---|
| **EXPECTED** | Ordering is respected; a failed dependency stops its dependents rather than producing a system with missing libraries. |
| **ACTUAL** | **Unmeasured.** This is the same class as #1/#4 — the installer does `die` on extraction failure (verified in code), but the dependents-are-skipped behaviour has not been observed. |
| **RECOVERY** | Fix the root failure, re-run. |
| **DATA LOSS** | Target partial. |
| **BOOTABLE AFTER** | No. |
| **TEST** | Fail a mid-graph package (e.g. `glibc`) and confirm dependents do not proceed. |

## 10. Unexpected reboot

| | |
|---|---|
| **EXPECTED** | On next boot the installer is not re-run automatically; the user is prompted or the disk is left alone. No silent partial state. |
| **ACTUAL** | **Unmeasured.** Also **the single largest untested risk**: nothing is known about what CLAY does on a *reboot in the middle of an install*. |
| **RECOVERY** | Re-run install. |
| **DATA LOSS** | Target partial. |
| **BOOTABLE AFTER** | No. |
| **TEST** | Kill QEMU during extraction, then boot the **target** disk and record exactly what happens. |

## 11. Read-only filesystem

| | |
|---|---|
| **EXPECTED** | Writes fail loudly; the system remains bootable; nothing is silently cached in the belief it was written. |
| **ACTUAL** | **Unmeasured.** Directly relevant to the boot-marker work: `rc.boot` now appends markers to `/var/log/clay-boot.log`, and if `/var` were read-only that append fails. It is written with `|| true` so the boot continues, but the durable log would be **absent** — and the harness now explicitly fails the cycle when it is missing, rather than silently trusting serial. |
| **RECOVERY** | Remount rw. |
| **DATA LOSS** | Yes, for anything unwritten. |
| **BOOTABLE AFTER** | Yes. |
| **TEST** | Boot with the root filesystem mounted ro. |

## 12. Partial installation

| | |
|---|---|
| **EXPECTED** | An installed-but-incomplete system must be visibly incomplete. This is the failure mode that produced `CLAY-WIFI-DAEMON-OK` for an iwd with no system bus — a genuine false pass, since fixed. |
| **ACTUAL** | **One real instance found and fixed; one retracted.** `CLAY-WIFI-DAEMON-OK` was emitted from `pgrep -x iwd`, which cannot distinguish a connected daemon from a doomed one — a genuine false pass, found by reading the log instead of the marker, and now replaced by a bus probe for `net.connman.iwd`. The module case is **retracted, not fixed**: `CLAY-MOD-OK` was retired because its documented rationale was false, but the modules loaded on every single boot, so nothing was reporting a broken subsystem. See `docs/module-loader-investigation.md`. |
| **RECOVERY** | Re-run install. |
| **DATA LOSS** | Target partial. |
| **BOOTABLE AFTER** | Yes — and dangerously so, which is the real risk: a partially-installed CLAY boots and looks fine. |
| **TEST** | Remove a subsystem's package from the set, install, boot, and assert the corresponding marker goes **red** rather than absent-and-ignored. |

---

## Cross-cutting conclusions

**A. The dangerous failures are the silent ones.** Rows 1, 2, 5, 6, 9 and 10 all fail loudly and
obviously — `die`, non-zero exit, a dirty filesystem. They are comparatively low risk because
they cannot be mistaken for success.

Rows 8, 11 and 12 are the opposite: the system **boots** while something is wrong. The real
defects found in this phase were of that kind, and every one was found only because a marker was
checked rather than assumed — including the two cases that were later retracted:

- `CLAY-WIFI-DAEMON-OK` from `pgrep`, while iwd was failing to initialise D-Bus — a genuine
  false pass, found and fixed
- A boot that "worked" while the system bus had no config file — a genuine false pass, found
  and fixed
- **Retracted:** 386 `Unknown symbol` errors "behind" 12 `CLAY-MOD-OK` lines. The error lines were
  real and are still intermittently emitted, but the modules loaded on every boot, so no false
  pass occurred here — only a marker whose stated rationale was untrue. Recorded rather than
  quietly deleted, because the reasoning error is the reusable part.

**The single most valuable thing this project has built is the habit of not believing a green
marker.** That habit, not any individual fix, is what makes the system measurable.

**B. The highest-value tests, in order, once work resumes:**

1. **Row 12 (partial installation).** It is the only test that would have caught all three
   defects above. Highest leverage by a wide margin.
2. **Row 8 (network loss).** Cheap, and it tests the property that matters most — that a
   degraded system is still a usable system.
3. **Row 2 (power loss).** The journal change is untested and is a correctness claim currently
   being made on faith.
4. **Rows 4/5/6/9.** Individually low-risk; cheap to batch into one pass.

**C. One precondition applies to every row.** No test in this matrix may be judged from the
serial console alone. The state must be read from the durable log disk, the marker must be read
from `/var/log/clay-boot.log` on the installed disk, and the filesystem verdict must come from
a host-side `e2fsck`. Anything less, and the test is capable of reporting PASS on a system that
is broken — which is precisely how the module defect survived.
