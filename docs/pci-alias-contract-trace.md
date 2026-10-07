# PCI Alias Contract Trace — Evidence Record

**Outcome: C — evidence is sufficient to identify the cause, and it shows
`CONFIG_IWLDVM` alone is NOT the correct minimal fix.** No kernel change applied.

Governing rules: [`testing-principles.md`](../testing-principles.md) §1 (assert the contract),
§2.3, §4. Phase instructions §3, §4, §5, §18.

---

## 1. Evidence record (§4 required format)

```
CURRENT CONFIG       CONFIG_IWLWIFI=m  CONFIG_IWLMVM=m  CONFIG_IWLDVM not set
                     MAC80211=y  CFG80211=y
DEVICE               Intel Centrino Advanced-N 6235, PCI 8086:088e rev 24,
                     subsystem 8086:4060, bus 0000:03:00.0
DRIVER               iwlwifi (PCI glue + cfg tables) + iwlmvm/iwldvm (implementation)
SOURCE TABLE         pcie/drv.c:205  {IWL_PCI_DEVICE(0x088E, 0x4060, iwl6035_2agn_cfg)}
CONFIG GUARD         pcie/drv.c:37  #if IS_ENABLED(CONFIG_IWLDVM) ... :224 #endif
                     Makefile:12     iwlwifi-$(CONFIG_IWLDVM) += cfg/6000.o
                     Kconfig         config IWLDVM / tristate / depends on MAC80211
EXPECTED ALIAS       pci:v00008086D0000088Esv000000004060sd000000004060bc02sc02i00
CURRENT ALIAS         0  (verified against the SHIPPED .ko, positive control
                        ath10k_pci=9 / ath11k_pci=3 / mt7921e=6)
EXPECTED BINDING PATH PCI modalias -> modules.alias -> request_module("pci:v00008086D...")
                     -> autoload iwlwifi.ko -> iwl_pci_probe -> cfg->trans -> impl module
COMPATIBILITY IMPACT see §4 — enabling the option also builds a second module, and the
                     implementation modules are not currently shipped at all
```

## 2. The seven questions (§3), answered

**1. Which source table owns it.** `pcie/drv.c:205`, inside `iwl_hw_card_ids[]`. The entry sets
`.driver_data = _ASSIGN_CFG(iwl6035_2agn_cfg)` — a tagged pointer, not a call.

**2. Which driver owns that table.** `iwlwifi`. Verified: the PCI table lives in
`drivers/net/wireless/intel/iwlwifi/pcie/drv.c`; the probe is `iwl_pci_probe` (`:1412`), bound
at `:1738`.

**3. Which Kconfig option controls it.** `CONFIG_IWLDVM`. The entire legacy table is wrapped by
`#if IS_ENABLED(CONFIG_IWLDVM)` (`:37`–`:224`). Not inferred from the name — read from the guard
that actually encloses the entry.

**4. Whether enabling changes only alias generation — NO. This is the decisive answer.**
Enabling `CONFIG_IWLDVM` does three things, only the first of which is alias generation:

| Effect | Mechanism |
|---|---|
| Legacy table compiled → aliases appear | `iwlwifi-$(CONFIG_IWLDVM) += cfg/1000.o cfg/2000.o cfg/5000.o cfg/6000.o` |
| A **second module is built** | `dvm/Makefile: obj-$(CONFIG_IWLDVM) += iwldvm.o` → `iwldvm.ko` |
| 153 legacy device IDs become supported | counted `IWL_PCI_DEVICE` entries in the `IWLDVM` block |

**5. Whether the resulting driver stays compatible with CLAY's config — yes, and additively.**
`Kconfig` declares `IWLDVM` and `IWLMVM` as two independent `tristate` options, **not** a
`choice`. Both Makefile lines append to the same `iwlwifi-m` variable. So enabling `IWLDVM` is
expected to *add* 153 legacy IDs while retaining the 291 modern ones — verified by counting entries
per gate. `IWLDVM` `depends on MAC80211`, which is `=y`.

**6. Whether it introduces extra support or dependencies.** Extra *hardware support* — that is the
point. No new package dependency: it is a Kconfig symbol in the tree already being built.

**7. Whether it is required for the stated target.** CLAY's stated target is x86_64 laptops with
Intel Wi-Fi; this device is an Intel Wi-Fi laptop part. So yes — for *this* device. Note it is a
2013-era AGN, so a decision to support it is a product-support decision, not only a build fix.

## 3. Why the alias fix alone would be wrong

While tracing question 4, a **second, independent defect** surfaced. It is not about aliases.

```
iwlwifi.ko      1,017,760 bytes   defines   0 MVM/DVM implementation symbols
mvm/iwlmvm.ko   1,169,744 bytes   defines 1521 MVM/DVM implementation symbols
```

`iwlwifi.ko` is the PCI glue, the cfg tables and the trans dispatch. The actual driver lives in
`iwlmvm.ko` (MVM) or `iwldvm.ko` (DVM). And in the shipped image:

```
iwlmvm.ko shipped:  0 of 59 modules
modules.dep:        kernel/.../iwlwifi.ko:      <- no dependencies
modules.alias:      0 Intel alias lines
```

`make modules_install` installs modules unfiltered, and `iwlmvm.ko` exists in the build tree, so
its absence from the package is a **stale-artifact** problem — the kernel was recompiled after the
`IWLMVM` object-gate fix, but `modules_install` and the `kernel-modules` package were never
re-run. This is the same class of gap as Defect A: the *script* was fixed, the *artifact* was not
rebuilt.

**Consequence.** Today CLAY cannot drive **any** Intel Wi-Fi device: there are no aliases to
autoload from, and no implementation module to probe with even if `modprobe` is forced.

**Why this changes the answer to §4.** Enabling `CONFIG_IWLDVM` would make the legacy IDs appear
in `modules.alias`, and would additionally build `iwldvm.ko`. Shipping the aliases *without*
shipping `iwldvm.ko` would be **worse than the current state**: a device would bind to a driver
that cannot function, turning a clean "no driver for this device" into a runtime failure with no
useful message. That is the same failure shape as the retired `CLAY-MOD-OK` — a subsystem
appearing healthy while broken.

So the correct remediation is **config + module packaging**, not config alone:

| # | Change | Layer |
|---|---|---|
| 1 | request `CONFIG_IWLDVM` in the kernel config | config |
| 2 | add `IWLDVM` to the object gate beside `IWLMVM` | build |
| 3 | repack `kernel-modules` so `iwldvm.ko` **and** `iwlmvm.ko` ship | packaging |
| 4 | extend the package assertion (currently 9 driver names) to cover implementation modules | gate |

## 4. Why this was not applied

Applying it requires a kernel recompile, `modules_install`, a `kernel-modules` repack and an
image rebuild — and **none of it can be validated on this host right now**:
`build/phase2-native/modroot` currently holds **0 `.ko` files**, so
`scripts/verify-pci-aliases.sh` has no tree to inspect and correctly refuses to interpret zeros
without a positive control.

Per §18 (`aliases remain absent after the minimal fix`, `test harness produces empty/stale
evidence`) and §5 (the patch must be narrowly attributable), making three stacked changes across
config, build and packaging while unable to read a single resulting alias would be exactly the
speculative stacking the phase forbids.

**The evidence is recorded; the fix is specified; it is not applied.** What remains owed is the
build-and-verify pass, which needs the module tree.

## 5. Test design, ready to run when the tree exists

**Positive control:** `ath10k_pci.ko` must report ≥1 alias (proves alias reading works).

**Target assertion:** `iwlwifi.ko` must report the device's alias
`pci:v00008086D0000088Esv000000004060...`, and `modinfo -F firmware iwlwifi.ko` must include
`iwlwifi-6000g2b-6.ucode`.

**Negative control (falsifiable, isolated):** operate on a **copy** of the module tree, not the
production kernel. Delete the alias lines for `0000088E` from the copy's `modules.alias`, re-run
depmod, and require the census to report FAIL. A test that cannot be made to fail is not a test.

**Automatic-binding contract (the actual defect, not `modprobe`):** `modprobe iwlwifi` bypasses
the path being repaired. The real assertion is that `modules.alias` + the PCI core's
`request_module("pci:v...")` resolve to `iwlwifi.ko`. With no radio present, this is validated
offline against the generated metadata and **actual silicon binding stays `UNKNOWN`** — per §8,
fixture validation is not physical validation.

## 6. Files

Read only. No file in this phase was modified.