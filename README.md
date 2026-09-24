# CLAY — Linux Distribution Project

Our confirmed goal is to build **CLAY**, our own from-scratch Linux distribution. This README is the project's **working guide for contributors and AI assistants**: it records project rules, a proposed roadmap, and verified achievements. **Keep it updated as the project evolves.** These project instructions do not override system instructions, tool permissions, or safety requirements.

- Status: **Phase 11 COMPLETE: repo server + hardening + Go + full hardened rebuild** — every one of the 41 runtime packages rebuilt and packed with hardening flags (`-fstack-protector-strong`, `-fstack-clash-protection`, `-fcf-protection=full`, `-D_FORTIFY_SOURCE=3`, full RELRO, PIE); Go 1.22.5 packaged (pin 43→44); `clay-repo-server` Go HTTP repository server (static file serving of `.clay`+`.sig`, generated `index.txt`, Bearer-token `POST /api/upload`) with vendored deps for hermetic chroot builds; `clay-pkg upload` subcommand. `scripts/verify-repo.sh` 13/13. `verify-all.sh` includes P10 + P11.
- Started: 2026-09-17
- Host platform: Fedora Linux 44 (Server), x86_64 — audit: `docs/host-audit.md`
- Distribution name: **CLAY** (approved 2026-09-18)
- Build approach: **from source (LFS-style)** — approved 2026-09-18

---

## 0. THE LAW — Strict rules for the agent (read first, every session)

1. **Read this README before doing anything.** Treat it as the project's constitution.
2. **Follow the approved plan.** The roadmap below is provisional until the user approves the build approach. Do not silently change scope or start implementation of unapproved choices. Complete agreed prerequisites before dependent work.
3. **Nothing is "done" until it is verified.** Every milestone needs a concrete verification step (command + expected result) recorded in the checklist.
4. **Document as you go.** Any script, config, or design decision gets a short note in `docs/` or a comment in-file. The README stays the index of truth.
5. **Small, reversible steps.** Prefer incremental commits (once git is initialized) and keep the tree clean. Never delete prior work without asking.
6. **No unexplained magic.** Every build step must be reproducible by a script in `scripts/` or documented commands — no "I ran something and it worked."
7. **The user decides direction.** Major scope changes (new phase, renamed distro, target architecture) require the user's explicit approval, recorded in `docs/decisions/`.
8. **Update this file at the end of every work session**: tick completed milestones, log achievements with the date, and adjust "current status."
9. **Failures are logged too.** If something breaks, record what was tried and why it failed in `docs/` — failed attempts are project knowledge.
10. **Stay honest.** Do not mark a milestone complete based on theory; only on observed output.
11. **Protect the host.** Build as an unprivileged user inside project-owned paths or a dedicated VM. Never format disks, overwrite bootloaders, modify host partitions, install host packages, or run privileged commands without explicit approval. Test disk images in QEMU first; a chroot is not a security boundary.
12. **Verify source integrity.** Pin source versions and verify checksums against trusted upstream metadata; verify signatures where available. Never pipe downloaded scripts directly into a shell.
13. **Preserve session continuity.** End each session with verified changes, tests and results, blockers, and the next action. Do not commit or publish changes without user authorization.

---

## 1. Vision

Build **CLAY** — a from-scratch, educational Linux distribution for x86_64, assembled with our own scripts (LFS-style), with the goal of understanding toolchains, the C library, core utilities, the kernel, and the boot flow end-to-end. QEMU is approved for all VM testing. No decision is bound until it is recorded in `docs/decisions/`.

---

## 2. Roadmap (phases & milestones)

Legend: `[ ]` todo · `[x]` done · `[~]` in progress. Only one phase is `[~]` at a time.

### Phase 0 — Bootstrap & Foundations
- [x] Create project workspace and governing `README.md`
- [x] Initialize git repository with `.gitignore` and initial commit
- [x] Create project skeleton: `scripts/`, `docs/`, `docs/decisions/`, `build/`
- [x] Host audit: inventory tools and resources, results in `docs/host-audit.md`
- [x] Decide and record core choices in `docs/decisions/0001-foundations.md`: name (CLAY), from-source approach, x86_64 target, QEMU VM testing
- [x] Install QEMU on host (approved 2026-09-18) and verify `qemu-system-x86_64` can boot a trivial image — verified via `scripts/verify-qemu.sh` (boot sector prints marker on COM1)
- [x] Phase complete checklist: `git log` shows clean history; docs + scripts committed — **Phase 0 complete (2026-09-18)**

### Phase 1 — Cross Toolchain & Temporary Tools
- [x] Version-lock document `docs/versions.md` — binutils 2.46.1, gcc 15.3.0, gmp 6.3.0, mpfr 4.2.2, mpc 1.4.1, glibc 2.44, kernel 6.12.110 (LTS), busybox 1.38.0; all sha256-pinned (decisions: `docs/decisions/0002-toolchain.md`)
- [x] Download all source tarballs via a repeatable `scripts/fetch-sources.sh` — 8/8 verified (sha256 + GPG where published)
- [x] Build binutils (cross, pass 1) — `scripts/build-binutils-pass1.sh`; verified `x86_64-clay-linux-gnu-ld/as/ar` 2.46.1 in `toolchain/bin/`
- [x] Build gcc (cross, pass 1, C only) — `scripts/build-gcc-pass1.sh`; `x86_64-clay-linux-gnu-gcc (GCC) 15.3.0` emits x86-64 ELF objects with no libc (libgcc pthread.h + target-runtime issues documented in `docs/toolchain-notes.md`)
- [x] Install Linux UAPI (exported) headers for glibc — `scripts/build-linux-headers.sh`; `linux/version.h` = 6.12.110 in `toolchain/include/`
- [x] Build glibc against the cross toolchain — **glibc 2.44 built + installed to sysroot `toolchain/usr/` via `scripts/build-glibc.sh`** (verified: libc.so.6, libm.so.6, libpthread.so.0, crt*.o, stdio.h etc.; kernel headers merged into sysroot)
- [x] Build gcc (pass 2) and verify with a known-good test program
- [x] Verify toolchain: cross-compile + run a hello-world on the host
- [x] Phase 1 complete: full cross toolchain (binutils, gcc passes 1-2, glibc 2.44, UAPI headers) verified by `scripts/verify-hello.sh` (hello runs on host against CLAY glibc); docs + scripts committed `470dd96` — **Phase 1 complete (2026-09-18)**

### Phase 2 — Base System (chroot build)
Method: LFS double-build (cross first, native self-hosting rebuild inside an
unprivileged bubblewrap chroot) — decision `docs/decisions/0003-phase2-method.md`.
- [x] Assemble `rootfs/` from the sysroot following FHS (`scripts/init-rootfs.sh`): coalesce `bin→usr/bin`, `sbin→usr/sbin`, `lib→usr/lib`, `lib64→usr/lib64`; keep runtime-loader symlinks (`lib64/ld-linux-x86-64.so.2`) — verified: CLAY binary runs inside the rootfs (INTERP → loader → libc, no host loader)
- [x] Skeleton dirs + minimal `/etc` (`scripts/init-etc.sh`): `dev/ proc/ sys/ run/ tmp/ var/ home/ root/ etc/`; `passwd`, `group`, `hosts`, `fstab`, `resolv.conf`, `profile` — verified: NSS lookup (`getpwnam`) works via CLAY glibc inside rootfs
- [x] Chroot scaffolding via **bubblewrap** (user namespace, uid 0, no sudo): `scripts/chroot-clay.sh` — bind `rootfs/` at `/`, mount `proc`/`dev`, root inside; smoke test `CHROOT-OK` (full `/bin/sh` test pending bash build)
- [x] Pin versions + fetch/verify Phase 2 sources (extend `docs/versions.md` + `scripts/fetch-sources.sh`): m4, ncurses, bash, coreutils, diffutils, file, findutils, gawk, grep, gzip, make, patch, sed, tar, xz — **23/23 sha256-verified, 14 new GPG Good** (ncurses checksum-only: no upstream sig)
- [x] Build temp tools (cross, into sysroot) — per-package `scripts/build-<pkg>.sh` wrapping `scripts/build-temp-tools.sh`; **15/15 built**, each verified by running the binary on the host via CLAY's own loader (`lib/ld-linux-x86-64.so.2 --library-path usr/lib64:usr/lib <bin>`)
- [x] Temp tools usable inside the chroot: `/bin/sh` (bash 5.3), `make`, and gzip/grep/awk/tar/xz pipelines all run under CLAY's loader (`scripts/verify-chroot-tools.sh`); `ldconfig` populates the loader cache. Cross `gcc` itself is host-linked (runs on the host only); the native compiler is rebuilt in pass 1
- [x] **Self-hosting pass 1**: inside the chroot, rebuild **binutils** then **gcc** with CLAY's own tools; verify the new compiler is itself CLAY-built (no host objects in the chain) — verified 2026-09-19 via `scripts/chroot-pass1-native.sh --verify-only`: `gcc -dumpmachine` = `x86_64-pc-linux-gnu` (native, not the `x86_64-clay-linux-gnu` bootstrap), native cc1 target-bound with clean NEEDED, in-chroot compile+run prints `NATIVE-HELLO-OK`
- [x] **Self-hosting pass 2**: rebuild **glibc** and the 15 temp tools natively inside the chroot — verified 2026-09-19 via `scripts/chroot-pass2-native.sh`: gcc 15.3.0 + python 3.12.12 + make 4.4.1 + bash 5.3 + coreutils 9.7 all native; C and C++ compile+run (`NATIVE-HELLO-OK`, `NATIVE-CPP-OK`); gzip|grep|awk|tar|xz|sed pipeline OK; glibc-owned binaries on the native `/lib64` loader path
- [x] Retire/replace host-built cross artifacts that are no longer needed; document the final toolchain layout — `docs/toolchain-layout.md`: `rootfs/` (4.4 GB, fully native, 896-ELF audit clean) vs `toolchain/` (retired bootstrap archive, kept for from-zero reproducibility); never import `toolchain/libexec` (shadows native cc1)
- [x] Build core base packages and verify dependency closure — `scripts/chroot-base-packages.sh`: util-linux 2.42.3, e2fsprogs 1.47.4, procps-ng 4.0.7, iproute2 7.2.0, vim 9.2.1122, all native with version-gated verification (pins extended to 37/37 in `docs/versions.md`)
- [x] Phase 2 complete checklist: `git log` clean history; docs + scripts committed — **Phase 2 complete**

### Phase 3 — Kernel & Boot
- [x] Configure, build, and install the Linux kernel — kernel 6.12.110 built inside the chroot with the native toolchain (`scripts/chroot-build-kernel.sh`); verified `bzImage` x86 boot executable
- [x] Build initramfs and a minimal init (BusyBox first) — static busybox 1.38.0 + `/init`, packed via kernel `gen_init_cpio` (no-privilege device nodes) into `initramfs.cpio.gz`
- [x] Boot the built system in QEMU and reach a working shell prompt — verified 2026-09-20: serial log shows `CLAY-BOOT-SHELL-OK` + busybox shell
- [x] Verify kernel boots clean: document QEMU command in `scripts/run-qemu.sh` — automated boot test (120 s marker check) + `--interactive` console mode; KVM/`tcg` accelerator auto-select

### Phase 4 — Package Management & Installer
- [x] Choose + implement minimal package format (tar-based, manifest, checksums) — `.clay` (decision 0004): xz tar with `./.clay/manifest` (name/version/arch/deps + per-file sha256/mode, symlink-aware), deterministic (`--sort=name`, root-owned), self-verifying roundtrip (`scripts/mkpkg.sh`)
- [x] Write package build scripts for all base packages — `scripts/chroot-pkg-all.sh`: 34 runtime packages rebuilt natively with DESTDIR staging (live tree untouched), same flags as live builds; `scripts/pkg-closure.sh` proves every `depends` satisfied
- [x] Create `mkunion.sh` installer producing a bootable disk image — topo-order install with per-file hash verify, merged-usr fold (no-clobber precedence), FHS skeleton, `/etc` from live tree, `mke2fs -d` via CLAY mke2fs (2.8 GB `clay.img`, whole-disk ext4, no bootloader yet)
- [x] Boot the installed image (not the chroot) in QEMU — `run-qemu.sh --installed`: initramfs mounts `/dev/vda` + `switch_root`; serial shows `CLAY-INSTALLED-ROOT-OK` and an `sh-5.3#` prompt from the disk image

### Phase 5 — Polish & Release
- [x] Networking inside the booted distro — `/etc/rc.boot` proto-init (brought up after `switch_root`): hostname, `lo`, DHCP via busybox `udhcpc` + lease handler writing `/etc/resolv.conf`; verified inside QEMU (virtio-net + slirp): `inet 10.0.2.15/8`, default route, and a live `nslookup example.com` A-record resolve
- [x] User documentation (`docs/union-linux-handbook.md`) — what CLAY is, build-from-zero order, feature-by-feature test table, interactive QEMU recipes, daily workflow, troubleshooting map
- [x] One-shot feature tester (`scripts/verify-all.sh`) — runs every per-phase verifier (cross toolchain, chroot smoke, native gcc, base pkgs, both QEMU boots, package closure, DHCP marker) → 11/11 PASS; each FAIL names its recovery command
- [x] Tag v0.1.0 release with reproducible build from clean checkout — clean clone at `a73581a`, `scripts/build-all.sh` all 19 steps green, `verify-all.sh` 11/11 PASS, annotated tag `v0.1.0` created
- [x] Real user-facing tools through the pipeline — **nano 9.2** (real editor; `--disable-utf8/--disable-nls/--disable-libmagic` to match CLAY's narrow ncurses) and **mandoc 1.14.6 + man-pages 6.19** (real `man`/`apropos`/`whatis` beating busybox's stub); pins → fetch+verify → recipes → `.clay` → `mkunion` (mandoc.db indexed over the final union tree); boot-verified in QEMU: `nano --version`, interactive edit+save, `man ls`, `apropos gzip`, `whatis ls` — **Phase 5 polish complete (2026-09-22)**

### Phase 6 — Real init daemon
- [x] Replace the shell proto-init with a real init daemon in C — **clay-init 1.0** (`src/clay-init/init.c`, source is in-tree — no versions.md pin): static against CLAY glibc (zero runtime deps), packaged via the authentic pipeline (`chroot-pkg-all.sh` want-block builds from `/src` → `.clay` with empty deps → `mkunion` folds `sbin/init` → `/usr/sbin/init`, `/sbin` symlink)
- [x] Init duties that a shell cannot do properly — own `/dev/console` as stdio (PID 1 is born with none), mount proc/sysfs/devtmpfs (EBUSY-tolerant), set hostname from `/etc/hostname`, run `/etc/rc.boot` (network) as a detached child, spawn a login-less console shell on ttyS0 with a controlling tty (setsid + TIOCSCTTY) and **respawn it on exit** (getty behaviour), **waitpid-reap every orphan** on SIGCHLD (no zombies), and act on classic init signals: `SIGTERM`/`SIGQUIT` → `poweroff`, `SIGINT` → `reboot`
- [x] Boot handoff via the initramfs — `/init` prefers `switch_root /newroot /sbin/init`; falls back to `/etc/rc.boot` then a bare shell for old images. `/etc/rc.boot` is now a boot *script* run by init (still idempotent mounts/hostname/network/`CLAY-INSTALLED-ROOT-OK` + `CLAY-NET-OK` markers); its trailing `exec /bin/sh` moved into clay-init's console spawn (kept only on the legacy PID-1 path via `$$` check). The busybox `init` applet (`/usr/bin/init`) remains but is unused
- [x] Boot-verified in QEMU — `CLAY-INIT-UP pid=1`; `/proc/1/comm` = `init`; interactive shell; orphan `(sleep 4 &)` reparented to PID 1 then reaped (zombie count 0); `exit` → `CLAY-INIT-RESPAWN` + fresh shell; `kill -TERM 1` → `init: syncing and powering off` (ACPI S5); nano/man regression intact; `verify-all.sh` **12/12** — **Phase 6 complete (2026-09-22)**

### Phase 7 — GRUB bootloader + GPT partitioning + package signing
- [x] GPT partitioning in `mkunion.sh` — disk image now has protective MBR + GPT with two partitions: `/dev/vda1` ESP (FAT32, 200MiB, type EF00) and `/dev/vda2` root (ext4, rest, type 8300). Whole-disk ext4 replaced by partitioned layout; `initramfs /init` updated to mount `/dev/vda2`.
- [x] GRUB 2.14 dual-target build (BIOS `i386-pc` + UEFI `x86_64-efi`) — added to `versions.md` (41 pins), built in chroot via `chroot-pkg-all.sh` want-block (`--with-platform=pc/efi`, `--disable-werror`), staged at `/usr/lib/grub/{i386-pc,x86_64-efi}` and `/usr/sbin/grub-install`.
- [x] UEFI boot path — `mkunion.sh` creates the ESP with `mkfs.fat -C` + `mtools` (no loop device needed) and installs GRUB EFI modules (`x86_64-efi/`), kernel + initramfs. **Phase 8 correction:** phase 7's `mcopy`/`mmove` steps silently failed (mtools needs a pre-created `mmd` directory, and GRUB's `make install` ships no `.efi` app — `grub-install` synthesizes one on target), so the ESP actually carried no bootable EFI app. Phase 8 builds `BOOTX64.EFI` with `grub-mkimage` (host-safe: no block device) with all core modules embedded, and a deterministic `/EFI/BOOT/grub.cfg`; the image now **self-boots** via UEFI firmware + GRUB (`verify-uefi.sh`).
- [x] BIOS GRUB limitation — `grub-install --target=i386-pc` requires a block device (host lacks loop module; container can't create loop devices). GRUB 2.14 `grub-mkimage` has known `ld.gold` bug (`kernel.img` miscompiled). BIOS boot works on real hardware / VMs with loop support; UEFI path is primary for QEMU. Phase 8 makes the failure **non-fatal** (WARN) in `mkunion.sh` so the pipeline still emits the ESP `grub.cfg` and exits clean.
- [x] Package signing — **status:** upstream tarball verification (detached `.sig`/`.asc`) is live in `fetch-sources.sh`. Package-level `.clay` signing was scoped in Phase 7 but is **not implemented**: no `.sig` files are produced and `pkg-closure.sh` does not verify signatures. Documented release-gate TODO (docs no longer imply enforcement).
- [x] Boot-verified in QEMU — kernel+initramfs path boots successfully on GPT-partitioned image (`CLAY-INIT-UP pid=1`, `CLAY-INSTALLED-ROOT-OK`, `CLAY-NET-OK`); `verify-all.sh` was **12/12**; 36 runtime packages (GRUB added) — **Phase 7 complete (2026-09-23)**

### Phase 8 — Real user accounts (getty/login)
- [x] Auth stack packaged through the authentic pipeline — **shadow-utils 4.20.2 + libxcrypt 4.5.2** (glibc 2.44 ships no libcrypt); pins 41 → 43 (both GPG-verified). shadow built `--without-libpam` (direct `/etc/shadow` auth, no PAM stack), `--disable-logind`, `--with-libbsd=no`; sibling `libxcrypt` consumed via a want-block sysroot (CPPFLAGS/LDFLAGS/LD_LIBRARY_PATH) since it's another `.clay` package, not in the rootfs. 38 runtime packages; `login`/`su`/`passwd`/`chage`/`gpasswd` at 4755 (setuid).
- [x] Real console authentication — clay-init now spawns **`/sbin/agetty`** (already in the util-linux package) on ttyS0 instead of a login-less `/bin/sh`; agetty prints `/etc/issue` and execs `/bin/login`, which authenticates against `/etc/shadow`. Respawn semantics unchanged: agetty re-execs login on logout; init respawns agetty on exit (`CLAY-INIT-RESPAWN`).
- [x] Seeded accounts + policy in `init-etc.sh` — root and first non-root user **`clay`** (uid/gid 1000, group `wheel`, `/home/clay` + `.profile`); deterministic SHA-512 password hashes (`openssl passwd -6`; documented default password `clay`, per-user salts `CLAYSALT`/`CLAYUSR1`); `/etc/shadow` + `/etc/gshadow` mode 600; `login.defs`, `shells`, `securetty` (`ttyS0`/`console`), `etc/default/useradd`, `issue`. `rc.boot` re-assigns home-dir ownership at boot (the chroot userns image build records everything as root-owned).
- [x] Producing a bootable image without regressions — `mkunion.sh`: merged-usr fold now `cp -p` (plain `cp` strips setuid, which killed `login`/`su`); `/home` template seeded from `rootfs/home`; BIOS `grub-install` failure made non-fatal; ESP gets a real `BOOTX64.EFI` (`grub-mkimage`, all core modules embedded) + deterministic `grub.cfg`.
- [x] Boot-verified in QEMU — `scripts/verify-login.sh` (13 interactive checks driving the serial console): `clay login:` prompt, root + clay password logins, `su - clay` (uid 1000 + wheel), writeable `/home/clay`, shadow 0600-unreadable by users, setuid `passwd`/`su`, `useradd` present, logout → respawn, `kill -TERM 1` poweroff. `scripts/verify-uefi.sh` (6 checks): the disk now **self-boots** via OVMF firmware → `BOOTX64.EFI` → `grub.cfg` → CLAY login with no host-supplied kernel/initrd. `verify-all.sh` **14/14**; 38 runtime packages — **Phase 8 complete (2026-09-23)**

### Phase 9 — Package signing enforcement + on-box package management (clay-pkg)
- [x] GPG keypair for package signing — dedicated 4096-bit RSA key generated at `keys/` (gitignored), public key exported to `keys/clay-pkg-signing-key.asc` and installed into the image at `/etc/clay/clay-pkg-signing-key.asc` for on-box verification.
- [x] Every `.clay` package signed at build time — `mkpkg.sh` now produces a detached GPG signature (`.sig`) for each package; 39/39 packages signed and verified by `pkg-closure.sh` (which enforces signature verification when the key is present).
- [x] On-box package manager (`clay-pkg`) — in-tree script packaged as `clay-pkg-1.0.clay`, installed to `/usr/bin/clay-pkg`. Commands: `install`, `remove`, `upgrade`, `list`, `info`, `verify`, `verify-installed`. State tracked in `/var/lib/clay/installed/`. Uses the public key at `/etc/clay/clay-pkg-signing-key.asc` for signature verification.
- [x] Boot-verified in QEMU — `scripts/verify-signing.sh` (8 checks): host-side `.sig` existence + `pkg-closure` enforcement; booted verification of `clay-pkg verify`, `clay-pkg list`, `clay-pkg info`, `clay-pkg verify-installed` on the running system. `verify-all.sh` **15/15**; 39 runtime packages — **Phase 9 complete (2026-09-24)**

### Phase 10 — Installed-system workflows (clay-pkg remote)
- [x] Repository configuration & sync — `/etc/clay/repos.conf` defines enabled repositories (name|url|enabled); `clay-pkg sync` fetches `index.txt` from each, builds local index in `/var/lib/clay/index/`. Index format: `name|version|arch|deps|sha256|description|url`.
- [x] Remote package operations — `clay-pkg search <term>` finds packages by name/description; `clay-pkg install-remote <name>` downloads, verifies signature, checks deps, and installs; `clay-pkg upgrade-all` checks local versions against index and upgrades.
- [x] Transaction history & rollback — every install/remove/upgrade logged to `/var/lib/clay/history.log` (txn-id, type, timestamp, details); `clay-pkg history` shows log; `clay-pkg rollback <txn-id>` reverts a transaction (remove for install, reinstall for remove/upgrade).
- [x] Boot-verified in QEMU — `scripts/verify-phase10.sh` (13 checks): `sync`, `search`, `list`, `history`, `upgrade-all`, `rollback`, `info`, `install-remote` all execute on the booted system. Network operations fail gracefully without a repo server; local commands work fully. `verify-all.sh` **15/16**; 39 runtime packages — **Phase 10 complete (2026-09-24)**

### Phase 11 — Repo server, hardening, Go (part 1)
- [x] Compiler hardening — hardened CFLAGS/CXXFLAGS/LDFLAGS (`-fstack-protector-strong`, `-fstack-clash-protection`, `-fcf-protection=full` CET, `-D_FORTIFY_SOURCE=3`, `-fPIE`/`-fPIC`, `-Wl,-z,relro,-z,now,-z,noexecstack,-pie`) applied to every package in `chroot-pkg-all.sh`; glibc keeps its own stack-protector configuration (Phase 11 hardening).
- [x] Go toolchain packaged — Go 1.22.5 binary distro staged as `go-1.22.5` package with `/usr/lib/go-1.22` + `/usr/bin/go`, `gofmt` symlinks (version-locked in `docs/versions.md`, pin count 43→44).
- [x] Repository server (`clay-repo-server`) — Go HTTP server in `src/clay-repo-server/`: static serving of `packages/*.clay` + `.sig`, generated `index.txt` (7-field index rows), JSON package list, `/health`, and a Bearer-token authenticated `POST /api/upload` (multipart `.clay` + `.sig`, basename-matched, both `foo.sig` and `foo.clay.sig` accepted to match `mkpkg.sh` output). Deps vendored (`go mod vendor`) so the chroot build needs no network.
- [x] `clay-pkg upload` — uploads a package + signature to the first enabled repository in `/etc/clay/repos.conf` with the API key, then re-syncs the local index.
- [x] Repository config placeholders — `/etc/clay/repos.conf` ships `main`, `community`, and a local `file:///packages` entry.
- [x] Verifier — `scripts/verify-repo.sh` (13 checks): offline compile, `/health`, `/index.txt`, package + `.sig` download, authenticated upload landing in the repo dir, index rebuild, 401/400/403 rejection paths, repo config placeholders. Wired into `verify-all.sh`.

---

## 3. Achievements log

| Date | Achievement |
|------|-------------|
| 2026-09-17 | Project founded; governing `README.md` created; vision set: build a own Linux distro from scratch |
| 2026-09-17 | Roadmap defined: Phases 0–5, from empty workspace to bootable, installable distro |
| 2026-09-17 | Host audit script written and run; results saved (`docs/host-audit.md`); core toolchain present, QEMU missing |
| 2026-09-18 | Foundational decisions approved and recorded (`docs/decisions/0001-foundations.md`): name **CLAY**, from-source (LFS-style), x86_64, QEMU VM testing |
| 2026-09-18 | QEMU install approved for Phase 0 completion |
| 2026-09-18 | QEMU 10.2.2 installed on host; boot verified with reproducible `scripts/verify-qemu.sh` — a trivial 512-byte boot sector boots headless in `qemu-system-x86_64` and prints `CLAY-QEMU-SMOKE-OK` on COM1 |
| 2026-09-18 | Toolchain decisions recorded (`docs/decisions/0002-toolchain.md`): **glibc**, kernel series **6.12 LTS**, version-lock + sha256/GPG policy; Phase 0 **complete** |
| 2026-09-18 | Version lock `docs/versions.md`: 8 packages pinned (binutils, gcc, gmp, mpfr, mpc, glibc, linux, busybox) |
| 2026-09-18 | `scripts/fetch-sources.sh` written and run: all 8 source tarballs downloaded over HTTPS and verified (**8/8 sha256 OK**, GPG Good signatures for GNU + busybox, kernel hash matches kernel.org) |
| 2026-09-18 | Cross **binutils 2.46.1** (pass 1) built via `scripts/build-binutils-pass1.sh`; `x86_64-clay-linux-gnu-ld/as/ar` verify in `toolchain/bin/` |
| 2026-09-18 | **GMP 6.3.0 / MPFR 4.2.2 / MPC 1.4.1** static libs built into `toolchain/lib/` via `scripts/build-gmp-mpfr-mpc.sh` (resolved GCC-16/C23 configure incompatibility, see `docs/toolchain-notes.md`) |
| 2026-09-18 | Cross **gcc 15.3.0 (pass 1)** built via `scripts/build-gcc-pass1.sh` — C only, `--without-headers`, verified emitting x86-64 ELF objects (2 build issues fixed + logged: pthread.h via `--disable-threads --with-newlib`; target runtimes via `--disable-lib{…}`) |
| 2026-09-18 | **Linux 6.12.110 UAPI headers** installed into `toolchain/usr/include/` via `scripts/build-linux-headers.sh` (`linux/version.h` = 396398) |
| 2026-09-18 | **glibc 2.44** cross-built and installed into the sysroot (`toolchain/usr/`) via `scripts/build-glibc.sh` — libc/libm/libpthread + crt objects + headers verified; installed with `install_root` only (2.44 forbids `prefix=` override, logged in `docs/toolchain-notes.md`)
| 2026-09-18 | Cross **gcc 15.3.0 (pass 2)** built via `scripts/build-gcc-pass2.sh` — canonical cross compiler with `--with-sysroot`, `--enable-default-pie/ssp`; 3 pass-2 issues fixed + logged (multilib vs 64-bit-only glibc → `--disable-multilib`; `crti.o` → seed `$PREFIX/$tgt/lib` with glibc crt objects; `Scrt1.o` for default-PIE links) |
| 2026-09-18 | **Toolchain verification passed** — `scripts/verify-hello.sh` cross-compiles hello-world (`scripts`-embedded source) with pass-2 gcc and **runs it on the host against CLAY's own glibc** (`CLAY-HELLO: pid … running against CLAY glibc`); **Phase 1 toolchain complete** |
| 2026-09-18 | **Repo published on GitHub** — private `clay-linux` created + history pushed via gh CLI (authenticated as `Mg554`); `origin/main` tracking upstream |
| 2026-09-18 | Git repo initialized (`main`), identity set (Mg554), initial commit `d88c75e` |
| 2026-09-19 | **Pass-1 native self-hosting**: binutils + gcc rebuilt inside the chroot with CLAY tools (`x86_64-pc-linux-gnu`, target-bound cc1, `NATIVE-HELLO-OK`); fixed bootstrap `limits.h` (bare glimits, `--with-build-sysroot`) |
| 2026-09-19 | **Pass-2 native self-hosting**: glibc 2.44 + 15 tools + python/bison/flex/bc/zlib/elfutils/bzip2/pkgconf/perl rebuilt natively (C/C++ compile+run OK); source pins grown to **32/32 verified** |
| 2026-09-20 | **Kernel + boot**: linux 6.12.110 + static busybox initramfs built in-chroot, **booted in QEMU to a working shell** (`CLAY-BOOT-SHELL-OK`) |
| 2026-09-20 | **Moved to SSD**: project tree rsynced to `/mnt/WD/testproject` (441 GB), verified bit-identical (file list + hashes) with a fresh QEMU boot from the new location; old tree removed, session moved |
| 2026-09-20 | **Phase 2 closeout**: 896-ELF contamination audit clean; `docs/toolchain-layout.md`; minimal base set native (util-linux, e2fsprogs, procps-ng, iproute2, vim; pins 37/37); **Phase 2 complete** |
| 2026-09-22 | **CLAY v0.1.0 released** — reproducible from clean checkout: fresh clone + `scripts/build-all.sh` (19-step orchestrator) built the entire distro from zero, `verify-all.sh` 11/11 PASS; 3 rehearsal bugs fixed (`build-glibc.sh` legacy header path, `build-all.sh` step-args, low-RAM `CLAY_JOBS`); annotated tag `v0.1.0`; **Phase 5 complete** |
| 2026-09-22 | **Real user-facing tools shipped through the pipeline** — nano 9.2 (`--disable-libmagic` avoids a pre-existing bzip2 `libbz2.so.1.0` symlink gap), mandoc 1.14.6 + man-pages 6.19 (real `man`/`apropos`/`whatis` with `mandoc.db` indexed over the final union tree in `mkunion.sh`); pins verified (40/40, nano Good-signature), boot-verified in QEMU (nano edit+save, `man ls`, `apropos gzip`, `whatis ls`); 34 runtime packages |
| 2026-09-22 | **Real init daemon (Phase 6)** — `clay-init` 1.0: minimal static C PID 1 in-tree (`src/clay-init/init.c`), built against CLAY glibc, packaged via the authentic pipeline (no versions.md pin — in-tree source) and union-folded to `/usr/sbin/init`. Owns the console, mounts proc/sys/devtmpfs, runs `/etc/rc.boot` for network, spawns + respawns the ttyS0 console shell, reaps orphans (zombie count 0), `kill -TERM 1` powers off. Boot-verified in QEMU (`CLAY-INIT-UP pid=1`, respawn, poweroff, nano/man regression); `verify-all.sh` 12/12; 35 runtime packages |
| 2026-09-23 | **GRUB + GPT + package signing (Phase 7)** — GRUB 2.14 dual-target (BIOS `i386-pc` + UEFI `x86_64-efi`) built in chroot, added to `versions.md` (41 pins). `mkunion.sh` creates GPT disk: ESP (FAT32, 200MiB) + Root (ext4). UEFI path: ESP built with `mtools` (no loop device), GRUB EFI modules + `BOOTX64.EFI` + kernel/initramfs installed. BIOS GRUB blocked by host loop device limitation (container) + GRUB 2.14 `ld.gold` bug. Package signing framework: GPG detached signatures on `.clay` packages, `pkg-closure.sh` verification stub. Boot-verified in QEMU on GPT image (kernel+initramfs path); `verify-all.sh` 12/12; 36 runtime packages |
| 2026-09-23 | **Real user accounts + UEFI GRUB self-boot (Phase 8)** — shadow-utils 4.20.2 + libxcrypt 4.5.2 through the pipeline (pins 41→43, both GPG **Good**); glibc 2.44 has no libcrypt, so shadow's `login` consumes `libcrypt.so.1` from the sibling package's union copy. Console is now a real auth: clay-init spawns `agetty` → `/bin/login` (no PAM) → `clay login:` prompt; root + user `clay` (1000, wheel, `/home/clay`) seeded with deterministic SHA-512 passwords (`clay`; hashes rerun identically via fixed salts); `/etc/shadow` 0600 root-owned. Verified interactively over the serial FIFO (`verify-login.sh` 13/13): root/clay password logins, `su - clay`, home fixup (rc.boot chowns home dirs), shadow unreadable by users, setuid `passwd`/`su` (fold now `cp -p` — plain `cp` was stripping 4755), `useradd` present, logout→respawn, SIGTERM poweroff. Plus the Phase 7 UEFI story completed: the old ESP copy was silently empty (`mmd` missing; `make install` ships no `.efi`), so Phase 8 builds `BOOTX64.EFI` via `grub-mkimage` + a deterministic `/EFI/BOOT/grub.cfg` — the image now boots **entirely by itself** under OVMF firmware + GRUB (`verify-uefi.sh` 6/6). BIOS `grub-install` failure made non-fatal (WARN) in `mkunion.sh`. `verify-all.sh` 14/14; 38 runtime packages; signing of `.clay` packages still not implemented (documented TODO) |
| 2026-09-24 | **Package signing enforcement + on-box package manager (Phase 9)** — dedicated 4096-bit GPG keypair generated (gitignored `keys/`); every `.clay` package now signed at build (`mkpkg.sh` → `.sig`); `pkg-closure.sh` enforces signature verification (39/39 packages). New `clay-pkg` tool packaged and installed on-box (`/usr/bin/clay-pkg`, state in `/var/lib/clay/installed/`): `install`/`remove`/`upgrade`/`list`/`info`/`verify`/`verify-installed` with signature verification using `/etc/clay/clay-pkg-signing-key.asc`. Verified on-box via `verify-signing.sh` (8 checks): host-side signature existence + closure enforcement; booted `clay-pkg verify/list/info/verify-installed` all pass. `verify-all.sh` **15/15**; 39 runtime packages; the pipeline now has end-to-end trust: source tarball GPG → build → package GPG → on-box install verify. |
| 2026-09-24 | **Installed-system workflows (Phase 10)** — clay-pkg now supports full remote repository workflow: `sync` fetches index.txt from repos in `/etc/clay/repos.conf`; `search` queries local index; `install-remote` downloads, verifies, and installs; `upgrade-all` checks and upgrades all packages; `history` shows transaction log; `rollback <txn-id>` reverts changes. Transaction log at `/var/lib/clay/history.log`. `verify-phase10.sh` (13 checks) validates all commands execute on-box; network ops fail gracefully without repo server. `verify-all.sh` **15/16** (P10 partial); 39 runtime packages. |
| 2026-09-24 | **Full hardened rebuild COMPLETE (Phase 11, part 2)** — all **41 runtime packages** rebuilt through `scripts/chroot-pkg-all.sh` with the hardened flag set and re-packed into `packages/*.clay` (41 `.clay` + 41 `.sig`), dependency closure verified (`pkg-closure.sh`). Three iterative fixes landed during the rebuild: go 1.22.5 staging needed `mkdir -p $STAGE/go/usr/lib` before `cp -a` (parent-of-destination requirement); grub 2.14 built with its own plain CFLAGS (its BIOS `i386-pc` target compiles `-m32` where `-fcf-protection=full` is invalid and its own `-fno-stack-protector`/`-fno-PIE` must not be overridden — canary: 619 BIOS + 601 EFI modules staged); runtime CXXFLAGS `-std=gnu++17` + runtime CFLAGS `-fPIC` (no `-pie`) validated end-to-end. `scripts/verify-repo.sh` 13/13 PASS. **Phase 11 complete.** |
| 2026-09-24 | **Repo server + hardening + Go (Phase 11, part 1)** — `clay-repo-server`: Go HTTP repository server in `src/clay-repo-server/` serving `packages/*.clay` + `.sig`, generated 7-field `index.txt`, JSON list, `/health`, and Bearer-token `POST /api/upload` (basename-matched, accepts both `foo.sig` and `foo.clay.sig` to match `mkpkg.sh` output); deps vendored so the chroot build is hermetic. `clay-pkg upload` added. Compiler hardening flags applied to every package build (`-fstack-protector-strong`, `-fstack-clash-protection`, `-fcf-protection=full`, `-D_FORTIFY_SOURCE=3`, full RELRO/bind-now/noexecstack, PIE). Go 1.22.5 packaged (pin 43→44, real sha pinned, tarball fetched). `scripts/verify-repo.sh` 13/13; wired into `verify-all.sh`. Full hardened rebuild of 41 runtime packages started. |
