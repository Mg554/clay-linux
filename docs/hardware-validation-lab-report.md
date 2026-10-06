# Hardware Validation — Lab Inventory and Firmware Compatibility Finding

**Status: hardware validation BLOCKED for Wi-Fi. One P0-class firmware defect found by static
analysis. No stage of §1–§11 was executed on CLAY hardware.**

Governing rules: [`testing-principles.md`](testing-principles.md) §5 (simulated ≠ physical),
§1.4 (never confuse layers), §2.3 (exit status is not kernel success), §4 (missing evidence is
UNKNOWN).

Procedure being followed: [`hardware-validation-procedure.md`](hardware-validation-procedure.md).

---

## 1. Headline: physical hardware EXISTS, and CLAY cannot use it

This corrects the previous phase's premise. Physical hardware is present:

```
Network controller [0280]: Intel Corporation Centrino Advanced-N 6235 [8086:088e] (rev 24)
    Subsystem: Intel Corporation Centrino Advanced-N 6235 AGN [8086:4060]
    Kernel driver in use: iwlwifi
    PCI address 0000:03:00.0, interface wlo1, phy#0
Bluetooth: Intel Corp. Centrino Bluetooth Wireless Transceiver, USB 8087:07da, hci0
rfkill: phy0 Wireless LAN — not soft blocked, not hard blocked
```

**But it cannot be used for validation.** `wlo1` is the host's only internet uplink:

```
default via 192.168.0.1 dev wlo1 proto dhcp src 192.168.0.104 metric 600
enp0s25: <NO-CARRIER>            <- wired alternative: no cable
tailscale peers: all offline     <- overlay is not an exit path
/dev/kvm: present
```

PCI passthrough of `0000:03:00.0` would remove the host's sole route to the internet, cutting
this session's own connectivity and disrupting the other services on this shared host
(docker, immich, apache, tailscale). **That is not attempted, and it requires explicit
authorization from someone who owns the host.**

Bluetooth is USB and does **not** carry the uplink, so it is the one device that could
plausibly be passed through. It is not attempted either — a shared host's USB topology is not
mine to reshape, and detaching an adapter that may be in use is not a decision to make
unilaterally.

**Consequence:** stages 1–11 are `NOT TESTED` on physical hardware. See §6.

---

## 2. Finding: four of seventeen iwlwifi firmware families cannot load firmware

**This is the most significant result of the phase, and it is exactly the defect class that
QEMU structurally cannot find.**

### 2.1 The evidence chain, end to end

```
lab device      8086:088e rev 24, subsystem 8086:4060
   ↓ CLAY kernel drivers/net/wireless/intel/iwlwifi/pcie/drv.c:205
   IWL_PCI_DEVICE(0x088E, 0x4060, iwl6035_2agn_cfg)
   ↓ cfg/6000.c:211
   .name = "Intel(R) Centrino(R) Advanced-N 6235 AGN"      <- exact device name match
   ↓ cfg/6000.c:40-41  IWL6000_FW_PRE "iwlwifi-6000", IWL6000_UCODE_API_MAX 6
   driver REQUESTS  iwlwifi-6000-6.ucode
   ↓ CLAY ships
   iwlwifi-6000-4.ucode                                    <- step 4, not step 6
```

`iwlwifi` loads the highest API revision it supports and **does not fall back** to older
revisions — stated in `scripts/fetch-firmware.sh:19` and confirmed by the absence of any
fallback mechanism in `cfg/6000.c`. A step-4 blob cannot satisfy a driver asking for step 6.

The host corroborates the requirement independently: with kernel 7.2.4 the same device loads
`6000g2b-6.ucode` (`ethtool -i wlo1` → `firmware-version: 18.168.6.1 6000g2b-6.ucode`) — also a
step-6 blob.

### 2.2 Full compatibility matrix

Derived by reading `UCODE_API_MAX` and `FW_PRE` from CLAY's own kernel source and comparing
against the blobs CLAY ships. 17 families declare module firmware; **13 satisfied, 4 not**.

| Family | API_MAX | Driver requests | CLAY ships | Status |
|---|---|---|---|---|
| 100 | 5 | `iwlwifi-100-5.ucode` | 100-5 | OK |
| 1000 | 5 | `iwlwifi-1000-5.ucode` | 1000-5 | OK |
| 105 | 6 | `iwlwifi-105-6.ucode` | 105-6 | OK |
| 135 | 6 | `iwlwifi-135-6.ucode` | 135-6 | OK |
| 2000 | 6 | `iwlwifi-2000-6.ucode` | 2000-6 | OK |
| 2030 | 6 | `iwlwifi-2030-6.ucode` | 2030-6 | OK |
| 3168 | 29 | `iwlwifi-3168-29.ucode` | 3168-29 | OK |
| 5000 | 5 | `iwlwifi-5000-5.ucode` | 5000-5 | OK |
| 5150 | 2 | `iwlwifi-5150-2.ucode` | 5150-2 | OK |
| **6000** | **6** | **`iwlwifi-6000-6.ucode`** | **6000-4** | **MISMATCH** |
| 6050 | 5 | `iwlwifi-6050-5.ucode` | 6050-5 | OK |
| 7260 | 17 | `iwlwifi-7260-17.ucode` | 7260-17 | OK |
| 7265 | 17 | `iwlwifi-7265-17.ucode` | 7265-17 | OK |
| **7265D** | **29** | **`iwlwifi-7265D-29.ucode`** | **none** | **MISMATCH** |
| **8000C** | **36** | **`iwlwifi-8000C-36.ucode`** | **none** | **MISMATCH** |
| 8265 | 36 | `iwlwifi-8265-36.ucode` | 8265-36 | OK |
| **9000-pu-b0-jf-b0** | **46** | **`iwlwifi-9000-pu-b0-jf-b0-46.ucode`** | **none** | **MISMATCH** |

### 2.3 Root cause — two independent defects

**Defect A: the curation filter silently discards every modern firmware name.**

`scripts/fetch-firmware.sh:120` selects blobs with:

```python
m = re.match(r"iwlwifi-(\d+)-(\d+)\.ucode$", f)
```

The family component is `\d+` — digits only. Upstream renamed Intel firmware to descriptive
names containing letters and dashes (`6000g2b`, `7265D`, `8000C`, `9000-pu-b0-jf-b0`, `Qu`,
`bz`, `cc`, …). None of those match.

Measured against upstream `intel/iwlwifi` at CLAY's pinned tag `20260916`
(`git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git`, which
`fetch-firmware.sh:47` names as its source):

```
upstream .ucode files at this tag : 190
matched by the curation regex     : 18
SILENTLY DROPPED                  : 172
```

Including, among 172: `iwlwifi-6000g2a-6.ucode`, **`iwlwifi-6000g2b-6.ucode`**,
`iwlwifi-7265D-29.ucode`, `iwlwifi-8000C-36.ucode`, `iwlwifi-9000-pu-b0-jf-b0-46.ucode` — that
is, precisely the blobs the four MISMATCHed families need.

The filter reports success. `fetch-firmware.sh:132` prints `iwlwifi: 190 upstream files -> 18
kept`, which reads like healthy curation of a 5× reduction. Nothing reports that 172 files were
discarded because the regex could not name them.

**Defect B: version skew between the pinned firmware revision and the kernel.**

For the 6000 family, the kernel asks for the legacy name `iwlwifi-6000-6.ucode`. That file does
**not exist** upstream at `20260916` — upstream ships `6000-4` plus the renamed `6000g2a-6` /
`6000g2b-6`. So this family is unsatisfiable by *any* blob in the pinned revision, and no
change to the regex alone would fix it. CLAY's kernel (6.12.110) predates the rename; CLAY's
firmware pin postdates it.

### 2.4 Why no existing validation caught this

`CLAY-FW-NONE-MISSING` reports firmware requests. On a machine with no radio, **no firmware
request ever occurs**, so the check observes zero requests and passes. It is structurally
incapable of detecting a missing blob.

This is [`testing-principles.md`](testing-principles.md) §4.1 in production code: absence of
evidence reported as success. The firmware validation asserts "no *pending* request", not "the
required blob is *present*" — and a blob that is absent can never produce a request.

**The corrected check** would compare, for every firmware family the kernel can request, the
filename the kernel derives against the filename the image provides — i.e. the matrix in §2.2.
That is computable statically, needs no hardware, and would have caught this before a laptop
ever reached the bench.

### 2.5 Proposed change — NOT implemented

Per the change-control sequence, stated before any modification:

| | |
|---|---|
| **Observed problem** | 4 of 17 iwlwifi families have no usable blob; the lab's own device is one of them |
| **Contract violated** | For every firmware family the kernel supports, the image must provide the blob the kernel requests |
| **Evidence** | §2.1 chain, §2.2 matrix, §2.3 upstream listing |
| **Proposed change** | (a) Derive required filenames from the kernel source rather than pattern-matching upstream names; (b) repin linux-firmware to a revision consistent with kernel 6.12.110, or bump the kernel past the rename; (c) add the §2.2 matrix check to the build as a gate |
| **Falsifiable test** | Matrix reports 17/17 satisfied; a deliberately removed blob must make the gate FAIL |
| **Baseline** | Current state recorded above: 13/17 |
| **Rollback** | `fetch-firmware.sh` and the pin are single files; revert restores the current behaviour |

Not implemented. It is a firmware and build change requiring authorization, and it needs the
hardware question in §1 resolved to be validated end to end.

---

## 3. Secondary finding: three PCI drivers have no alias table

| Module | PCI aliases | Consequence |
|---|---|---|
| `ath10k_pci.ko` | 9 | fine |
| `ath11k_pci.ko` | 3 | fine |
| `mt7921e.ko` | 6 | fine |
| **`iwlwifi.ko`** | **0** | no autoload |
| **`rtw88_pci.ko`** | **0** | no autoload |
| **`rtw89_pci.ko`** | **0** | no autoload |

Verified by `modinfo` with a positive control (`efivarfs.ko`=1, `xt_addrtype.ko`=2 report
aliases, so alias reading works) and by `strings` on the `.ko` itself, so this is a property of
the modules rather than a measurement artifact.

**Scope, stated precisely.** This does **not** block boot-time binding: `rc.boot` explicitly
`modprobe`s every required driver, and the PCI core matches already-enumerated devices against
a newly registered driver. A device present at boot therefore binds. What it prevents is
**autoload** — a device appearing after the modprobe loop (hotplug, resume, a radio enabled
later) finds no driver, because the PCI subsystem has no alias to call `request_module()` with.

For hardware validation this is directly relevant: a lab test that boots with the radio present
would pass, while a suspend/resume or USB-reinsert test would fail. It should be recorded
against those stages specifically.

---

## 4. Positive results from the lab device (simulated only)

Recorded because they are real measurements, with their scope stated so they cannot be
inflated:

- **CLAY's kernel supports the lab device.** `drv.c:205` matches the device *and its subsystem
  ID* exactly, and the config's own name string is `Intel(R) Centrino(R) Advanced-N 6235 AGN`.
  This is static compatibility, **not** a runtime demonstration.
- **`iwlwifi.ko` ships** and passes the module contract.
- **27 iwlwifi blobs** are installed in the image.

All three are `PASS` for *"CLAY contains the pieces"*, and `UNKNOWN` for *"CLAY uses them"*,
because nothing has run on the hardware.

---

## 5. Test-infrastructure notes

| Observation | Classification |
|---|---|
| A GitHub API query returned `Not Found` for tag `20260916` | **My error, not a finding.** CLAY's upstream is `git.kernel.org` (§2.3); GitHub does not mirror it. The correct source was queried and the tag is real |
| `modinfo` reported 0 aliases for `iwlwifi.ko` | Real, after positive control (§3) |
| `lspci` total count rendered but the inventory listing did not | Cosmetic rig gap; the *assertion* used was the match query, unaffected |

---

## 6. Hardware matrix — all stages `NOT TESTED`

| # | Stage | Result | Why |
|---|---|---|---|
| 1 | PCI/USB device enumeration | **NOT TESTED** | Device must be inside a CLAY guest; requires passthrough of the host's only uplink |
| 2 | Driver binding | **NOT TESTED** | Same. Static compatibility suggests support (§4) but that is not binding |
| 3 | Firmware request/loading | **NOT TESTED** — and statically predicted to **FAIL** for this device (§2) | Same |
| 4 | Device registration | **NOT TESTED** | Same |
| 5 | Wireless interface creation | **NOT TESTED** | Same |
| 6 | `iwd` initialisation | **NOT TESTED** | Same |
| 7 | Scan | **NOT TESTED** | Same |
| 8 | Authentication | **NOT TESTED** | Same |
| 9 | Association | **NOT TESTED** | Same |
| 10 | DHCP | **NOT TESTED** | Same |
| 11 | Sustained traffic | **NOT TESTED** | Same |

**0 of 11 stages executed.** No stage may be reported otherwise, and no QEMU result may be
substituted for one.

### What would unblock it

Any one of:

1. **Authorization** to detach `wlo1` from this host for the duration of a test, with a wired
   or other uplink established first. Requires the host owner.
2. **A second machine** — laptop or desktop — on which CLAY is installed natively. This is the
   cleanest option and needs no change to any host's connectivity.
3. **A USB Wi-Fi adapter** on a machine with an independent uplink, passed through or used
   natively. Cheapest path to a second driver family.

Option 2 or 3 is strongly preferred: option 1 makes the lab's only network path dependent on a
test not failing.

---

## 7. Exit criteria

| Criterion | State |
|---|---|
| Hardware validation plan exists | **MET** — [`hardware-validation-procedure.md`](hardware-validation-procedure.md) |
| At least one real hardware target identified | **MET** — §1; two devices enumerated |
| Stages defined with independent falsifiable evidence | **MET** — procedure §3 |
| **A physical run performed** | **NOT MET** — §6, blocked by uplink dependency |
| Module loading remains green | **MET** — unchanged, 12/12 across 10 boots |
| Diagnostic storm classified | **MET** — [`diagnostic-error-storm.md`](diagnostic-error-storm.md) |
| Signature verification design complete | **MET**, and now **empirically tested** — see [`security-remediation-design.md`](security-remediation-design.md) §1 |
| Privilege architecture documented and measured | **MET** — same document §2 |
| Stale repository tree resolved | **MET** — [`repo-hygiene.md`](repo-hygiene.md) |
| Testing principles committed as project documentation | **MET** — [`testing-principles.md`](testing-principles.md) |

**The only unmet criterion is the physical run, and it is blocked by an evidenced environmental
constraint rather than by a CLAY defect.** The firmware defect in §2 is a CLAY defect, but it is
found and diagnosed; it is not what is blocking the bench.