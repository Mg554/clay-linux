# CLAY Privilege Model

**Status: the model is decided and implemented for the credential; daemon privilege
reduction is evaluated per daemon with the reasoning recorded. Everything here states what
is measured, not what is intended.**

Governing rules: [`testing-principles.md`](testing-principles.md). This document does not
restate them — §4 (evidence classification) is applied throughout, and
[`security-audit.md`](security-audit.md) remains the source of the original findings.

---

## 1. What was wrong

Measured on an installed disk, not inferred from configuration:

| Fact | Source |
|---|---|
| `root` password is the literal string `clay` | `scripts/init-etc.sh` writes a fixed SHA-512 hash; re-deriving it with `openssl passwd -6 -salt CLAYUSR1` from the plaintext reproduces the stored hash exactly |
| `clay` password is also `clay`, with a **different** salt and a different hash | same |
| so the two accounts do **not** share a hash | the audit's "shared root password" phrasing was imprecise; see §3 |
| `sudo`, `doas` | absent |
| PAM (`/etc/pam.d`) | absent |
| `udevd`, `dhcpcd`, `chronyd`, `iwd` | all run as uid 0 |
| `sway` | runs as uid 1000 — **correct, unchanged** |

## 2. The intended model

**Single-administrator system.** Stated first because a privilege model cannot be
evaluated without an intent to evaluate it against, and the audit's finding "no privilege
escalation path" is not a vulnerability under this model — it is the model.

| Property | Decision | Why |
|---|---|---|
| Administration | log in as `root` | one administrator, one machine |
| Privilege escalation | none, by design | `sudo`/`doas` add a setuid binary, a policy file and a new escalation surface to solve a convenience problem. On a single-admin desktop that is a bad trade |
| Graphical session | unprivileged `clay` (uid 1000) | already correct; unchanged |
| Services | dedicated service users where the service supports it | §4 |
| Authentication | **no account has a published password** | §3 |

## 3. The credential: the finding is "published", not "shared"

The audit recorded the `root`/`clay` passwords as a shared hash. Measured precisely, they
are different hashes with different salts — but **both are derived from the same plaintext,
`clay`, and that plaintext is published in this project's own documentation**, together with
the exact `openssl passwd` invocation that produced them.

That is worse than "shared hash". A shared hash is an internal weakness. A *published*
plaintext is not a weakness in the configuration, it is the absence of one: every CLAY system
built from this repository had, and had advertised, the same working credential. Anyone who
has read the repository has it.

**The release configuration does not ship a working credential.** Implemented in
`scripts/init-etc.sh`:

- `root` — **locked** (`!` in `/etc/shadow`). No password, and `passwd -u` is refused by
  `login` because the field is not a valid hash.
- `clay` — **locked** in the image.
- `clay-install` requires an administrator credential to be supplied at install time
  (`--admin-password-file`, or an interactive prompt on a TTY, or `--no-credential` to
  accept an unadministrable machine deliberately). It writes the hash into the *installed*
  root's `/etc/shadow`, which is the only place a usable credential then exists.

The image therefore has no way in **by default**, and the installed system has exactly
one way in, chosen by the person doing the installation.

**How the installer is reached, given that the image has no way in** (implemented; review in
[`docs/installer-auth-architecture.md`](installer-auth-architecture.md)):

```text
boot with clay.install=/dev/<disk>      <- explicit, opt-in, names the target disk
    -> clay-init (PID 1) runs clay-install directly on the console, as uid 0, on a TTY
        -> clay-install prompts for the administrator password (stty -echo), or takes
           --admin-password-file for unattended runs
            -> hash written into the TARGET's /etc/shadow
                -> installed system has exactly one working credential
```

No account is unlocked, no credential is embedded in the image, and none is carried on the
kernel command line. The flag's *value* must be a real block device, so `clay.install=1` is
inert rather than merely discouraged: a bare flag is too easy to type by accident, and this
boot writes to disks.

Boot without the flag and nothing changes -- agetty on the console, both accounts locked, no
way in. Installer mode is not a backdoor and leaves nothing behind.
by the person doing the installation.

Why not the alternatives: a *forced password change at first boot* leaves a window in which
the machine boots to a login prompt with a known-but-"temporary" password, and CLAY has no
PAM (`pam_pwquality`, `pam_chauthtok`) to implement the forcing. A *random initial
credential* would have to be printed or stored somewhere, and "stored somewhere" is the
question this is trying to answer. An *installer-defined password* needs no new mechanism
and leaves no window.

## 4. Daemon privilege: per-daemon evaluation

Reduction is **not** applied blindly. Each daemon is judged on whether it genuinely needs
uid 0 in CLAY's configuration, and the honest answer differs per daemon.

| Daemon | Needs uid 0? | Mechanism to reduce | Status |
|---|---|---|---|
| `systemd-udevd` | **Yes, genuinely** | none available | stays root |
| `dhcpcd` | **Yes, genuinely** | needs `CAP_NET_ADMIN`, `CAP_NET_RAW` | stays root |
| `chronyd` | **No** — chrony upstream drops privileges itself; CLAY has not configured it to | `-u <user>` | **not applied — see §5** |
| `iwd` | **No** — it needs `CAP_NET_ADMIN` + `CAP_NET_RAW`, not uid 0 | `-u`, or capabilities | **not applied — see §5** |

Reasoning per daemon:

**udevd** creates device nodes in `/dev` and applies the rules that decide their ownership
and mode. That is root's work by definition; there is no capability decomposition that makes
it smaller. This is the one daemon where "runs as root" is a statement about the job.

**dhcpcd** configures an interface: address, route, netfilter. `CAP_NET_ADMIN` and
`CAP_NET_RAW` are required, and CLAY's kernel has `CAP_NET_RAW` available but the process
still needs to modify kernel network state through sockets owned by root. Dropping uid to a
service user without capabilities yields a daemon that cannot configure an interface, and
the failure mode is a machine with no network and no explanation.

**chronyd and iwd** are different: both upstream document running unprivileged, and CLAY's
configuration does not require otherwise. These are the real hardening opportunities.

**They are not changed in this commit**, for one reason: neither has been measured running
unprivileged **on a CLAY kernel with CLAY's configuration**, and this project does not
modify a subsystem on the strength of what upstream says it can do.
`docs/testing-principles.md` §9.3: reproduce before concluding. Applying `-u chrony` and
failing to observe `CLAY-CHRONY-OK` for three boots would produce a worse system than the one
being hardened, and the measurement cannot be made here — the boot regression was not re-run
in this session.

So this is recorded as **PENDING with a stated mechanism**, not as done. The instruction not
to alter `sway` without evidence is honoured exactly: `sway` is already uid 1000 and is
untouched.

## 5. What is tested, and what is not

| Property | Test | Status |
|---|---|---|
| No published password in the release configuration | `scripts/verify-privilege-model.sh` reads the committed `/etc/shadow` and asserts both accounts are locked | **PASS** |
| The stored hash is not derivable from a published plaintext | same script, re-derives every hash from a dictionary of the project's own documented passwords | **PASS** |
| `clay-install` refuses to install without a credential decision | same script, drives `clay-install --dry-run` and asserts the refusal | **PASS** |
| `clay-install` writes the supplied credential to the installed root only | same script, asserts the image's `/etc/shadow` is untouched | **PASS** |
| the hash written is the hash **of the supplied password** | re-derives it with the stored salt | **PASS** |
| setting one account's password does not unlock the other | asserts `clay` is still `!` | **PASS** |
| a failed credential set leaves the account LOCKED | same script, empty password, asserts `!` and non-zero exit | **PASS** |
| Daemons run as uid 0 or as their service user | `verify-privilege-model.sh --live` reads `/proc/<pid>/status` | **NOT RUN** — no live boot in this session |
| chronyd and iwd run unprivileged | requires the above, plus a boot | **NOT RUN** |

## 6. Dead setuid surface

`newuidmap` and `newgidmap` are setuid root and **cannot function**: `/etc/subuid` and
`/etc/subgid` are empty and `CONFIG_USER_NS` is not set. Kept "just in case" is exactly
what `testing-principles.md` §10.1 describes — optimising around a capability that has been
removed. Not removed in this commit because it is a packaging change and no measurement of
its absence was made here.

## 7. Open, for an operator decision

- Should `chronyd` and `iwd` be dropped to service users? Mechanism known, benefit real,
  blocked only on a measurement.
- Should the dead `newuidmap`/`newgidmap` surface be removed?
- Does CLAY want PAM? Its absence means no session limits, no lockout after N failures, and
  no pluggable authentication. That is an architectural gap, not a missing package.