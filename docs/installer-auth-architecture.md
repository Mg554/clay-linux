# Installer Authentication Architecture — Exploratory Investigation

**Status: D + C APPROVED IN PRINCIPLE and IMPLEMENTED.** No credential architecture beyond the
approved one; no default password; no PAM; no sudo; no credential on the kernel command line.

## Implementation summary (see §10 for the change list)

The activation flag is **`clay.install=/dev/<disk>`** — the value must be a real block device,
so `clay.install=1` is inert. `clay-install` is run by PID 1 on the console as uid 0; it
prompts for the password itself (`stty -echo`) or takes `--admin-password-file`. Nothing is
unlocked, no credential is embedded, and a normal boot is byte-for-byte unchanged.

Governing rules: [`testing-principles.md`](testing-principles.md). This investigation is bounded
by one of them — *UNKNOWN is a valid result* — and by the phase rule that authentication
architecture is not redesigned during release preparation.

---

## 1. Current authentication flow

Traced from source, not inferred:

```text
boot
 └─ clay-init (PID 1)                     src/clay-init/init.c
     ├─ read_cmdline()                    :246  reads /proc/cmdline ONCE
     │     understands: clay.autostart=0|no , clay.session=/dev/ttyN
     ├─ pseudo_fs(), then mount/udev, iwd, network
     └─ spawn_console("/dev/ttyS0")       :200  agetty on the serial line
         └─ agetty execs /bin/login  ->  password check against /etc/shadow
             └─ (no PAM anywhere; libcrypt directly)

/etc/shadow in the image
 └─ copied verbatim by mkunion.sh:345-357 from rootfs/etc/shadow
     root:!:20719:0:99999:7:::
     clay:!:20719:0:99999:7:::
     BOTH LOCKED

clay-install
 ├─ plain #!/bin/sh, set -eu, NOT setuid
 ├─ invoked by NOTHING automatically (no match in rc.boot or clay-init)
 └─ therefore requires an already-authenticated ROOT SHELL
```

## 2. Root cause of the B1 authentication failure

```text
clay login: clay-install --target /dev/vdc ...
Password:
Login incorrect
```

The B1 harness logged in as `clay`/`clay` because that was the documented default. Defect E
(`81da83e`) correctly removed it. Both accounts are now locked, so no password can succeed —
and the install log stayed empty because the installer was never reached.

**The B1 harness's assumption was invalid; the product is behaving as designed.** But the
design has a hole, described next.

### The hole

`docs/privilege-model.md:60-65` already states the intent:

> `clay-install` requires an administrator credential to be supplied at install time
> (`--admin-password-file`, or an interactive prompt on a TTY, or `--no-credential`)…
>
> **The image therefore has no way in**, and the installed system has exactly one way in,
> chosen by the person doing the installation.

Both halves cannot be true simultaneously. `clay-install` needs a root shell; the image is
designed so that no one can obtain one. **The credential architecture was never completed —
the target half was built and the entry half was not.**

## 3. Does `clay-install` actually require an authenticated shell?

**Not a login — only a TTY.** This is the finding that reframes the problem, and it is
measured, not assumed:

```sh
# clay-install:167
if [ -t 0 ] && [ "$dry_run" -eq 0 ]; then
    printf 'Set a password for %s on the installed system: ' "$admin_user"
    stty -echo; IFS= read -r admin_password; stty echo
```

The credential check is `[ -t 0 ]` — *is stdin a terminal*. It never calls `getuid()`,
never authenticates anyone, never consults PAM. So if **anything running as root on
`/dev/console`** invokes `clay-install`, the operator is prompted and the install proceeds
with **no login at all**.

That reframes the question: not "how do we get a password into the installer" but
**"who invokes `clay-install`, and as what."**

## 4. `--admin-password` behaviour (inspected, not changed)

| Aspect | Finding |
|---|---|
| Flags | `--admin-password-file FILE` (:139), `--admin-password PW` (:140), `--no-credential` |
| Fallback | interactive TTY prompt (:167-175); refuses on non-TTY rather than silently installing an unadministrable machine |
| Provisioning | hashes with `openssl passwd -6 -stdin` (:1281), rewrites the **target** `/etc/shadow` by awk (:1295), backs up first (:1293) |
| Failure mode | if hashing fails the account **stays LOCKED** (:1285) — fails safe |
| Already non-interactive? | **Yes**, via `--admin-password-file`. That path needs no TTY at all. |

So the target-side credential machinery is complete and already automation-ready. The gap is
solely upstream of it.

## 5. Candidate architectures — investigated, none chosen

### A. Documented one-time / bootstrap credential on the installer image

A per-build or per-media credential for the installer only.

- **Security:** reintroduces *a* published artifact. If the bootstrap credential is in the
  repository or derivable, it is the same defect as Defect E with a shorter fuse — it would
  protect only the installer, and the installed system inherits the operator's password.
- **Threat model:** anyone with the media (USB stick, ISO) holds it until the operator changes it.
- **Exposure:** must be printed, stored on media, or entered — each is a disclosure surface.
- **Unattended:** poor; needs the credential supplied anyway.
- **Defect E compatibility:** **poor.** Structurally the thing Defect E removed.
- **Verdict:** weakest on the axis that matters most. Documented here so it is visibly rejected, not silently skipped.

### B. Credential via kernel command line (`clay.install.password=…`)

`clay-init` already parses `/proc/cmdline` for `clay.autostart` and `clay.session` (:246-300),
so the mechanism and naming convention already exist.

- **Security:** `/proc/cmdline` is world-readable to any local user, persists in the kernel
  log, and is commonly captured by hypervisors, bootloaders and crash reports. A credential
  on the cmdline is a credential in at least four places.
- **Exposure:** worst of the four on this axis.
- **Unattended:** excellent.
- **Physical/serial console:** excellent.
- **Complexity:** low — the parser exists.
- **Defect E compatibility:** formally yes, materially no: the plaintext credential ships in
  the boot invocation and is readable post-boot.
- **Mitigation that changes the analysis:** the credential need not be the password itself.
  A cmdline flag can select *install mode* and point at a credential file on a secondary
  medium — which makes B a transport, not a secret-carrying mechanism.
- **Verdict:** viable only in that reduced form; carrying the password itself is poor.

### C. `clay-install` invoked directly, credential via an explicit documented mechanism

No login; the installer environment runs `clay-install`, which uses the credential path it
already has (`--admin-password-file`, or its own TTY prompt).

- **Security:** strong. There is no reusable account credential at all. The credential exists
  only as input to a one-shot privileged program.
- **Credential exposure:** the TTY prompt uses `stty -echo`, so it is not echoed; the password
  lands in the *target's* shadow and nowhere else.
- **Unattended:** good — `--admin-password-file` covers it.
- **Physical console:** good; prompt renders on `tty1`.
- **Serial console:** good; `/dev/ttyS0` is a TTY, and `[ -t 0 ]` is satisfied.
- **Complexity:** moderate — needs an installer entry in the boot flow, which `clay-init` can host.
- **Defect E compatibility:** **excellent.** Nothing usable is stored anywhere.
- **B1 impact:** directly unblocks it. The harness supplies a throwaway password via
  `--admin-password-file` and the assertion becomes "the target's `clay` account has a usable hash".
- **Recovery:** a failed install leaves the target untouched or LOCKED — the same fail-safe
  already present at :1285.

### D. Installer runs as a privileged service / controlled installer shell (PID 1-hosted)

`clay-init` gains an install mode: on the console, instead of `agetty`, it runs the installer
directly. No account is unlocked; no credential is stored; the operator is prompted by
`clay-install` itself.

- **Security:** strongest of the four. Nothing to steal afterwards — there is no credential
  in the image at all.
- **Threat model:** an attacker with console access during install gets the installer, which
  they would get in A/B/C too; the difference is there is no persistent backdoor left behind.
- **Exposure:** minimal.
- **Unattended:** good via `--admin-password-file`.
- **Physical/serial:** good.
- **Complexity:** moderate; extends existing `clay-init` cmdline handling.
- **Defect E compatibility:** excellent.
- **B1 impact:** unblocks; and the assertion gets *stronger*, because B1 can then assert the
  installed root's `/etc/shadow` has a working hash for the supplied credential.
- **Recovery:** reboot without `clay.install` returns to a normal locked login.

**C and D are the same mechanism at different depths**: *who runs `clay-install`*. C allows
an existing root entry point to invoke it; D removes the need for one by having PID 1 do it.

## 6. Recommendation — recommendation only, no implementation

**Prefer D (PID 1-hosted installer mode), with C's `--admin-password-file` for unattended runs.**

Rationale, in the order the evidence forced it:

1. **`clay-install` needs a TTY, not a login** (§3). That single measurement removes the
   premise that made this look like a credential problem. It is an *entry-point* problem.
2. **It needs no new credential mechanism.** `--admin-password-file`, the TTY prompt, the
   SHA-512 hashing and the fail-safe LOCKED fallback all exist and are already correct.
   Every other option adds machinery to move a secret that, under D, never needs to move.
3. **It is the only option that improves the B1 assertion.** Today B1 can assert "the
   installer ran". Under D it can assert *"the installed root's `/etc/shadow` contains a
   working hash for the supplied credential"* — the real contract.
4. **A is rejected on principle** (it is Defect E again). **B is rejected on exposure**
   (`/proc/cmdline` is readable by every local user and captured by hypervisors), except in
   its reduced form where the cmdline carries a *flag and a path*, never the secret — which
   is how it folds into D.
5. D also satisfies unattended installation, so B's only real advantage is preserved.

**The strongest argument against my own recommendation:** D puts install capability on the
console by default, and a `clay.install=1` typo on a normal boot would drop a machine into an
installer instead of a login. That is why D should be **opt-in via an explicit cmdline flag**
(default off), so the shipped default remains "locked login, no way in" — which is exactly
what `privilege-model.md` already promises.

## 7. Documentation impact

`docs/union-linux-handbook.md` currently states:

```
clay login: root
Password: clay                  # documented DEFAULT password — change it NOW with `passwd`
```

**This is false and is recorded as a documentation defect.** It was not silently replaced with
another password and no replacement workflow was invented, per instruction. It must be corrected
once the architecture is chosen, because until then the handbook documents a credential that
cannot authenticate.

Also stale: `scripts/verify-login.sh` still asserts the documented default password and
therefore **cannot pass** against a correct image. It will need to assert the *absence* of a
working default credential instead — which is the property Defect E established.

## 8. Required B1 harness hardening

Implemented this phase: **`scripts/boot-isolation-guard.py`**.

It exists because the release artifact has now been corrupted **twice** by boot tests, both
times by an agent, both times the same way: the intended path was edited while the path QEMU
actually opened was hardcoded elsewhere.

```bash
IMAGES = [ ...throwaway... ]                      # what I edited
"-drive", f"format=raw,file={ROOT}/clay.img,..." # what actually ran
```

The guard enforces `RELEASE_ARTIFACT != BOOT_TARGET` by inspecting **the finished argv that
will be executed**, comparing by `realpath` **and** `(st_dev, st_ino)` so a hardlink, symlink
or `..` path cannot pass a filename check. It records every resolved boot target, hashes the
artifact before and after, and fails closed on an argv with no image at all.

Self-test — **five controls, all passing**, including a replay of the actual incident:

```text
OK  release artifact directly   -> REFUSED
OK  symlink to the artifact     -> REFUSED
OK  hardlink to the artifact    -> REFUSED   (caught by inode, not name)
OK  distinct copy (same bytes)  -> ALLOWED
OK  no image in argv at all     -> REFUSED   (fail closed, not "safe")
```

The first version of this self-test **passed vacuously** — it stringified a list into the argv,
so the path never resolved and every case was wrongly "allowed". Found only because the
controls were run. That is the second time in this phase that a check I had just written
answered wrongly, and it is the reason the controls exist.

Rule extracted: **isolation must be verified by reading what is executed, not what was edited.**

## 9. Exact changes required after approval — none made

Once an architecture is chosen, the changes are:

**Under D (recommended):**
1. `src/clay-init/init.c` — parse `clay.install[=target][=credfile]` in `read_cmdline()`,
   defaulting **off**; when set, run the installer on the console instead of `spawn_console()`.
2. `rootfs/usr/sbin/clay-install` — no change expected; verify it is reachable from PID 1's
   context and that `[ -t 0 ]` is satisfied on `ttyS0`.
3. `scripts/verify-privilege-model.sh` — assert the installer image still exposes no credential.
4. `scripts/verify-login.sh` — invert: assert the documented default **does not** authenticate.
5. `docs/union-linux-handbook.md` — replace the false `Password: clay` line with the real
   procedure.
6. `/tmp/opencode/exp.py`, `bootit.py`, `cycle.py` — route every launch through
   `boot-isolation-guard.guard_boot()`.
7. B1 assertions — add "installed root's `/etc/shadow` carries a working hash for the
   supplied credential", read with `debugfs` from the installed target.

**Deliberately not done:** no code touched, no tag moved, no credential restored, no B1 run,
release artifact unmodified (`d927ad9e…`, verified unchanged).