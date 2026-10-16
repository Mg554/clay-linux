# CLAY — Review Diagnosis (Steps 2–4)

Reviewer stance: independent, read-only on source. Every claim below cites a file:line, a command
output, or is explicitly marked **NOT VERIFIED**. Written 2026-10-14.

---

## 0. Premise corrections (the brief was stale)

| Brief said | Measured | Evidence |
|---|---|---|
| HEAD `0c74d0c` "Phase 11 (part 1)" | HEAD is **`104b30a`** (2026-10-14), **100 commits** after `0c74d0c`; `git describe` = `v0.2.0-73-g104b30a`; 138 commits total; tags `v0.1.0`, `v0.2.0` | `git rev-parse HEAD`, `git rev-list --count 0c74d0c..HEAD` |
| ~65 modified files, empty `--ignore-cr-at-eol` diff | **0 modified files.** `git status` shows only untracked `scripts/__pycache__/` | `git status --porcelain` → 1 line |
| Possible CRLF artifact | `core.autocrlf=input`. `git ls-files --eol`: 188 files `i/lf w/lf`, 7 binary/empty, **0 CRLF** in index or worktree | `git ls-files --eol \| sort \| uniq -c` |
| `CLAUDE_REVIEW.md` | **Absent** (not in root or `docs/`) | `find . -iname 'CLAUDE_REVIEW*'` |

**CRLF verdict: no blocker.** No `.sh` or init script has CRLF line endings.

**Environment constraint hit during this review:** the user's `/tmp` tmpfs quota (1508 MB) is full.
`/tmp/opencode` holds 1.5 GB. Any tool that writes to `/tmp` fails with EDQUOT. That includes
`mkunion.sh` (the same failure is recorded in the README for 2026-10-01) and several verifiers that
hardcode `/tmp/opencode/...`. I ran every command with `TMPDIR` set to the job scratch directory.
I did not touch `/tmp/opencode`.

---

## Step 2 — Reconstructed state

### 2.1 What the project actually is today

The README header still says "Phase 11 COMPLETE". The real state, per commits and `docs/release-*.md`:
- Phases 12–17 are done: Wayland/sway desktop, D-Bus, PipeWire, GTK3, LLVM, chrony, a framebuffer and an ISO pipeline.
- `v0.2.0` was tagged 2026-09-30.
- The work since then is the ROADMAP's Phase A1/B1: the `clay-install` installer, firmware, iwlwifi, and package-signature remediation.
- The current open item is **B1**: an end-to-end installer run in QEMU. It is **INCOMPLETE**. Every commit since 2026-10-08 says so.

### 2.2 Phase table

"Ran" means I executed the verifier during this review. "Not run" gives the reason.

| Phase | Claimed | Evidence in code/scripts | Verified by script? |
|---|---|---|---|
| 0 Bootstrap + QEMU smoke | complete | `scripts/verify-qemu.sh` | not run (boot test; low value) |
| 1 Cross toolchain | complete | `build-binutils-pass1.sh` … `build-gcc-pass2.sh` | **ran `verify-hello.sh` → PASS** (`CLAY-HELLO … running against CLAY glibc`) |
| 2 Native self-hosting | complete | `chroot-pass1-native.sh`, `chroot-pass2-native.sh`, `chroot-base-packages.sh` | not run. `verify-chroot-tools.sh` "settles rootfs from sysroot", which writes into `rootfs/` |
| 3 Kernel + initramfs | complete | `chroot-build-kernel.sh` (748 lines, has alias/object gates) | not run (boot) |
| 4 `.clay` + closure | complete | `mkpkg.sh` (deterministic: `--sort=name --owner=0 --mtime=@$SOURCE_DATE_EPOCH`, `mkpkg.sh:80`) | **ran `pkg-closure.sh packages` → PASS, closure holds over 144, every `SIG OK`** |
| 5 v0.1.0 reproducible | claimed 2026-09-22 | `build-all.sh` (19 steps) | **not re-run since 2026-09-22.** 142 of 144 shipped packages were built from older commits (`release-candidate-verification.md` §6) |
| 6 clay-init PID 1 | complete | `src/clay-init/init.c` (1098 lines) | no automated test; `install-mode-test.c` is a simulation |
| 7–8 GRUB/UEFI, accounts | complete | `mkunion.sh`, `verify-uefi.sh`, `verify-login.sh` | not run. **`verify-uefi.sh` mutates the release image** (H-4). `verify-login.sh` is now a negative test plus 13 SKIPs by design |
| 9 Signing | complete (re-done as Ed25519) | `generate-signing-key.sh`, `clay-install:735`, `clay-pkg.sh:111` | **ran `verify-package-signatures.sh` → 35 pass / 0 fail** |
| 10 clay-pkg remote ops | complete | `clay-pkg.sh` | not run. **The verifier is vacuous**: "not found" counts as PASS (`verify-phase10.sh:143-145`). Code is broken (B-2, B-3) |
| 11 Repo server, hardening | complete | `src/clay-repo-server/main.go` | not run. `verify-repo.sh:22` hardcodes `/tmp/opencode`, which is full. Security gaps: H-2 |
| 12–16 Graphics, bus, audio, net | complete | decisions 0005–0012 | not run (boot + screendump) |
| 17 ISO | **RED by the project's own record** | `mkiso.sh`, `verify-iso.sh` (El Torito `EFI_NOT_FOUND`, root cause unknown) | not run; documented failing |
| A1 Installer (`clay-install`) | in progress; B1 INCOMPLETE | `rootfs/usr/sbin/clay-install` (1788 lines) | **I found and reproduced a new blocker in HEAD (B-1)** |
| A2/B1 Firmware, Wi-Fi | partial | `firmware-curation.py`, `chroot-build-kernel.sh` | **ran `verify-firmware-curation.sh` → 18/0/0**. Physical radio NEVER tested |
| Privilege model | defined | `verify-privilege-model.sh` | **ran → 22 pass / 0 fail / 7 skip** (`--live` needed) |
| Docs graph | "PASS" in matrix | `scripts/check-docs.py` | **ran → FAIL at HEAD**: `docs/consumption-evidence-spec.md` restates a governing rule (added in `104b30a`) |

### 2.3 Artifact vs source

`build/phase2-native/clay.img` is dated 2026-10-11 21:16. Installer fixes landed after it, up to 2026-10-14
(`104b30a`). The latest B1 serial log I found is `build/scratch/phaseF15/serial.log`, dated
2026-10-12. Its lines 490–538 show the image running a **pre-HEAD** `clay-install`:

```
clay-install: MS 011 2-partition-table
clay-install: no readable package manifests under /mnt/clay-packages/packages (found 0).
clay-install: EXIT rc=1 last_ms=2-partition-table
init: no account credential is used or stored; clay-install will      <- respawned
...
clay-install: MS 011 2-partition-table                                  <- again
```

That "no readable manifests (found 0)" check no longer exists in HEAD. **No built artifact
corresponds to HEAD.**

---

## Step 3 — Diagnosis (ranked)

Severity reflects impact on a **daily-usable image**: boot → log in → install a package from the repo
→ upgrade → reboot.

### BLOCKER

**B-1 — `clay-install` dies on the first verified package (regression in HEAD `104b30a`).**
- **Where:** `rootfs/usr/sbin/clay-install:831`, `:852`; the initialiser is at `:1072`.
- **Evidence:** the signature preflight loop does `_n_verified=$((_n_verified+1))`. The counters
  `_n_verified/_n_rejected/_n_unknown` are first assigned at line 1072, ~240 lines later, and the
  script runs under `set -eu`. `git log -S` shows `104b30a` moved the sweep before the destructive
  steps but left the initialiser behind.
- **Reproduction:** lines 36–46, 66–119, 359–363 and 816–856, extracted verbatim, with a stub
  `verify_package` that returns VERIFIED:
  ```
  ==> verifying package signatures
  t.sh: line 89: _n_verified: unbound variable
  rc=1
  --- control: same script with `_n_verified=0; _n_rejected=0; _n_unknown=0` inserted first
    1 package(s) VERIFIED against the trusted keyring
  REACHED-PARTITIONING   rc=0
  ```
  Line 852 would kill it as well (`$_n_rejected` / `$_n_unknown` are never set when every package
  verifies).
- **Impact:** every non-dry-run install with verification on exits 1, with no `DIE` record, before
  partitioning. This is exactly B1's symptom shape (exit 1, section 2, target untouched).
  `verify-package-signatures.sh` misses it because it drives `verify_package()` alone, never the sweep.
- **Smallest fix:** move `_n_verified=0; _n_rejected=0; _n_unknown=0` (line 1072) above line 816.
  Add a test that runs the sweep block, not only the function.

**B-2 — Remote install and upgrade cannot work.** `src/clay-pkg/clay-pkg.sh`
- **No signature is downloaded.** `cmd_install_remote` (`:538-540`), `cmd_upgrade_remote`
  (`:550-552`) and `cmd_upgrade_all` (`:353-356`) download only the `.clay`, then call
  `cmd_install` → `verify_signature`. That dies with `UNVERIFIED …: no signature` (`:116-118`) on
  every remote package.
- **The URL is relative.** The server writes `URL: "/packages/" + name` (`main.go:113`), and
  clay-pkg passes it straight to curl (`:539`). Measured: `curl -sS "/packages/x.clay"` →
  `curl: (3) URL rejected: No host part in the URL`, rc 3.
- **`upgrade-all` reads the wrong field.** It takes `$3` (arch) as the package URL (`:351`); the
  index is `name|version|arch|deps|sha256|description|url`.
- **Never caught:** `verify-phase10.sh:143-145` passes `install-remote` if the output contains
  "not found".
- **Impact:** the "install a package from the repo" and "upgrade" steps of the target loop are
  impossible.
- **Smallest fix:** fetch `${url}.sig`; resolve relative URLs against the repo base; use field 7; check
  the index sha256 before verifying.

**B-3 — `clay-pkg remove` aborts half-way, so `upgrade` destroys packages.** `clay-pkg.sh:239-241`, `:274-276`, `:322-323`
- **The file list contains directories.** It is built from `tar -tf`, which lists `./`,
  `./usr/`, `./usr/bin/` and so on (checked on `nano-9.2`).
- **`rm -f` on a directory returns 1.** That happens inside a `while` loop in a pipeline under
  `set -eu -o pipefail`, so the script exits.
- **Reproduced in a sandbox:** `rm: cannot remove '.../usr/bin/': Is a directory`, `rc=1`, after
  the regular files were already deleted. The state directory (`:288`) and the history log are never
  updated.
- **`upgrade` is remove-then-install with no staging.** Any failure leaves the package gone.
- **Removal is not ownership-aware.** It deletes paths shared with other packages; the project
  itself declares 12 overlaps.
- **Smallest fix:** record files only (`[ -d ] && continue`); remove only paths no other package
  lists; stage the upgrade (extract to a temp root, verify, then swap).

**B-4 — Systems installed by `clay-install` have no package database.**
- **Evidence:** only `scripts/mkunion.sh:279-284` writes `/var/lib/clay/installed/<pkg>/{files,version,arch,deps,manifest}`.
  `clay-install` has **zero** references to `var/lib/clay` (grep).
- **Impact:** on a disk installed by `clay-install`:
  - `clay-pkg list` is empty;
  - `check_deps` fails for every package that has dependencies (`clay-pkg.sh:182`);
  - `upgrade-all` has nothing to upgrade.
- **Status:** static evidence; **confirm on the first installed boot**.
- **Smallest fix:** write the same state from the extraction loop (`clay-install:1119-1149`).

**B-5 — No artifact matches HEAD, and the project has no from-scratch rebuild since v0.1.0.**
- `clay.img` (2026-10-11) predates three days of installer changes (§2.3).
- 142 of 144 packages are carried over from builds dated 2026-09-27 – 10-03
  (`release-candidate-verification.md` §6).
- **Impact:** nothing measured on an image says anything about HEAD.
- **Smallest fix:** a full rebuild after M1. See M2.

### HIGH

**H-1 — Installer-mode refusal and respawn logic in PID 1.** `src/clay-init/init.c`
- **The refusal path is dead code.** `install_storage_blocked` is initialised to 0 (`:647`) and
  never set. On a storage conflict the code clears `install_packages` and **still spawns the
  installer** (`:659-671`, `:765`). Commit `07e688f` says the refusal "now returns -1 without spawning
  anything"; the code does not. Fail-closed currently depends entirely on `clay-install`'s own check.
- **The installer respawns after every exit,** because `install_mode` is never cleared
  (`:1012-1021`). There is no rate limit, while the getty branch has one. F15's serial log shows
  back-to-back respawns.
- **After a *successful* install, init relaunches `clay-install --target X --yes`** against the
  disk it just wrote. Only the interactive password prompt stands in the way.
- **Smallest fix:** set `install_storage_blocked = 1` in the conflict branch; latch install mode
  after the first reap and fall back to getty; rate-limit.

**H-2 — Repo server is not safe to expose to the internet.** `src/clay-repo-server/main.go`
- **Upload is fail-open.** `CLAY_REPO_API_KEY` defaults to `""` (`:269`), and an empty key skips
  auth entirely (`:149-151`). Anyone can upload and overwrite packages.
- **No request limits.** There is no `http.MaxBytesReader`. `ParseMultipartForm(500<<20)` is 500 MB,
  although the comment says 50 MB (`:169`). `ListenAndServe` runs with no Read/Write/Header timeouts
  (`:310-312`), so slowloris works.
- **Writes are not atomic.** `os.Create` truncates any existing package in place (`:212-224`), so a
  concurrent download reads a torn file. Overwriting an existing name/version is allowed. The server
  never checks signatures.
- **Path traversal** is prevented only implicitly, by Go ≥1.17 `multipart.FileHeader.Filename`
  applying `filepath.Base`. There is no explicit check. MEDIUM on its own.
- **Index quality.** "Latest" is a string compare, so `"9.2" > "10.0"` (`:118`). `Deps` is never
  populated. `URL` is relative (B-2). The index is unsigned. TLS is off by default.
- **Write lock during rebuild.** Every upload re-hashes every package while holding the index lock
  (`:56-129`).
- **Smallest fix:**
  - refuse to start with an empty key unless `READONLY=true`;
  - add MaxBytesReader and server timeouts;
  - write to a temp file, then rename;
  - refuse to overwrite an existing name/version;
  - verify the Ed25519 signature on upload.

**H-3 — clay-pkg supply-chain gaps on the client.**
- **TOCTOU in `/tmp`.** Downloads go to a predictable `/tmp/${name}-${ver}.clay` in
  world-writable `/tmp` (`:353`, `:538`, `:550`). It is verified by path, then re-read by path for
  extraction (`:205` → `:242`), so a local user can pre-create or swap the file.
- **The index sha256 is never checked.** The index is unsigned, so an attacker can serve an older
  validly-signed package (downgrade) or withhold updates (freeze).
- **Smallest fix:** use `mktemp -d` with mode 700; verify a copy and extract that same copy; compare
  versions monotonically; check the index sha256.

**H-4 — `verify-uefi.sh` writes to the release artifact.**
- **Where:** `scripts/verify-uefi.sh:19`, `:47` pass `-drive "format=raw,file=$img,if=virtio"` on
  `clay.img`. There is no `snapshot=on` and no disposable copy.
- **Why it matters:** this defect class already corrupted the release image twice
  (`release-candidate-verification.md` §8b, §8e). `verify-signing`, `verify-phase10`, `verify-login`
  and `run-qemu` were moved to `boot-disposable.sh`; `verify-uefi` was not, and `verify-all.sh:97`
  calls it.
- **Smallest fix:** route it through `boot-disposable.sh`.

**H-5 — Source-integrity claims are not what the code does.**
- **No GPG verification exists.** The `fetch-sources.sh` header (item 4) says it verifies GPG
  signatures; the script contains **0 gpg invocations**. The only verification is a mandatory
  sha256 against the pin, which is good.
- **The README claims what the code never did:** "14 GPG Good" and "sha256 + GPG where published".
- **Plain-HTTP, non-upstream pins.** **33 of 158** pins fetch over plain `http://deb.debian.org/...`
  (`docs/versions.md`), which contradicts decision 0002 §4 ("HTTPS from its official upstream").
  The sha256 protects re-fetches, but the pin itself was taken on first use with no recorded
  signature check.
- **Smallest fix:** either implement `gpgv --keyring sources/*.gpg` for the rows that have upstream
  signatures, or delete the claim. Move the 33 rows to HTTPS upstream, or document why not.

**H-6 — Reproducibility is asserted, not measured.**
- **Good parts:** `SOURCE_DATE_EPOCH` and a fixed `--mtime` in `mkpkg.sh:77-80`; `.config`
  regenerates byte-identically (release-candidate §3).
- **Never compared:** no two independent builds have ever been compared
  (`release-readiness-matrix.md` §4, "Reproducibility PARTIAL").
- **`build-all.sh` is stale:** its comments still say "35 runtime packages" (`:45`), and it has
  not been run since 2026-09-22.
- **Status:** NOT VERIFIED rather than broken. Risk: unknown.

### MEDIUM

**M-1 — `clay-install` secondary defects.**
- **Lost error messages, from typo'd unbound variables:**
  - `${bn}` at `:1134` should be `$_bn`;
  - `$pkg` at `:771` should be `$_pkg`.

  Both fire only on failure paths. The script still fails closed, but the explanation is replaced
  by "unbound variable".
- **Broken durable log format:** `instlog "MS %03d %s" …` (`:378`) writes a literal `%03d`, because
  `instlog` is `printf '%s\n' "$*"`.
- **State overwritten:** `sig_state=SKIPPED` at `:1071` overwrites the `ENABLED` set by the
  preflight (`:824`).
- **Bash-only script under a `/bin/sh` shebang:** it uses `pipefail`, `trap ERR` and `set -E`.
  It works only because CLAY's `sh → bash`.

**M-2 — `init.c` small defects.**
- **Uninitialised `struct stat st`:** it is printed at `:871-877` (the "pre-existing
  -Wmaybe-uninitialized"), so the mode shown is garbage.
- **Splash wait can kill an unrelated process:** the loop (`:1073-1089`) treats `waitpid` returning
  -1/ECHILD as "still running". After 8 s it `SIGKILL`s a PID that may have been recycled. PID 1
  sending SIGKILL to an unrelated process is a real if unlikely hazard.

**M-3 — clay-pkg logic errors.**
- **Dependency check false positives:** `grep -qw "$name"` (`:261`); for example, `gcc` matches
  `gcc-libs`.
- **Rollback picks the wrong package:** it derives the name with `cut -d'-' -f1` (`:583`), which
  is wrong for `xkeyboard-config` and every hyphenated name.
- **`upgrade-all` can downgrade:** it treats any version different from the index as an upgrade
  (`:347`).
- **`verify-installed` false alarms:** it expects `path sha mode` lines (`:424`), but `cmd_install`
  writes bare `tar -tf` paths, so every file installed by clay-pkg reports MODIFIED.

**M-4 — Signing key custody.**
- **No passphrase:** the Ed25519 private key `keys/clay-release-ed25519.pem` (mode 600) was
  deliberately created without one (`generate-signing-key.sh:215-219`).
- **Three more copies** sit in `build/scratch/phaseF34/rebuild/keys/` and
  `build/scratch/phaseF35/rebuild{A,B}/keys/`.
- **Not in git:** gitignored by `/build/*` and `keys/`, and never in history
  (`git log --all --diff-filter=A` shows only the `.pub`). Leak risk is through a tree copy; the
  441 GB tree was already rsynced once (README 2026-09-20).
- **No path to revoke or rotate** a key on an installed system.

**M-5 — Docs/code drift.**
- **README:**
  - the status header still says Phase 11;
  - Phase 9 describes GPG `.sig` files and `/etc/clay/clay-pkg-signing-key.asc` (the code uses
    Ed25519 and `/usr/lib/clay/trusted-keys/`);
  - Phase 10 claims `rollback` "reverts a transaction" (it refuses for remove and upgrade,
    `clay-pkg.sh:586-591`).
- **ROADMAP:**
  - says `CONFIG_MODULES` is off, `clay-install` is "absent" and "zero firmware blobs ship" — all
    superseded;
  - C8 cites `docs/decisions/0013`, which does not exist.
- **Handbook:** `union-linux-handbook.md:113` still describes 13 login checks.
- **Walkthroughs:** `walkthroughs.md` stops at Phase 10.
- **`check-docs.py` FAILS at HEAD.**
- **The brief's `CLAUDE_REVIEW.md` does not exist.**

**M-6 — The test harness cannot go green and is partly vacuous.**
- **Hardcoded `/tmp/opencode`:** `verify-repo.sh:22`, `verify-login.sh:28-32`,
  `verify-phase10.sh:14-18` and `p13-status.sh` (which also hardcodes `cd /mnt/WD/testproject`).
  With the quota full they cannot run.
- **Vacuous pass:** `verify-phase10` passes on "not found" (B-2).
- **Never green:** `verify-all.sh` includes the B1-dependent and boot-dependent checks, so it
  cannot be green today.

### LOW

**L-1 — Commit discipline.** `104b30a` changes 12 files (+1584/−122), including the installer's
safety ordering, the kernel build and the package driver, under a one-line message. B-1 came in with
it. This contradicts README §0 rule 5.

**L-2 — Shell hygiene, mostly acceptable.**
- Every `rm -rf "$var"` derives from `$project_root` or a fixed absolute path under `set -u`. I found
  no unguarded empty-variable deletes.
- The thirteen 3-line `build-<pkg>.sh` wrappers lack `set -e`; they only exec `build-temp-tools.sh`.
- Verifiers omit `set -e` deliberately (they count results).

**L-3 — Repo hygiene.**
- `scripts/__pycache__/` is untracked and not ignored.
- `rehearsal-v0.1.0/` is a 43 GB stale tree.
- `build/scratch/` holds many full rootfs copies.

### Not audited (stated, not implied clean)

- Kernel `.config` line by line. Only the gates in `chroot-build-kernel.sh` were read.
- `chroot-pkg-all.sh` recipe by recipe (3730 lines). Only its `rm -rf` and flag usage were checked.
- `clay-busd.c`, `clay-privdrop.c`, `clay-splash.c`.
- `mkunion.sh` beyond the state-writing block.
- `rc.boot` in depth.

### Verifiers: ran vs skipped

| Script | Ran? | Result / reason |
|---|---|---|
| `verify-hello.sh` | ran | PASS |
| `pkg-closure.sh packages` | ran | PASS (144, all signatures OK) |
| `verify-package-signatures.sh` | ran | 35/0 PASS |
| `verify-privilege-model.sh` | ran | 22/0/7 skip |
| `verify-firmware-curation.sh` | ran | 18/0/0 |
| `check-docs.py` | ran | **FAIL** (1 problem) |
| reproduction of B-1, B-3 | ran (sandbox, job dir) | confirmed |
| `verify-qemu/uefi/login/signing/phase10/gfx/iso`, `run-qemu.sh` | skipped | boot QEMU. `verify-uefi` writes `clay.img` (H-4); others need guest interaction or a long runtime |
| `verify-repo.sh` | skipped | hardcoded `/tmp/opencode` on a full quota; binds a port |
| `verify-chroot-tools.sh`, `build-all.sh`, `chroot-*`, `mkunion.sh`, `mkiso.sh` | skipped | write into `rootfs/`, `build/` or images; multi-hour |
| `verify-pci-aliases.sh`, `verify-firmware-device-trace.sh` | skipped | not on the critical path; recorded results exist |

---

## Step 4 — Plan to a daily-usable image

**Target loop:** boot in QEMU → log in → `clay-pkg install-remote` from the repo → `upgrade` → reboot,
with the package state surviving.

**The ISO is not on this path.** El Torito boot fails (`EFI_NOT_FOUND`, root cause unknown). The
GPT+ESP `clay.img` already boots under UEFI (OVMF) and can be `dd`'d to a USB stick. So the first usable
release ships the **disk image plus installer mode**, and the ISO is M8.

**Estimates** assume this host: 4 cores, 3.7 GB RAM, a full `/tmp` quota. Items marked *guess* have
no measured basis.

| M | Name | Entry | Work | Exit criterion (must return 0) | Closes | Days |
|---|---|---|---|---|---|---|
| **M0** | Unblock the bench | — | Free the `/tmp` quota (user decision: `/tmp/opencode` belongs to another agent). Replace hardcoded `/tmp/opencode` in the verifiers with `${TMPDIR:-/tmp}`. Fix the `check-docs` failure. Add `scripts/__pycache__/` to `.gitignore` | `python3 -I scripts/check-docs.py && bash scripts/verify-package-signatures.sh` | M-5 (part), M-6 (part), L-3 | 0.5 |
| **M1** | Installer correctness | M0 | Fix B-1 (move the counters). Fix M-1 (`$_bn`, `$_pkg`, instlog format, `sig_state` reset). Extend `verify-package-signatures.sh` to drive the **preflight sweep** with 3 good packages and 1 bad one | `bash scripts/verify-package-signatures.sh` (new sweep cases included), and `bash -n rootfs/usr/sbin/clay-install` | B-1, M-1 | 0.5–1 |
| **M2** | Artifact chain = HEAD | M1 | Fix H-4 first (`verify-uefi` → `boot-disposable.sh`). Then `chroot-pkg-all.sh` (all 144) → `mkunion.sh` → hash the image twice, 30 s apart. Ideally a clean-checkout `build-all.sh` | `bash scripts/pkg-closure.sh packages && bash scripts/verify-uefi.sh`, and `sha256sum clay.img` stable before and after `verify-uefi` | B-5, H-4 | 1–3 (*guess*; the full bootstrap was multi-hour on this host and LLVM/Mesa dominate) |
| **M3** | Installer mode end to end (B1) | M2 | Fix H-1: set `install_storage_blocked`, latch install mode after the first reap, rate-limit. Let the credential come from the package media (`--admin-password-file` on `clay.packages`), so B1 needs no typing. Write `/var/lib/clay/installed` from the extraction loop (B-4) | One B1 cycle: `INSTALL_EXIT rc=0`, `EXTRACTION_COMPLETE 144/144`, host `e2fsck -fn` rc 0 on the target, cold boot of the target alone → `CLAY-INSTALLED-ROOT-OK` → root login with the chosen password succeeds. Then 3 consecutive cycles | H-1, B-4 | 1.5–3 (*guess*: B1 has eaten a week so far) |
| **M4** | clay-pkg correctness | M3 (needs a populated DB) | Fix B-2 (download `.sig`, resolve URLs, field 7, check index sha256), B-3 (files only, ownership-aware removal, staged upgrade), H-3 (`mktemp -d`, verify-then-extract the same copy, monotonic versions), M-3. Add `scripts/verify-clay-pkg.sh` running against a **bwrap root copy**: install / remove / upgrade / rollback / tampered-sig / downgrade-refusal | `bash scripts/verify-clay-pkg.sh` | B-2, B-3, H-3, M-3 | 2–3 |
| **M5** | Repo server minimum hardening | M4 can proceed in parallel | Fix H-2: refuse an empty key unless READONLY; MaxBytesReader (≤ the 512 MB largest package); `http.Server` timeouts; temp file + rename; no overwrite; Ed25519 verification on upload; absolute or base-relative URL contract agreed with the client; numeric version compare; deps from the manifest. TLS through a reverse proxy, documented | `bash scripts/verify-repo.sh` with new negative cases (empty key refused, oversize 413, overwrite 409, bad sig 400) | H-2 | 1–2 |
| **M6** | The daily loop, in QEMU | M3, M4, M5 | New `scripts/verify-daily-loop.sh`: boot a disposable copy of the installed target → log in → `clay-pkg sync` against `clay-repo-server` on the host (`10.0.2.2:8080`) → `install-remote <leaf pkg>` → publish a bumped version → `upgrade-all` → `reboot` → check the version persisted and `verify-installed` is clean | `bash scripts/verify-daily-loop.sh`, 3 consecutive runs rc 0 | the user's definition of "usable" | 1–2 |
| **M7** | Release | M6 | Fix doc drift (M-5, H-5: implement gpgv or delete the claim; HTTPS pins). Choose the version identity (human decision: `v0.3.0` is the obvious candidate; `v0.1.0`/`v0.2.0` are taken). Record a hash. Optionally a second independent build compared byte for byte (H-6) | `python3 -I scripts/check-docs.py && bash scripts/fetch-sources.sh && bash scripts/verify-all.sh` (with documented SKIPs only) | M-5, H-5, (H-6) | 1 (+2–3 for H-6, *guess*) |
| **M8** (optional) | Bootable ISO | M7 | Root-cause El Torito `EFI_NOT_FOUND` (already bisected to GRUB `BOOTX64.EFI` over El Torito) | `bash scripts/verify-iso.sh` | Phase 17 RED | 2–5 (*pure guess*: the root cause is unknown) |

**Critical path:** M0 → M1 → M2 → M3 → M4 → M6 → M7. That is **≈ 8–14 working days** without M8 or H-6.
The wide range comes from M2 and M3, where this project's own history shows repeated multi-day
surprises.

### Explicitly OUT of scope for the first usable release

- Display manager or graphical login; browser; file manager; settings panel; screen lock. The
  existing sway session stays as it is.
- Wi-Fi association and any physical-hardware validation. `IWLDVM` / legacy Intel. Bluetooth.
  Audio validation.
- Live ISO and rescue media (M8 is optional). BIOS/legacy boot.
- Secure Boot, dm-verity, LUKS, SELinux/AppArmor, fwupd, SBOM, phased update channels.
- A dependency solver (only closure checking), multi-repo priority, delta updates.
- Key ceremony with an HSM. A documented dev-key policy and a revocation-by-package-update path are
  enough for a first release.

### Unresolved human decisions (blocking specific milestones)

1. **M0:** whether `/tmp/opencode` (1.5 GB, another agent's scratch) may be moved or cleared.
2. **M3:** how installer mode receives the first credential. The project's own record
   (`installer-auth-architecture.md`) leaves this to the user.
3. **M7:** the version identifier for the release.
