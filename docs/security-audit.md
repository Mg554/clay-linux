# CLAY Exploratory Security Audit

Status: **AUDIT ONLY — NOTHING IN THIS DOCUMENT HAS BEEN CHANGED.**
Generated: 2026-10-05

No remediation has been applied. Every item below is a finding awaiting a decision. Fixing
security items in the same pass that discovers them is how a distribution ends up with
hardening that is neither reviewed nor understood.

## Executive summary


> **Governing document.** This document does not restate the project's testing rules; they live
> in one place and are enforced from there: [`docs/testing-principles.md`](testing-principles.md).
> If anything below appears to state a testing rule differently, that is a defect in this file —
> report it rather than following the local wording.

The most important result is not a vulnerability, it is an **absence**: there is no privilege
escalation path for an ordinary user, no PAM, and no recovery path. CLAY currently cannot be
compromised *by its own user* very easily, largely because there is very little there to
compromise with — but neither can the user do anything that requires authority.

Ranked by significance:

1. **No PAM.** `login`, `su` and `passwd` read `/etc/shadow` directly. There is no pluggable
   authentication, no session policy, no account lockout.
2. **No privilege escalation mechanism at all.** No `sudo`, no `doas`. An unprivileged user
   cannot become root on the installed system.
3. **Wireless drivers do not load** (module ordering). Security-relevant in the opposite
   direction from usual: the machine has no working Wi-Fi, so there is no wireless attack
   surface — but also no wireless capability.
4. **Kernel: no module signing, no lockdown.** Anyone with write access to `/lib/modules` can
   load arbitrary code at boot.
5. **All five boot-time daemons run as root**, including `iwd`. Confirmed live:
   `/proc/<iwd>/status` → `Uid: 0  Gid: 0`.
6. **Package signatures exist but are never verified.** 144/144 `.sig` files, and
   `clay-install` contains no signature check at all.

---

## 1. Kernel

Measured from `build/phase2-native/linux-6.12.110/.config`.

| Control | Setting | Assessment |
|---|---|---|
| ASLR (`RANDOMIZE_BASE`) | `y` | OK |
| Stack protection | `STACKPROTECTOR=y`, `STACKPROTECTOR_STRONG=y` | OK |
| W^X | `STRICT_KERNEL_RWX=y`, `STRICT_MODULE_RWX=y` | OK |
| Kernel stack-clash / SSP | `STACKPROTECTOR_STRONG` + `CONFIG_CC_STACKPROTECTOR_STRONG` | OK |
| **`DEFAULT_MMAP_MIN_ADDR`** | **`4096`** | **Should be `65536`.** The default leaves the first 64 KiB of every mapping available, which is the classic mmap-min-addr weakness against NULL-page exploitation. Low severity on x86_64 with 48-bit address space, but it is a free fix and its absence is conspicuous |
| **Module signing** | **`MODULE_SIG` not set** | **GAP.** No signature on any of the 59 modules. `MODULE_SIG_FORCE` and `MODULE_SIG_ALL` also unset. Combined with item 4 below, module loading is entirely unauthenticated |
| **Lockdown** | **`SECURITY_LOCKDOWN_LSM` not set** | **GAP.** No lockdown mode. Available options: `integrity` (blocks /dev/mem, module signing bypass) and `confidentiality` (also blocks /proc/kcore) |
| **`SECURITY_DMESG_RESTRICT`** | **not set** | **GAP.** `dmesg` is readable by any user, which leaks kernel addresses and defeats KASLR for anyone who can run code |
| **`MAGIC_SYSRQ` default** | **not set (default = responds)** | SysRq is typically enabled by default. Should be disabled (`kernel.sysrq=0`) |
| **`PROC_KCORE`** | **`y`** | **`/proc/kcore` exposes physical memory.** Requires root, but with `dmesg` open and no lockdown, this is part of the same cluster |
| User namespaces | **`USER_NS` not set** | Namespaces unavailable. **This breaks `bwrap` inside the guest** and makes the setuid `newuidmap`/`newgidmap` non-functional dead weight. Note: *not* a security weakness here — it removes attack surface — but it is an architectural decision that should be deliberate, not incidental |
| Network namespaces | `NET_NS=y` | OK |
| cgroups | `CGROUPS=y` | Present, but no service uses them (see §3) |
| seccomp | `SECCOMP=y`, `SECCOMP_FILTER=y` | Available, **unused** — no service is confined |
| ptrace | not restricted | Any process may ptrace another process it owns; no `yama`-style restriction. With everything running as root, one compromised daemon owns the machine |
| `/proc/sysctl` | `PROC_SYSCTL=y` | Sysctls writable per their own permissions; needs a per-service audit that does not yet exist |
| `/sys` | `SYSFS=y`, `STRICT_DEVMEM=y` | OK |
| `FORTIFY_SOURCE` (kernel) | not set | Usual; kernel-side fortify is not standard practice |

**Assessment.** The kernel's compile-time hardening is broadly good — ASLR, strong stack
protection and W^X are all on. The gap is entirely in the **integrity** column: nothing is
signed, nothing is locked down, and kernel diagnostics are world-readable. That combination is
self-consistent (unsigned modules + no lockdown + no signing enforcement), so it is a coherent
"we did not do module signing" posture rather than a half-finished attempt. The decision to
either do signing properly or explicitly accept its absence should be recorded.

## 2. Userspace

| Control | Finding |
|---|---|
| **`/etc/pam.d`** | **ABSENT.** `usr/lib/security` also absent. `login`, `su`, `passwd`, `chfn`, `chsh`, `chage`, `newgrp`, `gpasswd` all read `/etc/shadow` directly. No PAM means: no session limits, no lockout after N failures, no pluggable auth modules, no audit hooks. Brute-force protection against `su`/`login` does not exist |
| **`sudo` / `doas`** | **ABSENT.** No path from user to root. This is a **usability blocker for a desktop**, and it is also why the setuid surface below is less dangerous than it looks |
| **setuid/setgid binaries** | 11: `chage chfn chsh gpasswd login newgrp newgidmap newuidmap passwd su fusermount3`. All are shadow-package tools. `login` and `su` are setuid root and are the only privilege boundaries that exist |
| **`fusermount3`** | setuid. Grants FUSE mounts to users. Combined with `CONFIG_USER_NS=n` it still works via the helper. **Unnecessary attack surface if CLAY never uses FUSE** — worth auditing what actually mounts FUSE |
| **`newuidmap`/`newgidmap`** | setuid, but `/etc/subuid` and `/etc/subgid` are **empty** and user namespaces are disabled in the kernel. These binaries **cannot function**. Dead setuid surface |
| File capabilities | **0 binaries** carry `cap_*`. Nothing uses capabilities; everything is root-or-nothing |
| `/etc/shadow` | `-rw------- root root` — correct |
| `/etc/passwd`, `/etc/group` | `-rw-r--r--` — correct |
| World-writable files | **0** outside `/tmp`, `/run`, `/var/tmp` — correct |
| World-writable dirs | `/tmp` only — correct (sticky bit to be confirmed on the installed root) |
| `/tmp` | tmpfs, mode 755 per the live check. **Not `1777`** — see finding below |
| `/run` | tmpfs, mode 755. Correct for a system `/run` |
| SSH | Not installed. **No remote attack surface**, and also no remote administration |

### Finding: `/tmp` is mode 755, not 1777

Measured live: `tmpfs on /run type tmpfs (rw,nosuid,nodev,relatime,mode=755)`. If `/tmp` shares
that mode, it is **not world-writable**, which breaks software that expects to create files
there as a non-root user. If instead it is 1777 without `nodev`/`nosuid`, it is a hardening
gap. The correct target is `1777` **with** `nodev,nosuid`. **This needs confirming on the
installed root — it is recorded as unresolved, not as a finding.**

## 3. Services

Every daemon below is started from `rc.boot`, which runs as root from `clay-init`. **No
privilege dropping, no cgroups, no seccomp, no capability bounding — anywhere.**

| SERVICE | USER | GROUP | CAPABILITIES | PORTS | SOCKETS | FILES WRITABLE | REQUIRED PRIVILEGE | ISOLATION |
|---|---|---|---|---|---|---|---|---|
| `systemd-udevd` | root | root | all | none | `/run/udev/*` | `/run/udev`, `/dev` | root (device nodes) | **none** |
| `dhcpcd -b eth0` | root | root | all | none (client) | `/run/dhcpcd*` | `/run`, leases | root (raw sockets, netlink) | **none** |
| `chronyd` | root | root | all | none (client) | none | `/var/lib/chrony`, `/run/chrony` | **should drop to a `chrony` user** | **none** |
| `clay-busd` | root | root | all | none | `/run/dbus/system_bus_socket` (0666) | system bus state | root (system bus) | **none** |
| `iwd` | **root** | **root** | all | none | D-Bus client | `/var/lib/iwd` | **should drop to an `iwd` user** | **none** |

Notes on the most significant rows:

- **`iwd` runs as root** — confirmed live via `/proc/<pid>/status` → `Uid: 0 Gid: 0`. iwd
  processes data from an untrusted wireless peer and drives a network interface. It has no
  business running as root.
- **`chronyd` runs as root.** chrony upstream drops privileges; CLAY does not.
- **The system bus socket is mode 0666.** Any local user can connect. That is normal for a
  system bus *if* the bus enforces policy via `system.conf`, but CLAY has no polkit and no
  per-user authorization, so **any local user can own any D-Bus name**, including
  `org.freedesktop.DBus` itself. Taking that name lets a local user intercept messages from
  every privileged client on the bus.
- **`/dev` and `nodev`:** udev creates device nodes as root with no `nodev` guarantee. Combined
  with no `CONFIG_USER_NS`, user namespaces cannot be used as a mitigation.

## 4. Supply chain

Documented pipeline: `source → verification → build → package → install`

| Stage | Current state | Gap |
|---|---|---|
| **Fetch** | `scripts/fetch-sources.sh` has 13 checksum-verification sites | Good. Verification is present but the audit has **not independently confirmed** that every fetched source is covered |
| **Pin** | `docs/versions.md` pins every source; salts documented so hashes rerun bit-identically | Good |
| **Build** | From source, LFS-style, in scripts | **No reproducible-build verification.** No second independent build has been diffed. Non-determinism is unmeasured, not measured-and-accepted |
| **Package** | 144/144 packages have a `.sig`; `scripts/generate-signing-key.sh` exists | Signing is complete |
| **Install** | `clay-install` extracts `.clay` packages | **NO VERIFICATION.** `grep -nE 'sig\|gpg\|verify' rootfs/usr/sbin/clay-install` matches **only comments** — there is no signature check in the install path |
| **SBOM** | None | Only the kernel's own `spdxcheck.py` script exists, which is a kernel build tool, not a CLAY SBOM |

### The central supply-chain finding

**CLAY signs every package and then never checks any of them.** A signature that is generated
and never verified provides no protection at all — it is closer to worse than nothing, because
it creates the *appearance* of a verified supply chain to anyone reviewing the package set.
`ls packages/*.sig` showing 144 files is exactly the kind of evidence that stops an audit early.

Second: with no signature check at install time, `clay-repo-server` → `clay-pkg` → disk is an
**unauthenticated** path. Anything that can write to the repo directory or the transport can
achieve code execution as root on the target.

## 5. Summary of gaps, unranked but grouped by kind

**Absent mechanisms**
- No PAM · no `sudo`/`doas` · no recovery path · no SBOM · no reproducible-build check
- No package signature verification at install or update time

**Kernel integrity**
- No module signing · no lockdown · no `SECURITY_DMESG_RESTRICT` · `/proc/kcore` enabled
- `DEFAULT_MMAP_MIN_ADDR=4096`

**Privilege separation**
- All 5 services as root · no capabilities used · no seccomp · no cgroups
- No D-Bus policy enforcement or polkit; bus socket 0666

**Hygiene**
- Dead setuid surface (`newuidmap`/`newgidmap` with no subuid ranges and no user namespaces)
- `/tmp` mode needs confirming on the installed root

## 6. Recommended decision order (not implementation)

1. **Record** that signatures are unverified at install. This is a release-gating decision, not
   a code change, and everything else is secondary to it: it determines whether the current
   package set can be described as supply-chain-verified at all.
2. Decide whether to implement module signing or to **explicitly accept** its absence and
   document the consequence. Half-measures are worse than a recorded decision.
3. Decide the privilege story: with no `sudo`/`doas`, CLAY is not a usable desktop. Adding one
   is a design decision with security consequences, not a package to drop in.
4. Decide whether to add PAM. Its absence is a large architectural gap, not a missing package.
5. Privilege-drop the daemons. This is the highest-value-per-effort hardening available and is
   largely mechanical.
6. Re-audit `/tmp` mode and the D-Bus socket policy on the **installed** root.

## 7. What this audit did NOT check

- Runtime exploitation of any kind — no code was run against the system
- The 43 GB `rehearsal-v0.1.0/` tree's contents
- Whether `sources/` tarballs match their recorded hashes (checked that verification *exists*)
- Encrypted storage, TPM, Secure Boot state (the installed disk uses OVMF with a copied VARS
  file; **Secure Boot was never enabled or validated**)
- Physical hardware interfaces
