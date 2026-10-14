# CLAY — Union Linux Handbook

CLAY is a from-scratch x86_64 Linux distribution (LFS-style), built entirely
from source in project-owned directories — no host packages installed, no
root needed (bubblewrap user namespaces + QEMU do all the isolation). This
handbook covers what exists today, how to build it, and **how to test
everything that's been achieved**. The *why* behind every command lives in
`docs/walkthroughs.md`; every failure ever hit lives in
`docs/toolchain-notes.md`.

---

## 1. What exists (status)

| Phase | Deliverable | Scripts |
|---|---|---|
| 0 | QEMU smoke, host audit, decisions | `verify-qemu.sh`, `host-audit.sh` |
| 1 | Cross toolchain (binutils, gcc ×2, glibc 2.44, headers) | `build-*.sh`, `verify-hello.sh` |
| 2 | Self-hosting chroot (native rebuild), 5 base packages | `chroot-pass1/2-native.sh`, `chroot-base-packages.sh`, `chroot-clay.sh` |
| 3 | Kernel 6.12.110 + busybox initramfs, boots in QEMU | `chroot-build-kernel.sh`, `run-qemu.sh` |
| 4 | 34-package `.clay` repo, installer (`clay.img`), installed-disk boot | `chroot-pkg-all.sh`, `pkg-closure.sh`, `mkpkg.sh`, `mkunion.sh` |
| 5 | Networking in the booted system (DHCP + DNS) via `rc.boot`; real user-facing tools (nano 9.2 editor, mandoc + man-pages man/apropos/whatis) | `init-etc.sh`, `chroot-build-kernel.sh`, `chroot-pkg-all.sh`, `mkunion.sh` |
| 6 | Real init daemon (clay-init, static C PID 1): console, mounts, rc.boot as network script, console-shell respawn, orphan reaping, power off | `src/clay-init/init.c`, `chroot-pkg-all.sh`, `init-etc.sh`, `chroot-build-kernel.sh` |
| 7 | GRUB 2.14 bootloader (UEFI on ESP; BIOS blocked: no loop device), GPT partitioning (ESP + root), fetch-side GPG verification | `grub` package, `mkunion.sh`, `chroot-pkg-all.sh`, `fetch-sources.sh` |
| 8 | Real user accounts: shadow-utils + libxcrypt, password console login (agetty→/bin/login, no PAM), first non-root user, setuid passwd/su, UEFI GRUB self-boot | `shadow`/`libxcrypt` packages, `init-etc.sh`, `verify-login.sh`, `verify-uefi.sh` |
| 9 | Package signing enforcement + on-box package manager (clay-pkg): every .clay signed at build, pkg-closure enforces sigs, clay-pkg install/remove/upgrade/list/verify on the running system | `clay-pkg` package, `mkpkg.sh`, `pkg-closure.sh`, `verify-signing.sh` |
| 10 | Installed-system workflows: clay-pkg remote operations (sync, search, install-remote, upgrade-all, history, rollback) | `clay-pkg` package, `verify-phase10.sh` |
| 11+ | Planned: package repository server, delta upgrades, graphical installer | — |

Layout: `sources/` (fetched tarballs, gitignored) · `toolchain/` (retired
cross-toolchain archive) · `rootfs/` (the working system tree, gitignored) ·
`build/phase2-native/` (kernel, initramfs, packages' stage dirs, `clay.img`) ·
`packages/*.clay` (gitignored) · `docs/` (decisions, versions, notes, this
handbook, walkthroughs).

## 2. Requirements

Fedora/any modern Linux, x86_64, ~10 GB disk headroom (built → ~4 GB), plus:
`bwrap` (bubblewrap), `qemu-system-x86_64`, `curl`, `git`, and the host
toolchain (`scripts/host-audit.sh` lists everything). All builds run as your
ordinary user. `/dev/kvm` is optional — QEMU falls back to pure emulation
(slower).

## 3. Building from zero (in order)

**One command for the whole 19-step chain** (this is the release gate):

```bash
git clone <you> testproject && cd testproject
bash scripts/build-all.sh 2>&1 | tee build-all.log   # hours; see step list below
```

A `--steps` flag prints the ordered plan (also below). A failed run resumes
from the last good step: `RESUME_FROM=12 bash scripts/build-all.sh` skips
steps 1–11 (their artifacts must already exist). The correct, complete,
dependency-ordered chain — Phase 1 cross, Phase 2 bootstrap, self-hosting,
then kernel/packages/installer:

```bash
bash scripts/fetch-sources.sh           # 1  downloads + sha256-verifies every pin
bash scripts/build-binutils-pass1.sh    # 2  cross assembler/linker
bash scripts/build-gmp-mpfr-mpc.sh      # 3  exact-math libs for gcc
bash scripts/build-gcc-pass1.sh         # 4  throwaway cross C compiler
bash scripts/build-linux-headers.sh     # 5  kernel UAPI headers
bash scripts/build-glibc.sh             # 6  CLAY's libc, into the sysroot
bash scripts/build-gcc-pass2.sh         # 7  real cross compiler
bash scripts/verify-hello.sh            # 8  proof: CLAY binary runs on CLAY glibc
bash scripts/build-temp-tools.sh all    # 9  15 temp tools (cross, into sysroot)
bash scripts/build-binutils-pass2.sh    # 10 target-bound as/ld (runs in chroot)
bash scripts/build-gcc-pass2-native.sh  # 11 chroot bootstrap compiler
bash scripts/verify-chroot-tools.sh     # 12 settle rootfs + in-chroot tool probe
bash scripts/chroot-pass1-native.sh     # 13 CLAY builds CLAY (native binutils/gcc)
bash scripts/chroot-pass2-native.sh     # 14 native python/libs/glibc/tools/perl
bash scripts/chroot-base-packages.sh    # 15 util-linux, e2fsprogs, procps, iproute2, vim
bash scripts/chroot-build-kernel.sh     # 16 kernel + busybox initramfs (longest single build)
bash scripts/chroot-pkg-all.sh          # 17 41 runtime packages -> packages/*.clay
bash scripts/mkunion.sh                 # 18 verified install -> build/phase2-native/clay.img
bash scripts/verify-all.sh              # 19 every per-phase verifier + both QEMU boots
```

Every script is re-runnable; each verifies its own output before claiming
success.

## 4. Testing what's been achieved

### 4.1 One-shot: everything at once

```bash
bash scripts/verify-all.sh
```

Runs every per-feature check in dependency order (≈ two QEMU boots, ~2-6 min
total) and prints a PASS/FAIL table. Each FAIL names the exact build command
that produces the missing piece.

### 4.2 Feature-by-feature

| Feature | Automated test | Expected |
|---|---|---|
| **P1** cross toolchain | `bash scripts/verify-hello.sh` | `PASS: full toolchain verified` |
| **P2** chroot shell (uid 0 inside, no sudo) | `bash scripts/chroot-clay.sh --smoke` | `CHROOT-OK` |
| **P2** native compiler | `bash scripts/chroot-clay.sh /usr/bin/gcc -dumpmachine` | `x86_64-clay-linux-gnu` |
| **P2** base packages | `ls rootfs/usr/bin/vim rootfs/usr/sbin/mke2fs` | both exist |
| **P3** kernel + initramfs boot | `bash scripts/run-qemu.sh` | `PASS: CLAY booted … (CLAY-BOOT-SHELL-OK)` |
| **P4** package closure | `bash scripts/pkg-closure.sh` | `PASS: dependency closure holds over 39 packages` |
| **P4** installer image | `bash scripts/mkunion.sh` | `PASS: disk image built` (per-file hashes verified) |
| **P4** installed-disk boot | `bash scripts/run-qemu.sh --installed` | `PASS: … (CLAY-INSTALLED-ROOT-OK)` |
| **P5** networking up | after the installed boot: `grep CLAY-NET-OK build/phase2-native/boot-serial.log` | `CLAY-NET-OK` |
| **P5** real editor + man pages | after the installed boot: `nano --version`, `man ls`, `apropos gzip`, `whatis ls` at the guest console | `GNU nano, version 9.2`; `LS(1)` renders; indexed `whatis`/`apropos` hits |
| **P6** real init (clay-init) | after the installed boot: `grep 'CLAY-INIT-UP' build/phase2-native/boot-serial.log`; `file build/phase2-native/inst-stage/usr/sbin/init` | `CLAY-INIT-UP`; `statically linked` ELF at `/usr/sbin/init` (the `verify-all.sh` 12th check) |
| **P7** GRUB + GPT partitioning | `bash scripts/mkunion.sh`; `fdisk -l build/phase2-native/clay.img` | GPT with ESP (vda1, FAT32) + Root (vda2, ext4); UEFI boot files on ESP (`verify-uefi.sh` proves the image self-boots) |
| **P7** upstream signature checks | `bash scripts/fetch-sources.sh` | 43/43 sha256-verified; GPG **Good** where upstream publishes sigs (`.clay` package signing: NOT implemented — documented TODO) |
| **P8** account login (interactive) | `bash scripts/verify-login.sh` | 13 checks: root+clay password login at `clay login:`, `su - clay`, home fixup, shadow 0600, setuid passwd/su, respawn, poweroff |
| **P8** UEFI GRUB self-boot | `bash scripts/verify-uefi.sh` | boots with OVMF firmware only (no `-kernel`): `GNU GRUB` menu → `CLAY INIT UP` → `clay login:` (SKIP if host lacks OVMF) |
| **P9** package signing enforcement | `bash scripts/pkg-closure.sh` | 39/39 .clay packages have .sig; GPG verify passes; enforcement active |
| **P9** on-box package manager (clay-pkg) | `bash scripts/verify-signing.sh` | 8 checks: host sig existence + closure; booted clay-pkg verify/list/info/verify-installed all pass |
| **P10** repository sync & search | `bash scripts/verify-phase10.sh` | `clay-pkg sync` fetches index; `clay-pkg search` queries local index |
| **P10** remote install & upgrade-all | `bash scripts/verify-phase10.sh` | `clay-pkg install-remote` downloads & installs; `upgrade-all` checks & upgrades |
| **P10** transaction history & rollback | `bash scripts/verify-phase10.sh` | `clay-pkg history` shows log; `clay-pkg rollback <txn-id>` reverts |

### 4.3 Interactive — poke the running system

```bash
bash scripts/run-qemu.sh --interactive --installed   # real console; Ctrl-A X quits
```

Inside the booted guest you can now check the network for real:

```sh
ip route                    # default via 10.0.2.2 (slirp gateway)
cat /etc/resolv.conf        # nameserver 10.0.2.3 (DHCP lease handler wrote it)
nslookup example.com        # live DNS round-trip through QEMU's forwarder
ping -c1 10.0.2.2           # leaps? QEMU assigns 10.0.2.0/24, host answers gateway
```

You also have real user-facing tools now (this is what they were built for):

```sh
nano --version              # GNU nano, version 9.2
nano new.txt                # real editor: type, ^O write-out, ^X quit
man ls                      # rendered man page (mandoc beats busybox's stub)
apropos gzip                # indexed search over /usr/share/man (mandoc.db)
whatis ls                   # one-line page summary
ls -li /usr/bin/man /bin/man  # same inode: the real mandoc binary won the union
```

And now the init daemon (Phase 6) is a real PID 1 — poke it like a proper
init:

```sh
cat /proc/1/comm            # "init" — not a shell
ps -p 1 -o args             # /sbin/init
( sleep 4 & )               # orphan: reparented to PID 1, reaped on exit
ps -eo stat,comm | grep -c '^Z'   # 0 — clay-init reaps, no zombies
exit                        # leaves the console shell -> init respawns it
kill -TERM 1                # classic shutdown signal -> powers the guest off
```

And the console is now a real login (Phase 8) — no more free root shell:


> **The shipped image has no working password, by design.** Both `root` and
> `clay` are locked (`!` in `/etc/shadow`) and no default credential exists anywhere.
> An earlier version of this handbook gave the default as `clay`; that was removed
> in `81da83e` and **the line was wrong from then on** — following it produces only
> `Login incorrect`. The credential is established at installation time, by the person
> performing the install, and exists only on the installed system. See
> [`docs/installer-auth-architecture.md`](installer-auth-architecture.md).
```sh
clay login: root                # or: clay  (first non-root user, uid/gid 1000, wheel)
Password:                       # no default exists; on an INSTALLED system this
                                  # is the password you supplied to clay-install

root@clay:~# id                 # uid=0(root)
su - clay                       # user shell: uid=1000, groups 1000(clay),10(wheel)
  clay@clay:~$ whoami           # clay
  clay@clay:~$ ls -ln /etc/shadow   # -rw------- 1 0 0 … — users cannot read it
  clay@clay:~$ exit             # back to root
passwd                          # root: change the root password
passwd clay                     # root: set clay's password
useradd -m -G wheel alice       # policy tools present; login.defs defaults apply
exit                            # logout -> agetty re-fork login -> "clay login:" again
```

And the on-box package manager (Phase 9) — manage packages on the running system:

```sh
clay-pkg list                   # shows installed packages (name, version, arch)
clay-pkg info clay-pkg          # details for a package
clay-pkg verify /packages/clay-pkg-1.0-x86_64.clay  # verify a package signature
clay-pkg verify-installed       # check installed package state integrity
# clay-pkg install /packages/foo-1.0-x86_64.clay  # install new (verifies sig + deps)
# clay-pkg upgrade /packages/foo-1.1-x86_64.clay  # upgrade (removes old, installs new)
```

And the on-box package manager (Phase 10) — full remote repository workflow:

```sh
clay-pkg sync                   # fetch index from repos in /etc/clay/repos.conf
clay-pkg search nano            # search packages by name/description
clay-pkg install-remote nano    # download, verify, install from repo
clay-pkg upgrade-all            # check all packages, upgrade outdated
clay-pkg history                # show transaction log (install/remove/upgrade)
clay-pkg rollback <txn-id>      # revert a transaction
```

Scripted variant (no human at the console): feed stdin to QEMU's serial line —
see the probe block at the end of `docs/walkthroughs.md` Chapter 5).

### 4.4 Reading the evidence instead of trusting it

```bash
file build/phase2-native/bzImage        # Linux kernel x86 boot executable … RO-rootFS
file build/phase2-native/clay.img       # Linux rev 1.0 ext4 filesystem … CLAYROOT (GPT: ESP + Root)
file build/phase2-native/inst-stage/usr/sbin/init   # ELF … statically linked = clay-init PID 1
fdisk -l build/phase2-native/clay.img   # GPT: vda1=ESP (FAT32), vda2=Root (ext4)
tar -tf packages/coreutils-*.clay | head      # one .clay package = payload + .clay/manifest
tar -xOf packages/coreutils-*.clay .clay/manifest | head   # name/version/deps + per-file sha256
mdir -i build/phase2-native/clay.img@@1M ::/EFI/BOOT  # ESP evidence: BOOTX64.EFI + grub.cfg + x86_64-efi/
ls -la packages/*.sig | wc -l                 # 39 — every .clay has a .sig (Phase 9)
bash scripts/pkg-closure.sh packages           # PASS: closure + ALL 39 signatures verified
cat /etc/clay/repos.conf                       # Phase 10: repository config
clay-pkg sync && clay-pkg search nano          # Phase 10: sync + search
clay-pkg history                               # Phase 10: transaction log
```

## 5. Daily workflow

- **Enter the build chroot**: `bash scripts/chroot-clay.sh` (bash shell inside
  the CLAY rootfs; `/sources` read-only, `/build` scratch).
- **Rebuild one package**: `bash scripts/chroot-pkg-all.sh busybox` (any name
  from `scripts/chroot-pkg-all.sh`'s list) re-stages, re-packs, re-checks
  closure. Then `bash scripts/mkunion.sh` to fold it into the image.
- **Edit `/etc` of the installed system**: change `scripts/init-etc.sh` (single
  generator), then `bash scripts/init-etc.sh && bash scripts/mkunion.sh`.
- **Iterate on the boot path**: `bash scripts/chroot-build-kernel.sh
  --initramfs-only` re-packs busybox + `/init` without rebuilding the kernel.

  This is an **iteration** mode, not a standalone build. It is meant to be run
  after a successful full `chroot-build-kernel.sh`, and it reuses three outputs
  that only a full build produces:

  | Reused input | Produced by | Consumed as |
  |---|---|---|
  | `bzImage` | `chroot-build-kernel.sh:310` (`cp -f arch/x86/boot/bzImage`) | reused kernel, re-validated at `:715` and `:722` |
  | `kver` | `chroot-build-kernel.sh:459` (`echo "$kver" > /build/kver`) | read at `:704` to locate the module tree |
  | `modroot/lib/modules/<kver>` | `chroot-build-kernel.sh:446` (`make modules_install INSTALL_MOD_PATH=/build/modroot`) | input to `depmod` at `:706` |

  All three are created inside the `SKIP_KERNEL=0` branch (`:60`–`:460`). In
  `--initramfs-only` mode that branch is skipped, so **a clean or scratch
  `build/phase2-native/` with no prior full build is not a valid fixture for this
  mode** — it fails at `:711` with "no module tree". That failure is the
  documented contract working, not a defect.

  What the mode does **not** do: it does not compile the kernel, does not run
  `make modules_install`, and therefore does not build or refresh the module
  tree. It re-uses the existing one.

  Side effect worth knowing: the mode still runs
  `depmod -b "$native_dir/modroot" "$_kver"` (`:706`), which **rewrites the
  module index files** (`modules.dep`, `modules.alias`, `modules.symbols`, …)
  inside `modroot`. So "busybox + initramfs only" describes what is *rebuilt*,
  not everything that is *written*. Those index files are required downstream:
  `chroot-pkg-all.sh:920` copies the module tree into the `kernel-modules`
  package and `:938` is `FATAL` without `modules.dep`, and `mkunion.sh:1331`
  fails the same way. `chroot-build-kernel.sh` runs **before** `chroot-pkg-all.sh`
  in `build-all.sh:44-45`, so the index it produces is consumed by the next step.

  The `bzImage`, `kver` and `modroot` checks are **intentional consistency
  gates** — they are what stops a `bzImage` being paired with a module tree
  built for a different kernel release. Do not bypass them.

  What the mode does **not** establish: it does not prove the reused `bzImage`
  and `modroot` came from the same source revision, nor that any output is
  byte-for-byte reproducible. There is no provenance mechanism tying them
  together today; establishing one is separate work.

- **Logs**: kernel+initramfs → `build/phase2-native/` (`make.log`,
  `configure.log`); package run → `build/phase2-native/pkg-all.log`; boot
  console → `build/phase2-native/boot-serial.log`.

## 6. Troubleshooting map

- Wrong or unexplained `PASS` → the build log it printed from is the source
  of truth, never the banner.
- Any boot failure → read `build/phase2-native/boot-serial.log` end-first;
  kernel panics name the exact missing piece (`Failed to execute /init`,
  `switch_root: can't execute /bin/sh`, …).
- Any configure/build failure → `docs/toolchain-notes.md` is a searchable
  failure catalog (each entry: symptom → root cause → the rule that now
  prevents it). Project-wide rules are the numbered "LAW" section of
  `README.md`.
- Feature design intent → `docs/decisions/` (each decision is binding until
  superseded in writing).