# Security Remediation Design

**Status: DESIGN ONLY. Nothing in this document is implemented.** The hardware baseline comes
first, per the phase ordering.

Governing rules: [`testing-principles.md`](testing-principles.md) — §1 (assert the contract, not
an implementation detail) and §3.2 (demonstrate the failure path). The evidence-classification
rules in §4 are applied here, not restated; `docs/check-docs.py` enforces that single source.

Current findings are recorded in [`security-audit.md`](security-audit.md). This document turns the
three highest-priority ones into implementable designs with defined states and tests.

---

## 1. Package signature verification

### 1.1 The problem

```
144 signatures generated (.sig beside every .clay)
0 signature verifications performed during installation
```

`clay-install` contains **no** signature check — greps for `sig`, `gpg` and `verify` match only
comments. So `clay-repo-server` → `clay-pkg` → disk is an unauthenticated path to root.

This is worse than having no signatures. An auditor seeing 144 `.sig` files reasonably concludes
the supply chain is verified. It is not. The signing work was done; only the verification that
makes it meaningful was not.

### 1.1a EMPIRICAL RESULT: a tampered package installs silently

The design below was written first, then **tested**. The test is more conclusive than any
argument from reading code.

**Setup.** One package (`clist-3.1.0-x86_64.clay`) was rebuilt with its payload altered and its
manifest left byte-identical (`cmp` confirmed). The tamper is a marker string appended to
`./usr/include/c-list.h`: 19295 → 19365 bytes. The tampered archive was written into a copy of
the installation medium with `debugfs`, and `clay-install` was run against it.

The manifest was deliberately preserved because an earlier attempt replaced it too, and
`topo_order` rejected the set with "could not order the packages" — a *manifest* failure, which
says nothing about authenticity. Preserving the manifest isolates the variable: ordering
succeeds, so only authenticity could have caught this.

| Measurement | Result |
|---|---|
| Packages on the medium | 144 |
| **Signatures on the medium** | **0** |
| `gpg` in the installed system | **absent** |
| `sqv` in the installed system | **absent** |
| Keyring (`/etc/pki`, `/root/.gnupg`, `/etc/trusted*`) | **none** |
| `clay-install` exit code | **0** |
| Installer output | `INSTALL COMPLETE.` |
| Installer lines mentioning sign/verif/digest/hash/gpg/trust | **none** |
| `e2fsck` on the result | **rc=0** |
| Tamper marker found on the installed root | **yes** — `/* CLAY-TAMPER-MARKER-7f3a9c: payload altered, manifest untouched */`, installed size 19365 = tampered size |

**Conclusion.** A package whose contents were altered after signing is extracted and installed
without complaint. The `REJECTED` state does not exist on the install path. The remaining five
scenarios in §1.4 need not be run to establish that: if a state cannot be reached under a
directly substituted payload, no verification exists at all.

Note the structural finding as well as the behavioural one: **the installation medium contains
zero `.sig` files.** The signatures exist on the build host in `packages/`, are detached PGP
signatures, and are never carried to the medium. The installer is not merely failing to check
them — it is never given them. Any verification design must therefore also specify how the
signature and the trusted keyring reach the installation medium, or it is unimplementable.

### 1.2 Required pipeline

```
package fetched
    ↓
signature present?            ── no ──→ UNKNOWN (or REJECTED, per policy below)
    ↓ yes
signature parses?             ── no ──→ REJECTED
    ↓ yes
signed digest matches package? ── no ──→ REJECTED
    ↓ yes
trusted key in the local keyring? ── no → UNKNOWN (cannot judge trust; do not accept)
    ↓ yes
key is trusted (not revoked)? ── no ──→ REJECTED
    ↓ yes
manifest digest matches payload? ── no → REJECTED
    ↓ yes
VERIFIED ──→ extract and install
```

Two properties matter more than the individual checks:

**Verification must precede extraction, and must not be skippable by default.** A verifier that
runs after unpacking detects corruption but not malice — by then the tar has already written to
disk.

**The trusted keyring must be part of the installed root and distinct from the package set.** A
key delivered alongside the packages it signs proves nothing.

### 1.3 Defined states

| State | Condition | Install? |
|---|---|---|
| `VERIFIED` | Signature valid, digest matches, key present and trusted, manifest consistent | Yes |
| `REJECTED` | Signature invalid, digest mismatch, key revoked, or manifest inconsistent | **No. Hard stop.** |
| `UNKNOWN` | Signature absent, unparseable, or signed by a key not in the local keyring | **No, by default.** Requires an explicit operator override |

`UNKNOWN` is separated from `REJECTED` on purpose. Collapsing them forces a choice between
"fail closed and block a legitimate unsigned package forever" and "fail open and accept anything" —
and the first ships a broken system, the second ships no supply chain at all. Distinguishing them
lets an operator override deliberately, with a recorded reason, rather than by accident.

An unsigned package must never be `VERIFIED`. An untrusted signer must never be `VERIFIED`.
Absence of evidence is `UNKNOWN`, not acceptance.

### 1.4 Contract and tests

**Contract:** no file from a package enters the target filesystem unless that package is
`VERIFIED`. Any other state is a hard stop with the reason named.

| Test | Expected | Proves the failure path |
|---|---|---|
| All 144 packages, correct keys | 144 × `VERIFIED`, install proceeds | Happy path |
| Flip one byte in a `.clay` | `REJECTED` — digest mismatch | Corruption detected |
| Replace a `.sig` with another package's | `REJECTED` — signature does not match | Substitution detected |
| Sign a modified package with an **untrusted** key | `UNKNOWN` — not `VERIFIED`, no install | Trust boundary holds |
| Delete a `.sig` | `UNKNOWN`, install blocked | Absence is not acceptance |
| Corrupt `.clay/manifest` after signing | `REJECTED` — manifest inconsistent | Manifest is covered by the signature |
| Revoke the signing key in the keyring | `REJECTED` | Revocation is honoured |

All seven are required. A verifier tested only against valid packages is decoration.

**Evidence must be durable:** per-package verification state written to the installer's state log,
readable host-side. An install log that cannot answer "was this package verified?" reproduces the
current problem in a new place.

### 1.5 Open questions for the operator

- Should `UNKNOWN` be a hard stop for *all* packages, or overridable per package with a logged
  reason? Recommended: overridable, loudly, with the reason persisted.
- Is `clay-pkg` in scope alongside `clay-install`? Both paths reach the target; verifying only one
  leaves the other open.
- Key rotation and expiry policy. Not addressed here.
- Should a revoked key be distinguishable from an unknown key at the operator level? Recommended:
  yes, since the remediation differs.

---

## 2. Privilege architecture

### 2.1 Document the intended model first

The instruction is explicit: **do not assume that absence of `sudo`/`doas` is automatically a
vulnerability.** Evaluated against a stated intent, CLAY's current state is coherent:

| Property | Current | Assessment |
|---|---|---|
| Root-only administration | Yes | **Coherent for a single-admin appliance/desktop.** Not a vulnerability |
| Console login | `root` and `clay`, both with password `clay` | **Weak, and this is the real issue** |
| Graphical session | Runs as unprivileged `clay` (uid 1000) | **Correct.** Session privileges are separated |
| Privilege escalation path | **None** | Not a vulnerability; a usability gap |
| Daemons | All five run as root | **Genuine hardening gap** — see §2.3 |

So there is no privilege-*escalation* vulnerability. There are three distinct problems, and
conflating them would produce the wrong fix:

1. **A weak shared root password** is the actual authentication risk.
2. **Daemons running as root** is a real, if moderate, hardening gap.
3. **No escalation path** is a usability gap whose fix has security trade-offs.

### 2.2 What the model should be, and why

**Recommended intended model:** single-administrator system.

- One administrative account. No `sudo`, no `doas`.
- The graphical session runs unprivileged. Already true.
- System services run as **dedicated service users**, not root.
- Privilege escalation is achieved by the administrator logging in as `root` directly, not by a
  setuid helper.

This is a defensible model for a single-user desktop and it is **simpler and safer than shipping
`sudo`**: `sudo` introduces a setuid binary, a policy file, and a new escalation surface, all to
solve a convenience problem. `doas` is smaller but is still a new surface.

**It does require fixing the password.** An account reachable by the literal string `clay` on a
console is the weakest link in a model whose other properties are good.

### 2.3 Implementation status against that model

| Requirement | Status | Priority |
|---|---|---|
| Session unprivileged | **MET** | — |
| No `sudo`/`doas` | MET (by design) | — |
| Services as dedicated users | **NOT MET** — `udevd`, `dhcpcd`, `chronyd`, `clay-busd`, `iwd` all uid 0 | P1 |
| Strong admin authentication | **NOT MET** — password `clay` | P0 |
| Capability-based confinement instead of uid 0 | **NOT MET** — zero binaries carry `cap_*` | P2 |
| PAM pluggable auth | **NOT MET** — absent entirely | P2 |

The dead setuid surface found by the audit — `newuidmap`/`newgidmap` with empty `/etc/subuid` and
user namespaces disabled in the kernel — is a direct consequence of
[`testing-principles.md`](testing-principles.md) §10.1: these were kept "just in case" while
`CONFIG_USER_NS=n` made them inoperable. Removing them is a small, uncontroversial win.

### 2.3a EMPIRICAL RESULT: privilege state, measured on the installed root

Not read from configuration — read from a live boot of an installed disk, with `/proc` for
runtime privilege and an *attempted* authentication rather than a hash comparison.

| Measurement | Result |
|---|---|
| `systemd-udevd` | pid 127, **Uid=0 Gid=0** — root |
| `dhcpcd` | pid 164, **Uid=0 Gid=0** — root |
| `chronyd` | pid 304, **Uid=0 Gid=0** — root |
| `iwd` | pid 760, **Uid=0 Gid=0** — root |
| `sway` (graphical session) | pid 291, **Uid=1000** — unprivileged, as intended |
| `sudo` / `doas` | **absent** |
| PAM (`/etc/pam.d`) | **absent** |
| setuid/setgid binaries on the installed root | **11** — `login su chage chfn chsh gpasswd newgrp newuidmap newgidmap passwd fusermount3` |
| File capabilities (`getcap`) | **0 binaries** |
| World-writable files outside `/tmp`,`/run`,`/var/tmp` | **0** |
| `/tmp` mode | **1777** — correct |
| `/etc/shadow` mode | **600** — correct |
| `su - clay -c true` | succeeded |
| root vs `clay` shadow hashes | **different** (`$6$CLAYSALT$…` vs `$6$CLAYUSR1$…`) |

**Correction to the audit.** The audit called this a "shared root password". Measured precisely:
the two accounts have **different hashes and different salts**, but both are derived from the
same plaintext — `clay` for `root`, `clay` for the `clay` user (`scripts/init-etc.sh:95-96`,
documented in `docs/versions.md` with the `openssl passwd -6 -salt` invocation that produced
them). So the finding is **"one known plaintext password, known to be in the project's own
documentation, unlocks both accounts"** — which is worse than "shared hash", because it is not
merely shared but *published*.

**Resolved from the audit's open question.** The audit recorded `/tmp` mode as unresolved
pending confirmation on the installed root. It is **1777**, which is correct. That item is now
closed.

Also confirmed on the installed root: `newuidmap`/`newgidmap` remain present as dead setuid
surface (§2.3's "NOT MET" rows are measured, not inferred).

### 2.4 Tests

| Test | Expected |
|---|---|
| Session process tree runs as uid 1000 | Confirms unprivileged session |
| Each service's `/proc/<pid>/status` | `Uid:` matches its intended service user |
| Service tries to write outside its data dir | Denied |
| `iwd` handles a malformed scan response | No crash, no privilege gain |
| Console login with a wrong password | Rejected; rate-limited |
| Console login as `clay`, attempt a root-only action | Denied |
| `rmmod`/insmod as an unprivileged user | Denied |

The first two are the ones that would catch a regression in service privilege dropping, which is
easy to break by a later change and invisible until it matters.

---

## 3. Kernel hardening

Each item below is evaluated on its merits. **None is enabled merely because it appears on a
generic checklist** — several are deliberately declined, with reasons.

| Control | Current | THREAT | BENEFIT | COMPATIBILITY IMPACT | CLAY-SPECIFIC JUSTIFICATION | TEST |
|---|---|---|---|---|---|---|
| **Module signing** (`CONFIG_MODULE_SIG_ALL`, `_FORCE`) | off | An attacker who can write `/lib/modules` gains root at next boot | Makes the boot chain's root of trust explicit and machine-verifiable | **High.** Requires signing every module, including 59 wireless/Bluetooth ones; signature checking at every load adds boot time; a key-management story is required before enabling `_FORCE` | **CLAY-specific:** the kernel currently trusts 59 unsigned modules, and the *only* other root path (`/etc/rc.boot`, `/usr/sbin/clay-install`) is deployed by the installer where integrity is equally unverified. Signing the kernel without signing the userspace leaves the boot chain no more trustworthy | `CONFIG_MODULE_SIG=y` then attempt to load a tampered module → must be refused with `Key was rejected by service`; load a properly signed one → accepted. **Both directions required** |
| **Lockdown — `integrity`** (`SECURITY_LOCKDOWN_LSM_EARLY`) | off | `/dev/mem`, `/dev/kmem`, kernel-module-signature bypass, unprivileged BPF | Blocks the kernel-memory and module-tampering paths at runtime | Moderate: blocks `/dev/mem` tools, restricts `perf`/BPF, can break proprietary drivers | **Decline for now.** With module signing off, `integrity` lockdown gains little while breaking things CLAY may depend on. **Sequence it after module signing** — the two are only useful together | Boot with `security=integrity`; verify `/dev/mem` is refused; verify normal boot, session and module loading are unaffected |
| **Lockdown — `confidentiality`** | off | Kernel memory disclosure via `/proc/kcore`, `/dev/mem` | Prevents reading physical memory | High: kills `/proc/kcore`, `perf`, crash-dump analysis | **Decline.** Kills `/proc/kcore` outright, which is useful for post-mortem debugging, and provides no benefit to a distribution that ships no secrets in kernel memory | With `confidentiality`: confirm the boot still works and that `/proc/kcore` is gone; measure the cost to debugging |
| **`SECURITY_DMESG_RESTRICT`** | off | Any local user reads `dmesg`, defeating KASLR | Closes the cheapest KASLR-defeat primitive | Low | **Adopt.** CLAY is multi-user in the sense that `clay` is unprivileged; `dmesg` should not be world-readable. Restricting it is a one-line config change with no functional cost | As `clay`: `dmesg` must fail with `Operation not permitted`; as root it must still work |
| **`/proc/kcore`** | on | Root-adjacent read of physical memory | — | High (kills crash analysis) | **Decline while root-only and while `confidentiality` is declined.** It is root-gated, so it is not the weakest link. Revisit with `lockdown` | Confirm `/proc/kcore` is not world-readable — if it is, that changes the decision |
| **`DEFAULT_MMAP_MIN_ADDR` 4096 → 65536** | 4096 | NULL-page mapping to defeat mmap-based exploitation | Raises the bar for exploitation, not for normal operation | **Very low** — no legitimate program maps below 64 KiB | **Adopt.** One-line change, no functional cost, and its absence is conspicuous on a modern x86_64 kernel | A test program that mmaps address 0 should fail; normal binaries must be unaffected. Verify Mesa/sway still start |
| **ASLR** | already on | — | — | — | **No action.** `RANDOMIZE_BASE=y` is already enabled | Confirm it stays on across any kernel config change |
| **Stack protection / W^X** | already on | — | — | — | **No action.** `STACKPROTECTOR_STRONG`, `STRICT_KERNEL_RWX`, `STRICT_MODULE_RWX` all enabled | — |
| **ptrace restriction** | unrestricted | A compromised process of the same user can be inspected; root can inspect anything | Limits cross-process interference | Moderate: breaks debuggers, `strace` of other users | **Defer.** With all services as root today, ptrace restriction is not the binding constraint — service privilege separation is. Do it in that order | As `clay`, `ptrace` a root process → denied; `strace` own process → allowed |
| **User namespaces** | off | — | — | — | **Keep off deliberately.** Removing it removes attack surface *and* is why `bwrap` cannot run in the guest and the setuid `newuidmap`/`newgidmap` are dead weight. Enablement is a design decision, not a hardening toggle | If enabled later: `bwrap` must work in the guest; the setuid helpers become live and must be audited as such |
| **seccomp** | available, unused | A compromised daemon keeps all its capabilities | Confines a compromised service to its syscall surface | Moderate: needs a per-service allowlist, and a wrong filter breaks the service | **Adopt after privilege separation.** Seccomp is only meaningful once a service is unprivileged; confining a root process achieves little. Order matters | After dropping a service's uid: apply a filter, confirm it works, then confirm a denied syscall behaves as intended |
| **Capabilities** | unused | — | Lets a service keep one capability instead of full root | Low if done narrowly | **Adopt as part of privilege separation.** `CAP_NET_BIND_SERVICE`, `CAP_NET_ADMIN` etc. are the mechanism by which services stop being root. Zero binaries currently carry `cap_*` | Enumerate `getcap` on the installed root; each service's permitted set must be the minimum for its function |
| **cgroups** | available, unused | One compromised service can exhaust host resources | Bounds CPU, memory, PIDs | Low | **Adopt with privilege separation.** CLAY currently has no resource containment at all — `iwd` or `dhcpcd` can consume all memory, which is exactly how the host-memory incident felt from inside | Boot, then verify each service sits in its own cgroup with a memory limit |

### 3.1 Recommended order

Not a checklist to execute in any order — each step depends on the previous one being true.

1. **`SECURITY_DMESG_RESTRICT`** and **`DEFAULT_MMAP_MIN_ADDR=65536`** — independent, low-risk, no
   prerequisites.
2. **Service privilege separation** — the largest genuine reduction in exposure, and the
   prerequisite that makes seccomp and capabilities meaningful.
3. **Remove dead setuid surface** (`newuidmap`, `newgidmap`) once `USER_NS` stays off.
4. **Capabilities**, replacing uid 0 for specific service operations.
5. **seccomp and cgroups**, now meaningful.
6. **Module signing**, then `lockdown=integrity` — the pair, in that order, and only with a key
   management story.
7. **ptrace restriction**, after the above.

Declined for now, with reasons recorded above: `lockdown=confidentiality`, `/proc/kcore`
removal, enabling user namespaces.

### 3.2 Sequencing note

**Signature verification (§1) is not in this list and should precede it.** The kernel is not the
weakest link while the installer accepts unsigned packages from an unauthenticated repository —
that path reaches root directly, without touching the kernel at all. Hardening the kernel while
the package path is open is security theatre.

---

## 4. Status

| Item | State |
|---|---|
| Package signature verification design | **COMPLETE** — states, pipeline, 7 tests |
| Privilege model documented | **COMPLETE** — intended model, gaps, tests |
| Kernel hardening evaluated | **COMPLETE** — 13 controls, 3 declined with reasons, ordered plan |
| Any of it implemented | **NO** — design only, by instruction |
| Hardware baseline established | **PENDING** — see [`hardware-validation-procedure.md`](hardware-validation-procedure.md) |
