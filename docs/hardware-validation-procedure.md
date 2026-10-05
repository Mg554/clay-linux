# CLAY Physical Hardware Validation Procedure

**Status:** procedure defined. **No hardware run has been performed.** Every stage below is
`NOT TESTED` on physical hardware.

Governing rules: [`testing-principles.md`](testing-principles.md) §5 (simulated ≠ physical),
§2 (readiness is asked, not inferred), §3 (every marker needs a failure path).

---

## 1. What QEMU established, and what it cannot

| Established in QEMU | Evidence |
|---|---|
| Module loading | 12/12 modules with all declared dependencies, 9 of 9 clean boots |
| Firmware presence | 444 blobs + `regulatory.db`; `CLAY-FW-NONE-MISSING` |
| `iwd` daemon | Claims `net.connman.iwd` on the system bus |
| Kernel/userspace ABI | `vermagic` matches exactly; no mismatch |
| Installed disk boots | Standalone cold boot, graphical session, zero WARNs |

| Cannot be established in QEMU | Why |
|---|---|
| Radio enumeration | QEMU exposes **no** wireless device |
| Firmware/device match | No device to match against |
| Association, DHCP, traffic | Requires a radio and an AP |
| Bluetooth, GPU, audio, USB, NVMe, suspend, power | No such hardware is passed through |

Current status, stated precisely:

```
module loading       PASS
firmware presence    PASS
iwd daemon           PASS
physical radio       UNKNOWN      <- no device exists in QEMU
association          UNKNOWN
firmware/device      UNKNOWN
DHCP                 UNKNOWN
real traffic         UNKNOWN
```

`CLAY-WIFI-NONE: no wireless interface present` is **correct and expected**. It is evidence that
detection logic works and the absence is environmental. It is **not** evidence that Wi-Fi works,
and it must never be reported as such.

---

## 2. Why the stages are separate

Each stage below is a distinct claim with its own evidence. Collapsing them is how "ping
succeeded" becomes a Wi-Fi validation claim when it is only stage 10.

The failure mode this prevents is specific and has already occurred once on this project: a
subsystem reported healthy while broken. Each stage therefore has **one falsifiable assertion**,
and a stage that cannot be observed is recorded `UNKNOWN` rather than assumed.

**Rule for every stage:** record the exact command, its output, and its exit status, into the
durable log. If a stage's evidence cannot be captured, that stage is `UNKNOWN` — it does not
inherit the previous stage's result.

---

## 3. The eleven stages

Target driver family: **one per family** (Intel, Qualcomm ath10k, Qualcomm ath11k, MediaTek,
Realtek rtw88, Realtek rtw89). Each has a distinct dependency chain and firmware layout, so one
device cannot stand in for another. Note `MT7921E` has **no upstream firmware at all** and can
never work — that is a hardware fact, not a module defect, and it is excluded from the pass
criteria rather than expected to fail.

### Stage 1 — PCI/USB device enumeration
**Claim:** the kernel enumerates the device.
```sh
lspci -nn | grep -iE 'qualcomm|atheros|mediatek|realtek|intel'     # USB: lsusb
dmesg | grep -iE 'pci.*[0-9a-f]{4}:.*(ath|mt79|rtw|iwl)'
```
**PASS** device present with a vendor:device ID. **FAIL** absent from the bus. **UNKNOWN**
`lspci` unavailable or bus enumeration failed.
*Falsifier:* a device known to be physically seated must appear. An empty bus on a known-present
device is a firmware/bus failure, not a driver one.

### Stage 2 — Kernel driver binding
**Claim:** the driver claimed the device.
```sh
ls -l /sys/bus/pci/drivers/ath10k_pci/          # the bound device appears here
readlink /sys/bus/pci/devices/0000:03:00.0/driver
dmesg | grep -iE 'ath10k_pci.*(pci|probe)'
```
**PASS** the device's `driver` symlink resolves to the expected driver. **FAIL** device present,
no driver bound. **UNKNOWN** symlink absent and probe output unavailable.
*Falsifier:* stage 1 PASS + stage 2 FAIL localises the fault to the driver, not the hardware.

### Stage 3 — Firmware request and loading
**Claim:** the firmware blob was requested and accepted.
```sh
dmesg | grep -iE 'firmware'                    # Direct firmware load for ...
ls /lib/firmware/<vendor>/                       # the blob is actually present
dmesg | grep -iE 'Direct firmware load.*(-22|failed)'   # -22 = ENOENT
```
**PASS** firmware load succeeded with no error, **and** the blob is present on disk.
**FAIL** any `Direct firmware load ... failed` / `-22`. **UNKNOWN** firmware subsystem produced
no output at all.
*Falsifier:* this is the stage that separates "the driver is missing" from "the blob is missing".
They produce identical symptoms at stage 2 and require completely different fixes.
**Note:** the 444-blob count and `regulatory.db` presence from QEMU do **not** satisfy this stage.
Presence in the image is not a load attempt on real silicon.

### Stage 4 — Device registration
**Claim:** the driver created its netdev/PHY objects.
```sh
iw dev                                              # PHYs and interfaces
ip -o link show | grep -vE 'lo|eth0|eth1'
ls /sys/class/net/
```
**PASS** a wireless PHY and interface exist. **FAIL** stages 1–3 PASS but no PHY — the classic
"loaded but registered nothing" case, usually a firmware problem. **UNKNOWN** `iw` unavailable.
*Falsifier:* a loaded module with no interface is precisely what the module-loading work could
**not** have detected, because QEMU has no radio. This stage is the first that can fail for real.

### Stage 5 — Wireless interface creation
**Claim:** the interface is usable and not administratively down.
```sh
ip link show wlan0
iw dev wlan0 info
ip link set wlan0 up; ip link show wlan0        # expect UP, not DOWN/NO-CARRIER
```
**PASS** interface exists, is `UP`, and reports a type. **FAIL** present but permanently
`NO-CARRIER`. **UNKNOWN** no interface from stage 4.
*Falsifier:* an interface stuck `NO-CARRIER` with firmware loaded indicates RF or regulatory
failure — a hardware problem no QEMU run can produce.

### Stage 6 — `iwd` initialisation
**Claim:** the supervisor is serving, verified against the bus rather than a PID.
```sh
dbus-send --system --print-reply --dest=org.freedesktop.DBus \\
    /org/freedesktop/DBus org.freedesktop.DBus.ListNames | grep net.connman.iwd
iwctl
```
**PASS** `net.connman.iwd` present in the name list **and** `iwctl` reaches the daemon.
**FAIL** daemon absent from the bus. **UNKNOWN** bus unreachable, which is a *different* failure
and must not be recorded as an `iwd` failure.
*Falsifier:* `pgrep -x iwd` is **not** acceptable here. It was the project's original mistake —
a PID proves a process exists, not that it initialised. This stage exists to prevent its return.

### Stage 7 — Scan
**Claim:** the radio receives and decodes beacon frames.
```sh
iw dev wlan0 scan | grep -E '^BSS |SSID:|signal:'
iw dev wlan0 scan | grep -c '^BSS '
```
**PASS** one or more BSS entries with SSID and signal. **FAIL** zero BSS after a scan completes
without error. **UNKNOWN** scan failed with an error distinct from "no results".
*Falsifier:* must distinguish *"scanned and found nothing"* (RF problem) from *"scan never
completed"* (driver problem). Both look like "no networks" to a casual reader.

### Stage 8 — Authentication
**Claim:** the radio completes the cryptographic handshake.
```sh
iw dev wlan0 scan | grep -E 'RSN:|WPA:'        # confirm the AP uses a supported method
iwctl -- passphrase <ssid> <pass>               # do NOT log the passphrase
```
**PASS** the association reaches the authenticated state without a handshake failure. **FAIL**
`Authentication handshake failed`, or the AP's method is unsupported. **UNKNOWN** cannot
determine which security methods the AP offers.
*Falsifier:* an AP that supports WPA3 only will fail against a driver without SAE. That is a
compatibility finding, not a regression, and must be recorded as such.

### Stage 9 — Association
**Claim:** the interface is associated with the AP.
```sh
iw dev wlan0 link
iw dev wlan0 station dump | head
```
**PASS** `iw link` reports `Connected to <bssid>` and `station dump` lists the AP.
**FAIL** authenticated but not associated, or the link drops repeatedly. **UNKNOWN** stage 8 did
not complete.
*Falsifier:* authentication and association are separate states and are checked separately
because they fail for different reasons.

### Stage 10 — DHCP
**Claim:** the interface obtains a lease.
```sh
ip -4 addr show wlan0 | grep inet
ip route show default
udhcpc -i wlan0 -n -q                          # or dhcpcd, if that is what CLAY uses
```
**PASS** an IPv4 address and a default route via `wlan0`. **FAIL** association holds but no lease
after DHCP retries — DHCP server unreachable, or the AP uses a captive portal. **UNKNOWN** no
`dhcpcd`/`udhcpc` available in the image.
*Falsifier:* a lease alone does **not** prove forwarding works. `ping` to the gateway, then to
the AP's LAN, then off-subnet — each is separate evidence.

### Stage 11 — Actual network traffic
**Claim:** the radio carries real data. **This is the only stage that validates Wi-Fi.**
```sh
ping -c 20 -i 0.5 <gateway>                   # RF/L2 path
ping -c 20 <off-subnet-host>                   # L3 routing
curl -o /dev/null -w '%{speed_download}\n' http://<large-known-file>   # sustained throughput
```
**PASS** all three succeed and throughput is **stable across repeated samples**. **FAIL** any
times out or throughput collapses under load. **UNKNOWN** throughput not measurable — do not
substitute a single `ping` for a transfer.
*Falsifier, and the reason this stage exists at all:* **`ping` succeeded is not Wi-Fi validated.**
A ping exercises a handful of small packets; it does not exercise rate control, aggregation,
power saving, or a long transfer. A link that passes stage 10 can still fail stage 11 under
load — which is exactly the class of bug that QEMU could never have found, and the class that
users actually notice.

---

## 4. Recording format

Per device, per boot, into the durable log (never the console alone — see
[`testing-principles.md`](testing-principles.md) §8.2):

```
HW <device> <family> stage=<n> result=<PASS|FAIL|UNKNOWN|NOT_APPLICABLE>
HW <device> <family> cmd="<exact command>"
HW <device> <family> rc=<exit status>
HW <device> <family> evidence="<verbatim output, verbatim error, kernel lines>"
HW <device> <family> timestamp=<monotonic uptime>
HW <device> <family> simulated=no
```

`simulated=no` is mandatory on every physical line, and `simulated=yes` on every QEMU line, so
the two can never be silently merged in a summary.

## 5. Failure-path verification

Before trusting a PASS, confirm the check can report FAIL: run it against a device or AP
condition known to be absent. A stage whose check cannot fail has not been tested
([`testing-principles.md`](testing-principles.md) §3.2).

## 6. Hardware targets

**Minimum viable target — one laptop, one AP, one USB adapter.** A single machine with built-in
Wi-Fi is sufficient for stages 1–11 on that family; a USB adapter is the cheapest way to add a
second family.

**Preferred:** at least two machines, so a failed flash can be recovered. A wired network is
mandatory for recovery, and its absence is how a failed validation becomes a bricked laptop.

**AP requirements:** WPA2-PSK minimum; a WPA3-only or WPA2/WPA3-transition AP is valuable
precisely because it is expected to expose compatibility limits.

**Coverage order, cheapest first:**

| Priority | Family | Rationale |
|---|---|---|
| 1 | Intel `iwlwifi` | Most common in laptops; large firmware payload — validates stage 3 properly |
| 2 | Realtek `rtw88` | Very common; `rtw88_core` dependency chain |
| 3 | Qualcomm `ath10k` | Different firmware layout entirely |
| 4 | Qualcomm `ath11k` | Needs `mhi` — the most different chain |
| 5 | Realtek `rtw89` | Newest chain |
| — | MediaTek `mt7921e` | **Excluded**: no upstream firmware exists; cannot pass |

## 7. Explicitly out of scope

No hardware-specific workaround will be written until a failure is observed on real hardware and
reproduced in a lab. Guessing at device quirks from datasheets produces firmware-blob piles with
no explanation attached — and this project has already lost time to a defect inferred from a
misread symptom rather than measured.

## 8. Status

| Exit criterion | State |
|---|---|
| Physical hardware validation plan exists | **MET** — this document |
| At least one real hardware target identified | **MET** — §6 |
| Stages defined with independent, falsifiable evidence | **MET** — §3 |
| A physical run performed | **NOT MET** — requires hardware |
| Stages 1–11 on real silicon | **UNKNOWN** — all `NOT TESTED` |

**Hardware validation cannot begin until a machine and an AP are available.** No stage above may
be reported otherwise, and no QEMU result may be substituted for one.
