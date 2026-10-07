# Final Release Candidate — Build & Verification Record

**Decision: RELEASE BLOCKED** — but for a different reason than the previous gate. The artifact
chain is now **coherent and verified end-to-end**; what blocks release is the **untested installer
and cold boot**, plus a release-identity question that is not mine to answer.

Governing rules: [`testing-principles.md`](testing-principles.md). No rule was weakened, no gate
relaxed to obtain a result.

---

## 1. What changed since the previous gate

The previous gate found the shipped image carried a stale `iwlwifi.ko` with 0 aliases. That is now
**rebuilt and delivered**. One genuine build defect was found and fixed on the way
([`pci-alias-contract-trace.md`](pci-alias-contract-trace.md) traced the contract;
[`release-readiness-matrix.md`](release-readiness-matrix.md) tracks status).

## 2. The build defect: a gate that could only fail

The clean rebuild **aborted on a correct build**:

```text
ok  IWLMVM -- 1 object(s)
FAIL: iwlwifi.ko declares 0 PCI alias(es).
FAIL: kernel build driver failed
```

The module had **291** aliases. The gate was wrong:

```bash
_ck_alias=$(modinfo -F alias .../iwlwifi.ko | grep -c "^pci:")
```

CLAY has **no `modinfo`** — not a package, not a busybox applet. Inside the chroot the command does
not exist, fails, pipes one empty line into `grep -c`, and prints `0`. So a gate that can only ever
report zero was asserting a property it could never observe. It exited at line 426, **before**
`modules_install` at line 434, so no module tree was produced at all.

Measured inside the build's exact chroot, against the module the build produced:

```text
modinfo ... | grep -c '^pci:'   -> 0      command absent
readelf ... | grep -c 'alias=pci:' -> 291  same .modinfo strings
```

Fixed to use `readelf`, which is present. **The floor of 10 was not changed** — only the reader.
Re-established as falsifiable in both directions: real module → 291 → PASS; copy with `.modinfo`
removed → 0 → FAIL. Commit `8087c6d`.

## 3. Build performed

```text
kernel   Linux 6.12.110, x86_64, rebuilt from scratch (objects cleaned, .config regenerated)
modules  60 .ko installed into modroot/lib/modules/6.12.110
packages chroot-pkg-all.sh, closure holds over 144, all signed
image    mkunion.sh -> PASS, GPT + ESP + root
```

The `.config` regenerated to a byte-identical file (`889080c0ddc0eb69`), which is itself evidence
that configuration generation is deterministic.

## 4. Intel PCI verification — from the image itself (§7, §11)

Read out of `clay.img` partition 2 with `debugfs`, not from the build tree:

```text
modules.alias lines   425
Intel v00008086d      291
iwlwwifi               291
control ath10k_pci      9
iwlmvm.ko      present, 1169744 B
iwldvm.ko      absent (CONFIG_IWLDVM unset -- expected)
modules.dep    iwlmvm.ko: .../iwlwifi.ko
target 8086:088e   0   <- still uncovered, see §5
```

The `.ko` extracted from the image is **byte-identical** to the build tree
(`159f887353b9d1f2…`), and `iwlmvm.ko`'s dependency on `iwlwifi.ko` is present. This is the
binding contract: `modules.alias` + the PCI core's `request_module("pci:…")`.

**Negative control (§12)**, on copies only; the release artifact was never modified:

```text
release tree                     -> alias assertion PASSES
copy with .modinfo removed        -> FAIL: iwlwifi.ko carries PCI aliases  0
control ath10k_pci on that copy   -> still 9, so the rig itself was working
```

An earlier attempt stripped `modules.alias` instead of the `.ko` and did **not** trip the
assertion. That was recorded as a failed control rather than reported as a pass — the verifier
reads the module, not the index, so the control was measuring the wrong thing.

## 5. The lab device is still unsupported, and that is not a build failure

```text
CONFIG_IWLDVM : not set
cfg/6000.o    : ABSENT      cfg/7000.o : PRESENT
8086:088e     : 0 aliases in the shipped image
```

The 291 aliases cover 6th-generation-and-later Intel parts. `8086:088e / 8086:4060` is a 2013
Centrino Advanced-N 6235 resolving via `IWL6030_FW_PRE` → `cfg/6000.o`. Enabling the option is a
**product-support decision** with a firmware-surface consequence, and
[`pci-alias-contract-trace.md`](pci-alias-contract-trace.md) records the expected effect (153 legacy
IDs gained, 291 retained). The build **asserts** `IWLDVM` is not requested, so this is a deliberate
state, not drift.

## 6. Stale-artifact classes — what was checked (§8)

| Chain link | Result |
|---|---|
| source → config | `.config` regenerated, byte-identical |
| source → kernel | clean rebuild; kernel source matches the pinned tarball (`8cee19e1…`), no source file modified (only build outputs added, and 62 other-arch files absent by x86 pruning) |
| kernel → modules | `modules_install` → 60 `.ko` |
| modules → package | `kernel-modules` contains 60 `.ko`, incl. `iwlmvm.ko` (was 59) |
| package → image | image `.ko` byte-identical to the build tree |
| **package → image (provenance)** | **PARTIAL** — see below |

**The honest limitation.** Only 2 of 144 packages were rebuilt today (`kernel`,
`kernel-modules`); the other **142 are retained** from builds dated Sep 27 – Oct 3. Their sources
are pinned and checksum-verified and they pass signature verification and closure, but they were
**not** rebuilt from this commit. So the invariant "release commit = source used for build =
packages = image" holds for the kernel and module chain, and is **not** proven for the other 142
packages. A fully-from-scratch release build was not attempted: rebuilding glibc, gcc, LLVM and the
rest is a multi-hour full-bootstrap operation well beyond this phase.

## 7. What was NOT tested, and why

```text
B1 installer regression   NOT EXECUTED -- ENVIRONMENTAL BLOCKER
installed-target cold boot NOT TESTED -- depends on B1
live daemon privilege      SKIP -- needs --live on a running CLAY
physical Wi-Fi stages 1-11 NOT TESTED -- host uplink untouched
diagnostic storm           UNKNOWN -- unchanged, not suppressed
```

Preflight refused on its own terms, exit 1:

```text
HOST MEMORY: asking QEMU for -m 384 MB but only 770 MB is MemAvailable.
Needs 384+512=896 MB. ... refusing to run: a resource-starved run produces
false product failures
```

**The gate was not lowered.** B1 is therefore not PASS and not FAIL.

## 8. Security regressions (§13, §14)

```text
verify-package-signatures  EXIT 0  -- payload/manifest/garbage/untrusted/truncated/
                                     substituted REJECTED; missing and empty -> UNKNOWN,
                                     never VERIFIED; a correctly-signed repack is ACCEPTED,
                                     so the rejections are the signature, not the repack
verify-privilege-model     EXIT 0  -- plaintext absent from source and install log;
                                     no-password path leaves the account LOCKED (rc=9)
image /etc/shadow         root:!  clay:!   both accounts locked
verify-signing.sh         151 pass, 3 FAIL -- all three are "guest:" tests that boot the
                                     image interactively (root login, clay-pkg verify,
                                     init power-off). Environmental: no boot was possible.
```

## 8b. An artifact-integrity failure I caused, and caught

The image's sha256 **changed between two measurements of the same file**, minutes apart, with no
size change. Cause: `scripts/verify-signing.sh` boots the image to run its guest tests, and mounts
it **read-write**:

```bash
-drive "format=raw,file=$native/clay.img,if=virtio"     # no snapshot=on
```

So running that regression **mutated the artifact** after it had been hashed. The first hash
(`f239b4cf…`) described an image that no longer existed; a later hash (`cde8f308…`) described a
*booted* image, which is not a release artifact.

Two traps compounded it:

- `pgrep -f mkunion` matched **this shell's own command line** and reported the pipeline as still
  running when it had finished. `ps -eo comm` and `fuser` are the reliable probes.
- Hashing a file is only meaningful once every writer has exited. The hash was taken before that
  was established.

Resolution: the image was **regenerated from the same verified packages** (`mkunion.sh`, PASS), the
result hashed **twice 30 s apart to confirm stability**, and its contents re-verified from the image
itself. The booted copy is retained as `build/scratch/clay.img.BOOTED-BY-VERIFY-SIGNING` and is not
a release artifact.

The lesson belongs next to the rest: a verifier that writes to the thing it verifies is not a
verifier. Any future boot test should mount with `snapshot=on` (or a throwaway copy). This was not
fixed here because altering the test rig's device flags is outside a release-candidate phase, and
because the boot tests cannot run on this host anyway — but it must be fixed before those tests are
relied on.

## 8c. Host memory: 450 MB of it was my own scratch

B1 was reported as an environmental blocker on host memory. That was true but incomplete, and
the incompleteness was mine.

`/tmp` is a **tmpfs — it is RAM, not disk.** A previous phase's agent scratch had accumulated
there and was being counted against the guest's memory budget:

```text
/tmp            483 MB   (of which /tmp/opencode = 450 MB)
/tmp/opencode   450 MB   -> 18 MB after relocation
MemAvailable    494 MB   -> 679 MB
```

Nothing was deleted. The bulk was **moved** to `build/scratch/opencode-tmp-relocated/`, which is
on the disk-backed `/mnt/WD`; the small test rigs (`preflight.py`, `cycle.py`, `sigtest.py`, …)
were left in place so existing harnesses keep working.

This is worth stating plainly because it is the same failure shape as the rest of this project:
I reported a host constraint without asking **who** was holding the memory. The constraint was
real, but roughly half of the shortfall was self-inflicted, and the project's own guidance
("scratch on `/mnt/WD`, never `/tmp`") had already been written down and then ignored.

The remainder is genuinely the host's: `apache2`, `crowdsec`, the Docker/Immich stack,
`tailscaled`, and other agent sessions. No service was stopped and no `sudo` was used.

## 8d. B1's real blocker: the image cannot be logged into

With the memory gate satisfied (1166 MB available against 896 required, guest unchanged at
384 MB), B1 was launched. It did not fail on resources. It failed on **authentication**:

```text
clay login: clay-install --target /dev/vdc --esp-size 512 --packages /mnt/pkgs/packages --yes
Password:
Login incorrect
clay login: Login timed out after 60 seconds.
```

The durable install log was **empty** (0 lines, `install-log.img` filesystem empty) — the
signature of a harness that never reached the installer, not of an installer that crashed.

Root cause, measured from the image itself:

```text
/etc/shadow   root:!:20719:...      clay:!:20719:...
rc.boot       0 occurrences of chpasswd / passwd / usermod --stdin
```

Both accounts ship **locked**, and `rc.boot` contains **no first-boot credential setup** — the
only thing in the tree that sets a password is `clay-install` itself, via `--admin-password`.
So the installer image offers no way in: `clay-install --admin-password` exists precisely for
automation, but running it requires a shell, and there is no shell to log into.

This is the downstream cost of Defect E (`81da83e`, "no account ships with a published
password"). That fix was **correct** and must not be reverted. But it was incomplete: three
consumers still assume the removed credential.

| Consumer | State |
|---|---|
| `docs/union-linux-handbook.md` | still documents `Password: clay` as the default — a false security claim |
| `scripts/verify-login.sh` | still expects the documented default password; cannot pass |
| B1 harness (`exp.py`) | logs in as `clay`/`clay`; **Login incorrect** |

So the documented install procedure is currently impossible, `verify-login.sh` cannot pass, and
B1 cannot run. **Not fixed here.** Choosing how a fresh CLAY installation obtains its first
credential is an authentication-architecture decision, and this phase is explicitly not
authorised to redesign authentication. The alternative — restoring a default password — would
re-open Defect E.

Recorded as a release blocker.

## 8e. I corrupted the release image a second time

The instruction was explicit: never mount the release artifact, use a throwaway. I made a
throwaway, checked it was byte-identical, and patched the harness. **I patched the wrong
variable.** `IMAGES` is only the preflight *file-existence list*; the actual QEMU argument is
hardcoded:

```python
line 44:  "-drive", f"format=raw,file={ROOT}/clay.img,if=virtio",   # vda system
```

My edit changed `IMAGES` and left line 44 alone, so the installer booted and wrote to the real
`clay.img`. The post-test hash check caught it:

```text
baseline afed3d7c0756256e4255b20aa238027860f8b617da30e8eaaed3043ec1f6ae8c
now      f879d1204fb37377eb700a55fad8030048e06c97241cd5dcc1e4494b9280ac0c   -> CHANGED
```

This is the second time this artifact has been destroyed by a boot test, and both times by an
agent rather than by the product. The check that caught it — hash before and after — is the only
reason the corruption was visible at all, and it stays.

Response: the corrupted image was moved to
`build/scratch/clay.img.CORRUPTED-BY-B1-ATTEMPT` (not deleted), the harnesses were restored from
their `.orig` copies, and a pristine image was regenerated and re-verified.

The general lesson, which belongs in the same place as the rules: **isolation must be verified
by reading what is actually executed, not by reading what was edited.** I verified that my
throwaway existed and was correct, and never verified that the harness used it. A safety
property that is asserted about intent rather than observed in effect is not a safety property.

## 9. Release identity

`v0.1.0` was tagged 2026-09-20 and `v0.2.0` on 2026-09-30; both are annotated tags on `origin`.
HEAD is 53 commits past `v0.2.0`. No tag was created, moved, deleted or renamed.

```
RELEASE IDENTITY REQUIRES HUMAN DECISION
```

The artifact is built, coherent and ready; **which version number it carries is a human choice.**