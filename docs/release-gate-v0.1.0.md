# v0.1.0 Release Gate — Evidence Record

**Decision: RELEASE BLOCKED.** Blocking causes are listed in §2. Governing rules:
[`testing-principles.md`](testing-principles.md). No rule in it was weakened, bypassed or
restated here.

Gate instructions: §4 baseline, §6 remediation feasibility, §7 evidence, §9 build integrity,
§11 preflight, §16 reproducibility.

---

## 1. Baseline (§4)

```text
branch    main
commit    a0073197c966b3928db3713a947e4482a1dcea31
describe  v0.2.0-52-ga007319
tags      v0.1.0  v0.2.0
tree      clean
host      x86_64, 4 cores, 3769 MB total, swap 5653 MB (4016 used)
```

**The premise of this gate is contradicted by the repository.** `v0.1.0` is not a release that
is being approached — it was tagged on **2026-09-20** at `a73581a`, and `v0.2.0` on **2026-09-30**
at `6107e91`. Both are annotated tags on `origin`
(`https://github.com/Mg554/clay-linux.git`). HEAD is **90 commits past `v0.1.0`** and **52 past
`v0.2.0`**.

So the tree cannot be released *as* v0.1.0 without either moving an existing published tag or
inventing a version number the project has not used. That is a release-identity decision, not an
engineering one, and it is not mine to make. The `v0.1.0` tag message already claims a completed
release ("all 19 steps green", "11/11 PASS", "31 .clay packages"). The tree now holds **146**
packages. The tag and the tree describe different systems.

Recorded as **UNKNOWN** (§2, blocker 4): which version identifier this tree should carry.

## 2. Blockers

| # | Blocker | Class |
|---|---|---|
| 1 | The only candidate image ships a **stale** `iwlwifi.ko` with 0 PCI aliases | correctness + integrity |
| 2 | No Intel Wi-Fi implementation module is shipped, so no Intel device can work | correctness |
| 3 | `CONFIG_IWLDVM` unset ⇒ the lab device `8086:088e` is unsupported at any build state | correctness |
| 4 | Release identity contradicts the existing published `v0.1.0`/`v0.2.0` tags | release integrity |

Blockers 1 and 2 are **stale artifacts**, not source defects. That distinction is the main
finding of this gate.

## 3. Build integrity (§9) — the chain is broken at package → image

Walking `source → config → build → installed modules → package → image → root`:

```text
build-tree iwlwifi.ko   Oct  6 17:27   1,017,760 B   291 alias=pci lines
shipped   iwlwifi.ko   Oct  3 21:57     868,672 B     0 alias=pci lines
kernel-modules .clay   Oct  3 21:59     (contains the Oct 3 module)
```

The shipped `.ko` **predates both fixes** it should contain:

```text
dbf0366  2026-10-06 15:38  fix(modules): IWLMVM was misspelled
e4e4194  2026-10-06 16:55  fix(build): the object gate named an IWLDVM object
```

Measured directly in `clay.img` partition 2 (extracted, read with `debugfs`):

```text
modules.alias lines    134
ath10k_pci   (control)   9
ath11k_pci               3
mt7921e                  6
iwlwifi                  0
Intel v00008086d         0
modules.dep:  iwlwifi.ko:      (no dependencies)
             iwlmvm.ko:       (absent from the image entirely)
```

`iwlwifi.ko` in the image has `__mod_pci__iwl_hw_card_ids_device_table` but **zero `alias=` lines
in `.modinfo`** — the table symbol exists, modpost emitted nothing. That is the defect signature,
and it is an artifact of the Oct 3 build, not of the current source.

**The current build tree does not have this defect.** Rebuilt metadata from the tree alone:

```text
modules.alias lines    425
Intel v00008086d      291
iwlwifi               291
ath10k_pci (control)    9
modules.dep: iwlmvm.ko: .../iwlwifi.ko     <- dependency chain correct
modinfo iwlwifi.ko: depends= (none), vermagic 6.12.110 SMP preempt mod_unload
modinfo iwlmvm.ko : vermagic 6.12.110 SMP preempt mod_unload
```

**Conclusion:** for **modern** Intel devices the source-level fix is already in the tree and
simply was never packaged. No source change is needed for them.

## 4. The lab device is a genuine, separate gap

```text
CONFIG_IWLDVM : not set
cfg/6000.o    : ABSENT       (an IWLDVM object)
cfg/7000.o    : PRESENT      (an IWLMVM object)
088e in built .ko aliases: 0
```

The 291 aliases cover 6th-gen-and-later only. `8086:088e / 8086:4060` is a 2013 Centrino
Advanced-N 6235 and resolves through `IWL6030_FW_PRE` → `cfg/6000.o`, which the current config
does not build. This matches the trace in [`pci-alias-contract-trace.md`](pci-alias-contract-trace.md):
enabling the option is expected to add 153 legacy IDs while retaining the 291 modern ones.

## 5. Falsifiability (§7.4)

Positive and negative controls were both exercised, on **copies only**; the production kernel and
package were never modified.

```text
POSITIVE  current build tree      -> iwlwifi.ko carries 291 aliases      PASS
NEGATIVE  aliases stripped (copy) -> census reports 0 / vacuous          FAIL  (correct)
          positive controls still pass on the negative copy (9, 3, 6)
          => the FAIL is caused by the removal, not by a broken rig
```

## 6. Two verifier FAILs are harness artifacts, not product defects

Both were traced rather than accepted.

**`modpost emits one alias per table entry` — FAIL.** Section D runs `scripts/mod/modpost` on
`drv.o` in isolation. Run by hand:

```text
ath10k/pci.o  -> exit 0,  9 MODULE_ALIAS
iwlwifi/drv.o -> exit 1, "ERROR: modpost: missing MODULE_LICENSE() in drv.o", 0 MODULE_ALIAS
```

`drv.o` has no `license=` in its `.modinfo`, so modpost aborts before emitting aliases. The 291
aliases in the linked `.ko` come from the real build. The check's premise — that a standalone
`drv.o` reproduces the linked result — does not hold for this object.

**`the build asserts iwlwifi cfg objects were compiled` — FAIL.** Accurate: no such gate exists in
`scripts/chroot-build-kernel.sh`. It is a genuine gap in the build's self-verification, recorded as
a **known limitation**, not a product defect. The objects it would assert do exist (8 of them).

With a correct module tree the verifier reports **33 passed / 2 failed / 2 skipped**, versus
**33/3/2** against the shipped package — the third FAIL was the vacuous-census guard, correctly
firing because that tree had no modules.

## 7. Preflight (§11) — measured, not weakened

```text
MemAvailable 744 MB | guest 384 MB | headroom 512 MB | required 896 MB -> REFUSES
B1 = NOT EXECUTED (ENVIRONMENTAL BLOCKER)
```

## 8. Unchanged and re-verified

```text
verify-firmware-curation       18 passed / 0 failed / 0 skipped
verify-firmware-device-trace  26 passed / 0 failed
verify-package-signatures      EXIT 0 (rejection is the signature, not the repack)
verify-privilege-model        EXIT 0 (plaintext absent; no-password path LOCKED, rc=9)
scripts/check-docs.py         PASS (39 files, 83 links)
live daemon privilege         SKIP -- needs --live; SKIP is not PASS
diagnostic storm              UNKNOWN -- unchanged, not suppressed
physical Wi-Fi stages 1-11    NOT TESTED -- host uplink topology unchanged
```

## 9. What would unblock the gate

1. Rebuild the kernel modules and regenerate `kernel-modules`, then `mkunion` — this alone should
   deliver the 291 modern aliases and `iwlmvm.ko` into the image.
2. Decide `CONFIG_IWLDVM` on the evidence already gathered, then rebuild the same way for the
   legacy 153 IDs.
3. Add the missing cfg-object build gate.
4. Settle the version identifier against the existing published tags.
5. Re-run B1 when the host passes preflight, and run `--live` against a booted system.

Items 1–3 require a kernel build, a `modules_install` and a package+image rebuild. All of that
needs **root** (the build is chroot-based) and the tree already shows **0 `.ko` in `modroot`**, so
it was not performed here. A refusal is an environmental result, not a product one.