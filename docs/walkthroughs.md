# CLAY Walkthroughs — How Linux Gets Built (and Why Each Command Exists)

My personal study notes for this project: not a transcript of commands, but
the *reason* behind each one. Every section follows the same shape —
**goal → concept → commands → why each flag → how to verify → how it breaks**.
That order is deliberate (see "How to memorize" at the bottom).

Status: Chapters 0–5 are complete (Phases 0–5). Chapter 6+ is a stub that
gets filled in as the release consolidates. Raw command output for everything
lives in `build/*.log`; design failures live in `docs/toolchain-notes.md`.

Notation: `$PREFIX` = `toolchain/` (cross-toolchain home, gitignored),
`$tgt` = `x86_64-clay-linux-gnu` (our target triplet).

---

## Chapter 0 — The 5-minute mental model

Building a distro from scratch is a chicken-and-egg problem: you need a
compiler to build a compiler, and a C library to build anything useful. The
standard escape is the **Canadian-cross double build**:

1. **Cross toolchain (Phase 1, on the host).** Using Fedora's gcc, build
   tools that *run on the host* but *produce CLAY binaries*: binutils
   (assembler/linker) → minimal gcc (pass 1) → glibc (compiled BY pass 1)
   → full gcc (pass 2). Result: `$PREFIX/bin/$tgt-gcc` etc.
2. **Sysroot.** A directory shaped like the target's `/` (`$PREFIX/usr/…`)
   holding CLAY's headers + libraries. The cross gcc is told
   `--with-sysroot=$PREFIX`, so `#include <stdio.h>` resolves to CLAY's
   header, `-lc` to CLAY's libc — never the host's.
3. **Self-hosting rebuild (Phase 2, in a chroot).** Using only CLAY binaries,
   rebuild binutils → gcc → glibc → all tools *inside* the future system.
   After this, nothing host-built remains: CLAY built CLAY.
4. **Kernel + boot (Phase 3).** Build the kernel with the native toolchain,
   pack a busybox initramfs, boot both in QEMU.

Three triplets matter everywhere (`build` = where compilation runs,
`host` = where the binary runs, `target` = what it emits):
`gcc -dumpmachine` prints `build`. A *native* compiler has all three equal;
a *cross* compiler has `host ≠ target` (pass 1/2) or even all different
(Canadian). `file` and `readelf -l` (INTERP) + `readelf -d` (NEEDED) are how
you check which world a binary belongs to.

---

## Chapter 1 — Phase 0: Bootstrap & Foundations

### 1.1 Host audit (`scripts/host-audit.sh`)

Goal: know what the host offers before depending on it.

- `uname -sm`, `/etc/os-release` — which kernel/arch and distro we build on.
- `getconf _NPROCESSORS_ONLN`, `/proc/meminfo`, `df -Pk` — compile
  parallelism (`make -j`), RAM headroom (gcc links are hungry), disk.
- `/dev/kvm` readable+writable? — decides QEMU accelerator later (KVM vs
  pure emulation). Presence ≠ proof; the boot test is the proof.
- The tool table loop (`command -v`) — inventory only. Key lesson, stated
  in the script itself: presence is not compilation (headers/versions
  unchecked), and exit 0 means "inventory ran", not "host is ready".

Verify: read `docs/host-audit.md`. Breaks: assuming a MISSING tool will be
auto-installed — nothing installs anything; failures surface later as
`command not found` in a build log.

### 1.2 Decisions (`docs/decisions/`)

Goal: make choices explicit and binding *before* building.

- `0001-foundations.md`: name CLAY, from-source (LFS-style), x86_64, QEMU
  for all VM testing. Why QEMU: unprivileged, disposable, serial console is
  script-testable (a chroot is not a security boundary; real disks come much
  later, in Phase 4).
- `0002-toolchain.md`: glibc (not musl — glibc is what we want to learn, and
  LFS documents it best), kernel 6.12 LTS, version-lock + hash/GPG policy.

### 1.3 QEMU smoke test (`scripts/verify-qemu.sh`)

Goal: prove `qemu-system-x86_64` can execute code, headless and checkably,
before anything depends on it.

Concept: a PC BIOS loads the first 512 bytes of the boot disk to address
`0x7c00` and jumps there, iff bytes 510–511 are the magic `0x55 0xAA`.
So the smallest bootable program is a 512-byte real-mode blob that prints
one marker string and halts. Serial port COM1 (`0x3F8`) is used instead of
VGA because bytes on a serial line can be captured and grepped.

Commands, in order, and why:

- `as --32 -o boot.o boot.S` — assemble 16-bit code (`.code16`); `--32`
  selects the 32-bit object format so `ld` can link it (there is no 16-bit
  ELF; the *code* is 16-bit, the *container* is 32-bit).
- `ld -m elf_i386 -Ttext 0x7c00 -o boot.elf boot.o` — link with the text
  segment address at `0x7c00`, exactly where BIOS will load it, so all
  absolute addresses (like `$message`) are correct at runtime.
- `objcopy -O binary -j .text boot.elf boot.bin` — strip everything but the
  code section into a raw blob. `-j .text` matters: GNU as adds a
  `.note.gnu.property` section that would otherwise leak into the image.
- `[[ size == 512 ]]` — the BIOS contract is exactly one sector; the `.org
  510` + `.word 0xaa55` directives in the source enforce the magic.
- `truncate -s 1M smoke.img; dd … conv=notrunc` — a 1 MiB zero-filled raw
  disk with the sector written at offset 0 without truncating the file.
- `timeout 10 qemu-system-x86_64 -drive format=raw,file=… -display none
  -serial stdio -no-reboot` — boot it with COM1 wired to our stdout.
  `timeout` bounds the run because the guest ends in an `hlt` loop and never
  exits (exit 124 = still looping = expected).

Verify: `grep CLAY-QEMU-SMOKE-OK boot.log`. Breaks: VGA output instead of
serial (uncapturable); forgetting `-j .text` (image > 512 bytes, BIOS may
still boot it but the size check fails by design).

---

## Chapter 2 — Phase 1: Cross Toolchain

Build order is a dependency chain, and it cannot be reordered:
**binutils → GMP/MPFR/MPC → gcc pass 1 → kernel headers → glibc → gcc pass 2
→ hello proof.** Each step's "why now" is given below.

### 2.1 Version lock + fetching (`docs/versions.md`, `scripts/fetch-sources.sh`)

Goal: every build starts from byte-identical, authenticated sources.

- `versions.md` is the single source of truth: one table row per package
  (name, version, filename, sha256, URL). Changing a version = editing the
  table + re-running the fetch (rule written at the top of the file).
- The script parses the table itself (`awk` selects the Packages section,
  `grep -E '^\| [a-z0-9]+ \|'` matches rows — note the `[a-z0-9]`: the
  original `[a-z]` silently skipped `m4`, a real bug we hit and fixed).
- Download only if missing, via `curl -fSL --retry 3` to a `.part` temp
  file + atomic `mv` (a killed download never leaves a plausible-looking
  partial file). Then `sha256sum` MUST match the pin or the whole script
  fails. GPG `.sig` checks are best-effort extras (keys may be absent on a
  fresh host); the hash is the gate.
- `LC_ALL=C` at the top of every script: makes sort/grep/awk byte-locale
  independent, so builds behave identically on any host locale.

Verify: `32 verified, 0 failed`. Memorize this: **hashes authenticate the
bits; signatures authenticate the author; we require the first, collect the
second.**

### 2.2 binutils pass 1 (`scripts/build-binutils-pass1.sh`)

Goal: assembler + linker that run on the host but emit CLAY objects.

- `--target=$tgt` (and NOT `--host`): this is the defining cross flag. It
  produces `$PREFIX/bin/$tgt-{as,ld,ar,…}`. Everything later (`PATH` order,
  gcc's driver lookups) keys off these prefixed names.
- `--prefix=$PREFIX`: all project tools live under `toolchain/`, never in
  `/usr/local` — host stays clean, the project stays movable/deletable.
- `--with-sysroot`: bakes sysroot-awareness into the tools (harmless now,
  required later when gcc leans on it).
- `--disable-nls` (no translated messages — smaller, fewer deps),
  `--disable-werror` (new host compilers emit new warnings; warnings must
  not be fatal), `--enable-default-hash-style=gnu` (modern `.gnu.hash`
  dynamic symbols).

Verify: `$PREFIX/bin/$tgt-ld --version` prints GNU ld. Concept to keep:
**binutils has no libc dependency** — that is why it goes first.

### 2.3 GMP/MPFR/MPC (`scripts/build-gmp-mpfr-mpc.sh`)

Goal: the exact-math libraries GCC itself needs (constant folding,
optimization passes). GCC cannot configure without them.

- Order `gmp → mpfr → mpc`: each `--with-gmp/--with-mpfr=$PREFIX` points at
  the previous install. Wrong order = configure fails asking for the
  missing one.
- `--disable-shared --enable-static`: the *cross* gcc links these
  statically, so no `LD_LIBRARY_PATH` games at build time and no runtime
  dependency leaks into the toolchain. (The *native* rebuild later uses
  shared libs instead — different stage, different tradeoff.)
- `CFLAGS="-std=gnu17 -O2 -fPIC"`, two lessons in one variable:
  - `-std=gnu17`: host gcc 16 defaults to C23, where GMP 6.3.0's configure
    probe (`void g(){}` called with 6 args) is a hard error. gnu17 is the
    last standard allowing the old form. Pre-2024 sources + new compilers
    = always suspect the standard first.
  - `-fPIC`: our gcc defaults to PIE executables; non-PIC static objects
    fail to link into them (`R_X86_64_32 … can not be used when making a
    PIE object`).

Verify: three `.a` files in `$PREFIX/lib`.

### 2.4 gcc pass 1 (`scripts/build-gcc-pass1.sh`)

Goal: a *throwaway* bootstrap compiler — just enough C to build glibc, then
discarded. Every "disable" flag exists because its feature needs a libc
that does not exist yet:

- `--without-headers` + `--disable-threads` + `--with-newlib`: no libc
  headers exist, so libgcc must not reference them (`pthread.h` killed the
  first attempt via the posix thread model; single-thread model + newlib
  assumption fixes it).
- `--disable-lib{atomic,gomp,quadmath,ssp,itm,vtv,sanitizer,stdc++-v3}`:
  the target runtimes all run *link tests* against the target libc during
  configure — impossible now. Pass 1 needs only `gcc` + libgcc.
- `--enable-languages=c`: C only (C++ runtime needs libc too).
- `--disable-bootstrap`: skip the 3-stage self-compile; the host compiler
  is trusted for a throwaway. (The *final* native gcc later also uses it —
  speed over paranoia at bootstrap.)
- `PATH="$PREFIX/bin:$PATH"`: the fresh cross `as`/`ld` must shadow the
  host's, or gcc silently builds against the wrong assembler.

Verify: compiles `int f(void){return 42;}` to ELF **without linking**
(`-c` only — linking needs libc, which is the next milestone). `file`
confirming ELF is the whole proof at this stage.

### 2.5 Kernel UAPI headers (`scripts/build-linux-headers.sh`)

Goal: the kernel's *userspace contract* (syscall numbers, ioctl structs,
constants) as C headers, which glibc needs to compile against.

- `make mrproper` (scrub the tree) then `make headers` (export *only* the
  UAPI subset — no kernel compilation involved). Concept: the kernel and
  libc agree on binary interfaces through exactly these files.
- `find usr/include -type f ! -name '*.h' -delete`: drop build scripts that
  leak into the export.
- Install to `$PREFIX/usr/include` (the sysroot), NOT `$PREFIX/include`:
  the latter is reserved for gcc's host-side deps (GMP headers live there).
  An early version `rm -rf`'d `$PREFIX/include` and wiped GMP's headers —
  breaking the *next* gcc build. Lesson: **know which directory belongs to
  whom before any recursive delete.**

Verify: `linux/version.h`, `asm/unistd_64.h` present in the sysroot.

### 2.6 glibc cross (`scripts/build-glibc.sh`)

Goal: CLAY's C library, compiled by pass-1 gcc, installed into the sysroot.

- `--host=$tgt --build=$(gcc -dumpmachine)`: the classic cross shape.
  `--host` = what the library runs on; `--build` = where we compile
  (auto-detected from the host compiler).
- `--prefix=/usr` + `install_root=$PREFIX`: the library *believes* it lives
  at `/usr` (all baked-in paths), but files land under `$PREFIX/` — that is
  what a sysroot IS. And: glibc 2.44 *forbids* `prefix=` on the make line
  (`Overriding prefix is not supported`) — install_root only.
- `--enable-kernel=6.12`: minimum kernel ABI glibc will run on (matches our
  kernel — no older, no newer assumptions).
- `--enable-bind-now`, `--enable-stack-protector=strong`: hardening baked
  into every binary from day one.
- `libc_cv_forced_unwind=yes`, `libc_cv_c_cleanup=yes`: configure normally
  *runs* test programs to probe these; cross-building cannot run target
  code, so the answers are supplied by hand (`libc_cv_*` = "cached value,
  trust me"). General rule: **any configure probe that executes code must
  be pre-answered when crossing.**
- `libc_cv_slibdir=/usr/lib64`, `libc_cv_rtlddir=/lib`: where the runtime
  loader path points (this later caused the great `/lib` vs `/lib64`
  chase — see toolchain-notes).
- Kernel-header merge afterwards: glibc does not ship `asm/`/`linux/`, so
  those subdirs are symlinked from `$PREFIX/include` into the sysroot.
  Two header homes, one search path — the price of the earlier
  do-not-wipe-`$PREFIX/include` lesson.

Verify: `libc.so.6`, crt objects, `stdio.h` etc. in the sysroot — headers
AND libraries AND startup objects, all three, or later links fail
mysteriously.

### 2.7 gcc pass 2 (`scripts/build-gcc-pass2.sh`)

Goal: the *real* cross compiler — runs on host, links full CLAY executables.

- `--with-sysroot=$PREFIX`: the money flag. Headers come from
  `$PREFIX/usr/include`, libs from `$PREFIX/usr/lib64`, loader from
  `$PREFIX/lib/…` — the host filesystem is invisible to target builds.
- `--disable-multilib`: x86-64 gcc defaults to building 32-bit multilib
  siblings, which need `stubs-32.h` from a 32-bit glibc we deliberately
  never built (64-bit-only system, LFS-style).
- crt seed symlinks (`crt1.o crti.o crtn.o Scrt1.o` into
  `$PREFIX/$tgt/lib/`): the in-tree driver's `-B` path looks there, but
  glibc installed them under `usr/lib64`. `Scrt1.o` specifically because
  `--enable-default-pie` makes every link a PIE link needing the PIE
  startup object. Two separate "cannot find …o" failures, one root cause:
  **know where your driver looks, not just where files are.**
- `--enable-languages=c,c++`: the LATER bootstrap build runs C++ self-tests
  through this driver; C-only would reject `-xc++`.
- `--without-zstd`: gcc's configure probes zstd with the *build* machine's
  g++, silently linking host `libzstd` into cc1 — which then cannot load in
  the chroot. Probes that use the wrong compiler leak the wrong libraries.

Verify (two stages): (1) plain link works (full sysroot path proven);
(2) relink with `-Wl,--dynamic-linker=$PREFIX/lib/ld-linux…` and RUN it
on the host with `LD_LIBRARY_PATH` pointed at CLAY's libs — a CLAY binary
executing against CLAY's libc is the end-to-end proof of the whole phase.

### 2.8 Reading a binary's world (the skill underlying every verify)

```bash
file hello-clay                                  # ELF class, dynamic/static, interpreter line
readelf -l hello-clay | grep -A1 INTERP          # which loader the kernel will invoke
readelf -d hello-clay | grep NEEDED              # which .so names it needs (resolved via ld cache / LD_LIBRARY_PATH / rpath)
```

Memorize the chain: kernel reads INTERP → runs that loader → loader maps
NEEDED libs → `_start` runs. Every "cannot execute / file not found /
error while loading shared libraries" failure in this project was exactly
one broken link in that chain — and every fix was finding *which* link.

---

## Chapter 3 — Phase 2: Base System (chroot self-hosting)

Goal: a system built BY itself. `toolchain/` (host-built) seeds `rootfs/`,
then everything is rebuilt natively inside, and the seeding is retired.

### 3.1 Rootfs layout + loader (`scripts/init-rootfs.sh`, `init-etc.sh`)

Concept: merged-usr — `bin→usr/bin`, `sbin→usr/sbin`, `lib→usr/lib`,
`lib64→usr/lib64` are symlinks, one true tree under `/usr`. The LOADER is
the exception that proves the layout: glibc was configured
`rtlddir=/lib`, so its own binaries request INTERP `/lib/ld-linux…`
while gcc-linked binaries request `/lib64/…`. Both must resolve, so the
rootfs serves the loader at both paths (one real file, symlinks).
`/etc` is minimal but load-bearing: `passwd/group` (NSS needs them),
`ld.so.conf` (lists `/usr/lib64` AND `/usr/lib` — the cache-only path that
burned us twice), `resolv.conf`, `fstab`, `profile`. Later extended with
system groups (`tty` gid 5 to match fstab, etc.) when install hooks
demanded them.

Verify: a CLAY binary runs with INTERP→loader→libc all inside rootfs;
`getpwnam("root")` works via CLAY NSS. Breaks: importing cross gcc
`libexec` over the native one (shadows cc1 with a cross cc1 whose baked
sysroot does not exist in-chroot → empty include search list).

### 3.2 The chroot (`scripts/chroot-clay.sh`)

`bwrap --unshare-user --uid 0 --gid 0 --bind rootfs/ / --proc /proc
--dev /dev` — uid 0 inside, ordinary user outside, no sudo. Two permanent
consequences of the single-mapped userns: (1) tar cannot chown
(`TAR_OPTIONS=--no-same-owner` everywhere); (2) any chown/chgrp/setuid at
install time fails EINVAL — disable such operations, do not fight them.
`/sources` is bound read-only, a scratch dir read-write at `/build`.

### 3.3 Bootstrap compiler (pass-2 binutils + pass-2-native gcc)

Problem: the chroot has tools but no compiler that RUNS inside it (cross
gcc is host-linked). So build target-bound binutils (plain names `as/ld`
in `usr/bin` — that is what a native gcc driver looks up) and a gcc with
`--host=$tgt --build=<host>`: compiled BY the cross gcc, RUNNING in the
chroot. Three flags carry the whole trick:
`--with-native-system-header-dir=/usr/include` (cross gcc omits
/usr/include by design; without it cc1 has no include path),
`--enable-languages=c,c++` (cc1 IS C++; C-only builds it but never
installs libstdc++), `--without-zstd` (the zstd probe uses host g++ and
leaks host libzstd into cc1). Plus `--with-build-sysroot=$PREFIX`
(build-time only): without it gcc installs a BARE glimits.h (no
`#include_next`), which shadows glibc's limits.h and hides `PATH_MAX` from
everything — diagnosed by tracing `gcc -E -H` to a single freestanding
header. Regression gate: installed `limits.h` must contain `#include_next`.

Verify: `readelf` INTERP+NEEDED on cc1 (target loader, no host libs),
`libstdc++.so.6` present. (A target-bound compiler cannot smoke-run on the
host — the kernel would give it the host loader. Static checks here;
runtime proof happens in-chroot in pass 1.)

### 3.4 Pass 1: binutils → GMP/MPFR/MPC → gcc, purely native

`--host/--build` must NOT appear: cross-style `--host=$tgt` makes libtool
look up `$tgt-ar` and find the HOST-LINKED cross binaries (fatal "cannot
determine ar interface"). Plain native configure finds the CLAY tools.
Order is binutils first (everything else needs its ar/ld), then the
numeric libs (`--libdir=/usr/lib`, matching `--with-gmp=/usr`), then gcc.

Failures, each now a rule:
- `ldmain.c` missing `<limits.h>`: new-binutils code relying on transitive
  includes older glibc provided. Sed them in (belt-and-braces; the real fix
  was the bootstrap limits.h above).
- `cc1: libmpc.so.3 not found` at gcc's self-test: `/usr/lib` is
  cache-only — `/sbin/ldconfig` after installing the numeric libs.
- `make X && make install` under `set -e` never aborts (commands in
  `&&`-lists are exempt): separate statements everywhere, or broken builds
  print false success.
- Step-4 hello missing `#include <stdio.h>`: hard error under C23, killing
  the script silently inside `$(…)` — every substitution needs a visible
  FAIL path.
- `find … | head -1` picking the BOOTSTRAP cc1 alphabetically: locate cc1
  under the `gcc -dumpmachine` triplet (`x86_64-pc-linux-gnu` ≠ bootstrap
  `x86_64-clay-linux-gnu`) and assert the triplet first.

Verify: dumpmachine is native, native cc1 target-bound with clean NEEDED,
in-chroot compile+run prints `NATIVE-HELLO-OK`.

### 3.5 Pass 2: python → libs → kernel tools → glibc → 15 tools

Sequence logic: python first (glibc needs it), zlib (libelf needs it),
bison/flex/bc (kernel needs them; cheap failures early), bzip2+pkgconf
(unpack + configure plumbing), elfutils, then glibc live-replace (new
processes pick up the new libc; the running shell keeps its old mapping),
then the 15 tools, then perl (see below).

- `CFLAGS="-std=gnu17 -O2"` globally (+`CC_FOR_BUILD`): the cross-build
  C23 policy, because m4/bash/bison/flex/bc predate C23. glibc builds
  flag-free (modern source, LFS-style).
- python `_curses`: narrow ncurses lacks wide symbols → disable
  `_curses/_curses_panel` via `Modules/Setup.local` — which must live in
  the BUILD dir (makesetup reads it next to generated `Setup.stdlib`; the
  Makefile silently creates an empty one there otherwise).
- python `_bz2` vs static-only libbz2: shared modules need PIC shared
  libbz2 (LFS `Makefile-libbz2_so` sequence). Ordering law: bzip2 moved to
  step 0 — python enables `_bz2` whenever libbz2 exists, so the shared lib
  must precede python's configure (a stale static-only install from an
  earlier run poisoned two retries).
- bc docs: no makeinfo in chroot and no `--disable-doc` knob — but the
  tarball ships prebuilt `.info`: touch them AFTER configure (config.status
  regenerates `texi-ver.incl`, a prerequisite, so an earlier touch is stale).
- elfutils: `--libdir=/usr/lib64` (default scatters to /usr/lib); needs
  `pkg-config` binary unconditionally → pkgconf pinned and built first.
- pkgconf search path: 2.3.0 searches ONE `<libdir>/pkgconfig` (the
  `--with-pkg-config-path` knob does not exist — verified zero hits, flags
  only warn). So `--libdir=/usr/lib64` + consolidate stray
  `/usr/lib/pkgconfig/*.pc` into the searched dir (metadata location is
  independent of lib paths inside).
- glibc live install: `test-installation.pl` links `-lnsl -lnss_dns
  -lunwind`, whose linker names upstream never installs (dlopen-only
  modules, withheld compat script, external LLVM). The test runs only when
  `prefix=/usr` + no `install_root` + `PERL != no` (why phase 1 skipped
  it). Fix: `ac_cv_path_PERL=no` (bare `PERL=no` env is ignored — autoconf
  honors `$PERL` only when path-like). All PERL-guarded build uses are
  test-suite helpers; payload identical.
- `FORCE_UNSAFE_CONFIGURE=1`: gnulib refuses configure-as-root; we are
  always uid 0 in the userns.
- Temp-tools loop fed by heredoc, not pipe (pipe loops run in a subshell
  where failures do not abort the driver).

Verify: native versions across the stack, C AND C++ compile+run,
gzip|grep|awk|tar|xz|sed pipeline, glibc-owned binaries on `/lib64`.

### 3.6 Closeout: audit, layout, base packages

- Contamination audit: every ELF in rootfs checked (loader path + no host
  paths) — 896 clean including base tools. Procedure over trust.
- `docs/toolchain-layout.md`: `rootfs/` (the system) vs `toolchain/`
  (retired bootstrap archive, kept for from-zero reproducibility).
- Base set (`scripts/chroot-base-packages.sh`, pins →37): util-linux
  (cfdisk needs wide curses — starve the detector with
  `--without-ncursesw --without-ncurses`, fdisk/sfdisk unaffected; install
  chown/setuid hooks disabled for the userns; note there IS no
  `--disable-cfdisk`), e2fsprogs (against system uuid/blkid),
  procps (curses found only via pkg-config → ncurses `--enable-pc-files`;
  translated mans need po4a → `make install LINGUAS=`), iproute2 (plain
  Makefile, `SBINDIR=/usr/sbin`), vim (huge, no X). Driver PATH must cover
  sbin (`mke2fs`, `ip` live there).
- Move casualty class: rsync preserves absolute symlinks faithfully —
  including faithfully-broken ones (15 stale `/home/clay` links). All
  converted to relative; creating scripts switched to `ln -sfnr`; every
  future move gets the scan.

## Chapter 4 — Phase 3: Kernel & Boot

Goal: the smallest real kernel boot — our kernel + a RAM-root initramfs
reaching a usable shell, in QEMU. Command flow: `defconfig → ./scripts/config
→ olddefconfig → make → bzImage`, a static busybox, a ~20-line `/init`,
`gen_init_cpio`, `qemu -kernel -initrd`.

### 4.1 defconfig + `./scripts/config` (the TUI-less config editor)

- `make defconfig`: sensible defaults for typical hardware — for a boot test
  mostly wrong (modules, debug, wireless, EFI), so we trim.
- `./scripts/config` is kbuild's scriptable knob turner: `--enable X` /
  `--disable X` edit `.config` directly (no TUI, deterministic). Then
  `make olddefconfig` resolves *dependencies* non-interactively — it keeps
  your explicit choices and silently defaults the rest.
- The built-in list, by reason:
  - `--disable MODULES`: no module loader, no `/lib/modules`, no modprobe —
    everything the boot needs is compiled INTO the kernel. Also amputates a
    whole class of host-tool needs later (4.3).
  - `--enable SERIAL_8250 + SERIAL_8250_CONSOLE`: console on ttyS0 — serial
    bytes are capturable/greppable, VGA is not. This IS the testing strategy.
  - `--enable DEVTMPFS (+_MOUNT)`: the kernel populates `/dev` itself
    (console, ttys, block devices). Without it the initramfs must fabricate
    every node by hand.
  - `--enable BLK_DEV_INITRD + RD_GZIP`: initrd support + gzip decode so
    `-initrd initramfs.cpio.gz` works.
  - `--enable VIRTIO / VIRTIO_PCI / VIRTIO_BLK`: the virtual disk later
    (`-drive …,if=virtio`). Phase 5's NIC needs `VIRTIO_NET` — already `=y`
    in defconfig, which is why installing networking needed no rebuild.
  - `--disable DEBUG_INFO_BTF` (no pahole host tool), `DEBUG_INFO_NONE` off
    for size.

Verify: `file arch/x86/boot/bzImage` → "Linux kernel x86 boot executable …
RO-rootFS". Also grep the final `.config`: config edits can silently not land
(see 4.2) — always confirm the flag you set is the flag you got.

### 4.2 The select chain: why `--disable X` silently fails (keyring/regdb)

Goal: no module signing, no trusted keyring, no openssl headers needed.
First attempt `--disable SYSTEM_TRUSTED_KEYRING` failed TWICE, for two
different Kconfig mechanics:

- **`select` beats `--disable`.** When A `select`s B, B is force-on as long
  as A is on — the user cannot turn it off. Trace: wireless →
  `CFG80211_REQUIRE_SIGNED_REGDB` (hidden, default y) selects
  `SYSTEM_DATA_VERIFICATION` which selects `SYSTEM_TRUSTED_KEYRING`.
- **Invisible symbols ignore `.config`.** `CFG80211_REQUIRE_SIGNED_REGDB`'s
  prompt is gated on `CFG80211_CERTIFICATION_ONUS` ← `EXPERT`; an invisible
  symbol takes its default during olddefconfig no matter what `.config`
  says. The working order (now in the driver): `--enable EXPERT` AND
  `--enable CFG80211_CERTIFICATION_ONUS` FIRST (exposes the prompt), THEN
  disable the regdb symbol and the keyring.

Lesson: `--disable` fails silently three ways — a live `select` holder,
invisible-symbol default forcing, or a stale explicit `=y` from a previous
run. When a flag doesn't stick, check all three. (Fourth way, on the
installer side: `--disable` in an OLD config keeps the old `=y` — see the
correction in toolchain-notes.)

### 4.3 The host tools kbuild assumes but we don't have

- **perl** (OID registry): the KEY/X.509 path runs `lib/build_OID_registry`,
  a perl *host* script — `GEN lib/oid_registry_data.c` failed with
  `perl: command not found` even with no X.509 users. Amputating the
  consumers was rejected: `KEYS` is selected by NVMe/NFS/SMB/fscrypt/Ceph/
  rxrpc — real filesystems, not boot trivia. So perl 5.44.0 joined as pass-2
  step 3c (LFS-style `Configure`). Amputate only when the consumer list is
  actually empty.
- **openssl headers** (`certs/extract-cert`): a HOSTCC tool that parses the
  module-signing keyring — pointless once `MODULES=n`. The 4.2 fix removes
  the thing the tool exists for; no openssl pin needed.

The through-line: `MODULES=n` early keeps the host-tool list short. Fewer
kernel features → fewer host tools → fewer "build on host leaks into chroot"
failure classes (the zstd/cc1 leak pattern from 2.7).

### 4.4 Static busybox + an initramfs without privileges

- Defconfig busybox, `CONFIG_STATIC=y`: one static binary (linked against
  CLAY's `libc.a`), all applets by symlink (`--install -s`). One file to ship.
- Broken applet: `tc` (traffic control) references the CBQ UAPI
  (`TCA_CBQ_*`) that kernel 6.12 headers removed while busybox 1.38.0 still
  compiles. `CONFIG_TC` off — irrelevant for a boot shell. Lesson: kernel↔
  userspace agree on UAPI in BOTH directions; a new kernel can break an old
  userspace tool even when the tool is a "system utility".
- cpio without root: creating device nodes needs mknod (privileged), but the
  kernel's `usr/gen_init_cpio` builds a cpio from a TEXT spec — `dir`/`nod`/
  `file`/`slink` lines — and the kernel itself fabricates the nodes at
  unpack. `nod /dev/console 0600 0 0 c 5 1` in the spec = zero privileges.
  (busybox `cpio -o` cannot express device nodes, which is why we use the
  kernel tool.)
- `/init` contract: the kernel unpacks the initramfs and execs `/init` as
  PID 1 *iff* the root is a RAM fs. So `/init` must be self-sufficient:
  mount proc/sysfs/devtmpfs, then do the job (marker + shell). The
  single-quote trap for writing this file inside a driver string is 5.7 —
  now a RULE, not a footgun.

### 4.5 Booting: `run-qemu.sh`

- `-kernel bzImage -initrd initramfs.cpio.gz`: QEMU loads both directly —
  no bootloader, no disk, no partition table (a disk arrives in Phase 4;
  the bootloader decision stays deferred). `-append 'console=ttyS0
  panic=-1'` (`-1` = reboot forever in automated runs).
- Accelerator: `-accel kvm` when `/dev/kvm` exists, else `-accel tcg`. One
  flag only — QEMU has no `kvm:tcg` fallback syntax (a real trap we fixed).
- Evidence: `-serial file:log` + `timeout 120` + grep the log for the marker
  AND `Linux version 6.12`. Same script later grows `--installed`: adds the
  disk and a NIC, expects root markers from the REAL root (5.5/5.6).

Verify: `grep CLAY-BOOT-SHELL-OK build/phase2-native/boot-serial.log`.
Breaks: no console flag → marker never appears (VGA); wrong accel syntax →
QEMU refuses to start. The serial log is the primary debug move for the rest
of the project.

---

## Chapter 5 — Phase 4+5: Packaging, installer, networking

### 5.1 `.clay`: the package format (decision 0004)

Goal: packages the installer can trust without trusting them. Tar-based (no
new tooling), with a manifest that verifies every byte.

- Layout: xz tar; payload at `./`, metadata at `./.clay/manifest`:
  `name/version/arch/depends`, then `files:` — per entry
  `<rel> <sha256|-> <mode>`; directories get `-`, symlinks `LINK:<target>`.
- Determinism: `tar --sort=name --owner=0 --group=0`. Same input → same
  bits, every time; no host ownership leaks into the archive.
- Self-check: mkpkg.sh re-lists the tar it wrote and byte-compares the
  manifest. Verification is really the INSTALLER's job (5.4 re-hashes every
  file at unpack); self-check is hygiene.

### 5.2 Staging packages without touching the live tree (`chroot-pkg-all.sh`)

- DESTDIR everywhere: `make install DESTDIR=$STAGE` — binaries believe their
  prefix `/usr` (all paths baked in), files land under `$STAGE/`; pack, then
  discard the stage. The working chroot is never polluted, and "stage ==
  live" holds because the pack driver mirrors the live builds' flags.
- busybox farm trap: `busybox --install -s` points EVERY applet link at
  `/proc/self/exe` (the absolute stage path) — correct in-build, dead once
  packed. The packer repoints the whole farm to relative `busybox` (all
  links sit beside the binary). And `--install` returns 0 even when every
  link fails, so exit status is worthless — guard with `[ -e bin/sh ] ||
  FATAL` (that silent failure later became a kernel panic, 5.5).
- The stage legitimately contains files that must live OUTSIDE merged-usr
  (glibc's loader at `/lib64`, util-linux `sbin`) — reconciled at install
  time in 5.4.

### 5.3 Closure (`pkg-closure.sh`)

Every manifest `depends:` must resolve within the set, or the installer's
topological sort cannot exist. Also cross-checks manifest entry counts
against tar payload counts. Seconds to run; run after every package change.

### 5.4 Installed root from packages (`mkunion.sh`)

Goal: `packages/*.clay` → `clay.img`, a bootable ext4 disk, with no root and
no mount.

1. **Topological order**: unpack dependencies-first. Tiny set → a repeated
   pass over the remaining list; cycle detection names offenders.
2. **Verify at install**: every file's sha256 is re-checked as it lands; a
   mismatch aborts. Installing = re-verifying; packages are hostile until
   proven otherwise.
3. **merged-usr fold**: staged payloads land in top-level `bin/ sbin/
   lib64/` but the system IS merged-usr. Fold into `usr/*` with `cp -rn`
   (no-clobber: existing `usr/` files win), then symlink the dirs.
   Precedence law: real tools beat same-named applets (bash `sh` > busybox
   `sh`, coreutils `test` > applet) — matching the live rootfs. (`tar -kp`
   rejected: it exits nonzero on every skip; `cp -rn` skips quietly.)
4. **mkfs without privileges**: `mke2fs -d <stage>` builds the filesystem
   AROUND an existing tree in one pass — no mount, no loop, no root.
   Whole-disk ext4, no partition table yet (partitioning + bootloader = the
   deferred GRUB step).
5. `/etc` is copied from the live rootfs generator (`init-etc.sh`) — one
   source of truth, not a second hand-maintained copy.

### 5.5 Installed boot: switch_root + init (and a panic-debug session)

- `/init` learns to detect the real disk: `mount -t ext4 /dev/vda
  /newroot`, then `switch_root /newroot /sbin/init` — the real init daemon
  (Phase 6; falls back to `/etc/rc.boot` for pre-Phase-6 images, then to a
  bare shell). `switch_root` transfers the already-mounted `/proc /sys
  /dev` onto the new root and execs a fresh PID 1 there — the initramfs
  tree is abandoned.
- `/etc/rc.boot` is now a boot *script* run by init, not the proto-init:
  hostname → loopback up → NIC up → DHCP (bounded) → `CLAY-NET-OK` verdict
  → return. Init handles the console shell itself (spawn/ownership/respawn)
  — see 5.10.
- Three failed boots taught the debug sequence — read ARTIFACTS, never hope:
  1. `Kernel panic: No working init found` → `gzip -dc initramfs.cpio.gz |
     cpio -t` showed `/init` WAS present → so its interpreter was missing.
  2. `switch_root: can't execute /bin/sh` → `bin/sh` absent because the
     applet farm was gone (5.2), and the cpio loop over an EMPTY dir ran
     with exit 0 (empty loops are silent). The guard from 5.2 exists
     because of this.
  3. Next layer: link targets were the absolute stage paths. Every failure
     was one broken link in the chain kernel → /init → /bin/sh → busybox;
     `cpio -t` + `readlink` expose each one.

### 5.6 Networking inside the booted system

- `-netdev user` = slirp, QEMU's built-in NAT: guest 10.0.2.15, gateway
  10.0.2.2, DNS forwarder 10.0.2.3, DHCP served by QEMU itself — no host
  privileges, no tun/tap, no root. Same isolation story as bwrap.
- udhcpc (busybox) receives a lease; `/etc/udhcpc/default.script` applies
  address + route (`ifconfig`/`ip`) and writes `resolv.conf` from the
  lease's DNS servers. Bounded client (`-q -t 5 -T 1`) so a dead NIC never
  hangs boot.
- Proof: `ip route`, `cat /etc/resolv.conf`, `nslookup example.com` — a live
  DNS round-trip through slirp's forwarder. Log marker: `CLAY-NET-OK`.
  Scripted probing: feed QEMU's stdin via `-serial mon:stdio` with sleeps —
  commands typed into the pipe reach the guest shell, output returns on
  stdout.

### 5.7 Quote geology: single quotes inside `driver='…'` strings are FORBIDDEN

The most expensive silent bug in the project. `/init` is written by a
heredoc INSIDE `chroot-build-kernel.sh`'s single-quoted driver string. A
`<<'EOF'` delimiter there contains `'` → it TERMINATES the outer string →
the driver ends up holding `<<EOF` (unquoted) → `$(uname -r)` in the file is
EXPANDED at build time. `/init` shipped with the HOST kernel version baked
in (7.2.4-200.fc44) for weeks unnoticed; an artifact dump of `$driver` plus
hexdump proved it. Rule: inside driver strings, single-quote characters are
forbidden — use `\"`/backticks, or an unquoted heredoc with escaped `\$`.
`bash -n` does NOT catch this class: it parses the file, not the generated
string. Audit your driver strings the same way this entry was found: extract
`$driver` to a file and inspect it as data.

### 5.8 Testing everything (`verify-all.sh`)

The whole achieved surface is testable with one command: it shells out to
every per-feature verifier (verify-hello, chroot smoke, package closure,
both QEMU boots), greps the boot markers, and prints a PASS/FAIL table with
recovery commands per FAIL. The manuals: `docs/union-linux-handbook.md`
(how to test/use) + this file (why each piece exists).

### 5.9 Real editor + real man pages: union semantics that bite

- **mandoc.db must be indexed over the FINAL union tree, not per-package.**
  `makewhatis` embeds the paths it was pointed at; a db baked in the
  mandoc/manpages stages referenced build-time stage paths, so at boot
  `apropos`/`whatis` returned "nothing appropriate" and `man` warned
  "outdated mandoc.db lacks ls(1) entry" (though it still rendered pages
  from the raw files). Fix: `mkunion.sh` runs `makewhatis` once over the
  staged `/usr/share/man` after all packages land (and after merged-usr
  folds `bin→usr/bin`, keeping the `sbin/makewhatis → ../bin/mandoc`
  symlink resolvable). Verified: db contains `ls.1`/`gzip.1` entries,
  `appropos gzip` / `whatis ls` hit at boot.
- **Real tools beat busybox applets by overwriting the same path.** The
  union installs busybox first, mandoc later; mandoc's `make install`
  writes its own `man`/`apropos`/`whatis` ELF over busybox's applet
  symlinks in the merged `/usr/bin` (bin→usr/bin). Proof at boot:
  `ls -li /usr/bin/man /bin/man` shows one inode — the mandoc binary.
- **`--disable-libmagic` for nano.** nano's configure auto-detects libmagic
  (`file`'s library) when headers are present, and libmagic's NEEDED links
  include `libbz2.so.1.0` — a soname the project's bzip2 package does not
  ship as a symlink (only `libbz2.so` and `libbz2.so.1`), so `nano` failed
  at load with "error while loading shared libraries: libbz2.so.1.0".
  Dropping libmagic keeps nano on the narrow CLAY ncurses with just
  `libncurses.so.6 + libc.so.6` (`glibc,ncurses` deps), editor unaffected.

### 5.10 The real init daemon (`src/clay-init/init.c`, Phase 6)

- **Why a C init at all.** The shell proto-init's `exec /bin/sh` made the
  shell PID 1: fine as a proof of boot, but a shell cannot do what PID 1
  must. An init daemon needs to own fds it was never handed (PID 1 starts
  with none), reap *every* orphan (a zombie-accumulating PID 1 is a broken
  system), give the console shell a real controlling tty, and react to
  shutdown signals. Those are `open/dup2`, `setpgid`, `setsid`+`TIOCSCTTY`,
  `waitpid`, `reboot(2)` — syscalls, not shell builtins. So Phase 6 is a
  minimal C program, statically linked against CLAY's own glibc (zero
  runtime deps — nothing to load, nothing to mount before it runs).
- **In-tree source, honest pipeline, no pin.** `init.c` lives in the repo
  (`src/`, bound read-only into the chroot as `/src`); there is no upstream
  tarball, so no `versions.md` row (versions.md pins *fetched* sources
  only). `chroot-pkg-all.sh` gets a `clay-init` want-block: `gcc -static`
  against the native CLAY toolchain, staged as `sbin/init`, packed as
  `clay-init|1.0|` (empty deps). mkunion's merged-usr fold turns that into
  `/usr/sbin/init` with `/sbin → usr/sbin`, so `/sbin/init` resolves.
- **Boot handoff.** `/init` (initramfs) runs `switch_root /newroot /sbin/init`
  when the binary exists; pre-Phase-6 images fall back to `/etc/rc.boot`,
  then a bare shell. The kernel's own `init=` search is never used —
  switch_root is the handoff, and it is explicit.
- **rc.boot's second life.** The network/identity script is now run *by*
  init as a child (init mounts proc/sys/devtmpfs and sets the hostname
  first; rc.boot keeps the idempotent `mount … || true` lines so the
  legacy PID-1 path still works). Its ending became conditional:
  `if [ "$$" -eq 1 ]; then exec /bin/sh; fi` — as init's child ($$ ≠ 1) it
  just returns and init spawns the console shell; as a legacy switch_root
  target ($$ = 1) it still hands to a shell.
- **The PID-1 loop** (blocked-signal mask + `sigsuspend`, the canonical
  init skeleton): on `SIGCHLD`, a `waitpid(-1, WNOHANG)` loop reaps every
  exiting child (rc.boot, shells, orphans) and respawns the console shell
  if it died (`CLAY-INIT-RESPAWN`). `SIGTERM`/`SIGQUIT` set a flag that
  calls `sync()` + `reboot(RB_POWER_OFF)`; `SIGINT` (ctrl-alt-del on a
  console) does `RB_AUTOBOOT`.
- **Verified at boot** (serial FIFO driving the real guest): `CLAY-INIT-UP
  pid=1`; `/proc/1/comm` = `init`; `( sleep 4 & )` shows the sleep
  reparented to PID 1 then reaped (zombie count 0); `exit` on the console
  → respawned shell answers; `kill -TERM 1` → `init: syncing and powering
  off` → ACPI S5; nano/man regression intact. This is also `verify-all.sh`'s
  12th check (marker + static ELF at `/usr/sbin/init`).

### 5.11 GRUB bootloader + GPT partitioning + package signing (Phase 7)

- **Why GRUB now.** The Phase 4–6 boot path used `-kernel/-initrd` directly from QEMU, with the initramfs `/init` doing `switch_root` to the rootfs. This works for development but isn't how real systems boot. Phase 7 adds a proper bootloader (GRUB 2.14) and GPT partitioning so the disk image is self-contained and bootable on bare metal or VMs without external kernel/initrd.
- **GRUB 2.14 dual-target build.** The `grub` package builds both `i386-pc` (BIOS) and `x86_64-efi` (UEFI) targets in the chroot. `configure` flags: `--with-platform=pc` / `--with-platform=efi`, `--disable-grub-mkfont`, `--disable-device-mapper`, `--disable-fuse`, `--disable-werror`. Stages modules to `/usr/lib/grub/{i386-pc,x86_64-efi}` and binaries to `/usr/sbin/grub-install`, `/usr/bin/grub-mkconfig`. Added to `versions.md` (41 pins then; 43 after Phase 8).
- **GPT partitioning in `mkunion.sh`.** The disk image now has:
  - Protective MBR + GPT header
  - Partition 1: ESP (FAT32, 200MiB, type `C12A7328-F81F-11D2-BA4B-00A0C93EC93B`), starts at sector 2048
  - Partition 2: Root (ext4, rest, type `0FC63DAF-8483-4772-8E79-3D69D8477DE4`)
  Created using `sfdisk` (scriptable), formatted with `mkfs.fat -C` (ESP) and `mke2fs` (root), combined via `dd` (no loop device needed on host).
- **UEFI boot path (working).** ESP created with `mtools` (`mkfs.fat -C` + `mmd`/`mcopy`) — no loop device needed. Installs:
  - GRUB EFI modules (`x86_64-efi/`) → `/EFI/BOOT/`
  - `BOOTX64.EFI` → `/EFI/BOOT/` — built by `grub-mkimage` (see below)
  - Kernel (`vmlinuz`) + initramfs (`initramfs.cpio.gz`) copied to ESP root for direct UEFI boot
  - `/EFI/BOOT/grub.cfg` — deterministic config (kernel/initrd paths on the ESP, `console=ttyS0`)
  - **Phase 8 correction:** phase 7's `mcopy -s … ::/EFI/BOOT` and `mmove` steps carried `|| true` and silently did nothing — mtools does not create parent directories (needs `mmd` first), and GRUB's `make install` ships only modules, never an `.efi` app (`grub-install` synthesizes it on the target). The phase 7 ESP therefore held modules + kernels but no bootable game. Phase 8: `mmd` the EFI dirs, `mcopy` the modules for real, and build `BOOTX64.EFI` with `grub-mkimage -O x86_64-efi -p /EFI/BOOT` (embeds normal/linux/…/serial modules directly; host-safe — no block device). Result: the image **self-boots** under OVMF firmware alone (`verify-uefi.sh`: `GNU GRUB` menu → `CLAY Linux` → `CLAY-INIT-UP` → `clay login:`).
- **BIOS GRUB limitation.** `grub-install --target=i386-pc` requires a block device to write the MBR + core.img gap. Host runs in a container without loop module loaded (`CONFIG_BLK_DEV_LOOP=m`, not loaded; no `CAP_SYS_MODULE`). Manual `grub-mkimage` for i386-pc fails with known GRUB 2.14 `ld.gold` bug (`kernel.img` start address 0x9074 vs 0x9000). BIOS boot works on real hardware/VMs with loop support; UEFI is the primary QEMU path. **Phase 8:** the failure is now a non-fatal WARN in `mkunion.sh` (the ESP already landed; the script still needs to emit the ESP `grub.cfg` and finish cleanly).
- **Package signing — status.** Upstream *tarball* verification (detached `.sig`/`.asc`, **Good** keys) is live in `fetch-sources.sh` (43/43 pins). Package-level *`.clay`* signing was scoped in Phase 7 but is **NOT implemented**: no `.sig` files are produced (none in `packages/`), `pkg-closure.sh` performs no signature checks, and there is no keypair in the tree — earlier docs overstated this; it is a documented release-gate TODO.
- **Verified at boot.** QEMU boots the GPT image via kernel+initramfs (updated `/init` mounts `/dev/vda2`): `CLAY-INIT-UP pid=1`, `CLAY-INSTALLED-ROOT-OK`, `CLAY-NET-OK`; after Phase 8, `verify-all.sh` is **14/14** and 38 runtime packages (GRUB, libxcrypt, shadow).

### 5.12 Real user accounts (Phase 8)

- **Why shadow-utils + libxcrypt.** The system had a root-only passwd file with no authentication — the console went straight to a root shell. Real accounts need a password database richer than `/etc/passwd` (hash lives in `/etc/shadow`, mode 600), a getty to present a login, and a `login` that verifies. shadow-utils is the classic stack; glibc 2.44 no longer ships `libcrypt`, so shadow's `login` links `libcrypt.so.1` from the **libxcrypt** package. CLAY deliberately uses no PAM (`--without-libpam`): `/bin/login` reads `/etc/shadow` directly — simple, auditable, and enough for a distro with no pluggable auth policy. `--disable-logind` (no libsystemd) and `--with-libbsd=no` (shadow's bundled OpenBSD `readpassphrase.c`) keep the dependency footprint at just `glibc` + `libcrypt`.
- **A sibling package as a sysroot.** libxcrypt is its own `.clay` package, folded into the same union as shadow — but at *build* time it is not in the chroot's rootfs. Shadow's want-block extracts `packages/libxcrypt-….clay` into `/build/libxcrypt-sysroot` (the packages dir is `ro`-bound into the chroot as `/packages`) and builds with `CPPFLAGS=-I…/include`, `LDFLAGS=-L…/lib64`, `LD_LIBRARY_PATH` for the make/install steps. At boot the union resolves `libcrypt.so.1` for login/su/passwd. The manifest NAME drives the mapping (`libxcrypt` provides itself); nothing new needed in versions.md beyond the pins.
- **Setuid through an unprivileged pipeline.** shadow installs `login`/`su` 4755; plain `tar -xpf` as the unprivileged builder strips setuid, but an unprivileged owner *can* `chmod u+s`. `mkpkg.sh` records every file's mode (`%m`), `mkunion.sh` re-applies all modes after unpack **and the merged-usr fold now uses `cp -p`** — a bare `cp -rn` was observed to strip 4755 off `bin/login`/`bin/su` during the fold (`passwd` escaped because it lives directly in `/usr/bin`). Boot evidence: `ls -l /usr/bin/passwd /usr/bin/su` → `-rwsr-xr-x`.
- **The ownership game (why a home fixup exists).** `mke2fs -d` runs inside the chroot user namespace, where *every* staged file (all owned by the host builder) stats as uid 0 — so the produced image is entirely root-owned. That is a feature for `/etc/shadow` (0600 root:root, unreadable to uid 1000) but a bug for `/home/clay`: the seeded home would be root's. `rc.boot` runs as root early in the boot and re-assigns each named user's home (`chown -R <uid>:<gid>` taken numerically from `/etc/passwd`, so no NSS ordering dependency) before the network brings the console login up.
- **Deterministic default password.** Both seeded accounts' hashes are produced by `openssl passwd -6 -salt <fixed> clay` and pinned in `init-etc.sh` — the same salt+password+method reproduces bit-for-bit, so the seed is reproducible and the docs can name it truthfully (default `clay`; change with `passwd`). Determinism exactly because the host `python3` has no `crypt` module — `openssl` is the available generator.
- **agetty instead of /bin/sh.** clay-init's console spawn now execs `/sbin/agetty -L ttyS0 115200 vt100` (util-linux already shipped agetty; nothing new packaged). agetty owns/opens the tty, prints `/etc/issue`, then execs `/bin/login`, which authenticates and execs the user shell. logout → agetty execs login again; agetty exit → init's existing respawn path (`CLAY-INIT-RESPAWN`). `/etc/securetty` lists `ttyS0` so root may log in on the serial console.
- **Account /etc seeding.** `init-etc.sh` remains the single source of `/etc` truth: `passwd` (root + clay), `group` (+`wheel` membership for clay), `shadow`/`gshadow` (600), `login.defs` (UID/GID ranges, `ENCRYPT_METHOD SHA512`, `CREATE_HOME yes`), `shells`, `securetty`, `etc/default/useradd`, `issue`, plus `/home/clay/.profile`. `mkunion.sh`'s `/etc` seed list grew the same files, and `/home` is now copied from `rootfs/home` (previously only the empty skeleton dir existed — su died with `Unable to cd to '/home/clay'` until this was seeded).
- **Verified via the serial FIFO, prompt-graded.** `verify-login.sh` boots the installed disk through `-serial pipe:` and answers the login prompts like a human — but grades on the bash PROMPT (`root@clay:~#`, `clay@clay:~`), never on echoed command text: agetty/login echo typeahead into the serial log, so an echoed "marker" is a false-positive minefield. Every multi-stage wait also tracks an *occurrence count* (the nth `Password:`, the nth `clay login:`), which is how the driver proves the logout→login respawn rather than re-matching the first prompt. 13 checks: both password logins, `su - clay` (uid 1000 + wheel via setsid-less exec), writeable `/home/clay`, shadow 0600, setuid bits, `useradd`, respawn, SIGTERM power-off. `verify-all.sh`'s two Phase 8 rows shell out to this script (13 checks) and to `verify-uefi.sh` (6 checks, listed in 5.11) — the same evidence, collected by one command.

---

### 5.13 Package signing enforcement + on-box package manager (Phase 9)

- **Why package signing.** The Phase 7/8 docs were honest: upstream tarball GPG
  verification was live (fetch-sources.sh), but `.clay` package signing was a
  documented TODO — nothing enforced. Phase 9 makes it real: every package is
  signed at build time with a project-owned GPG key, and the signature is
  verified both at build (pkg-closure.sh) and on the running system
  (clay-pkg verify/install). The trust chain is now complete:
  source tarball GPG → build → package GPG → on-box install verify.
- **The keypair.** A dedicated **Ed25519** key (`keys/clay-release-ed25519.{pem,pub}`,
  gitignored) generated by `scripts/generate-signing-key.sh`. The public key is staged into
  the image at `/usr/lib/clay/trusted-keys/` by `mkunion.sh`, as site policy from `rootfs/`.
  Private key never leaves the build host.

  **Superseded.** This was a 4096-bit RSA OpenPGP key with the public key at
  `/etc/clay/clay-pkg-signing-key.asc`. That scheme was unverifiable on a CLAY system —
  measured on the installed root, `gpg`, `gpgv` and `sqv` are all absent — so every
  verification call would have died at keyring setup. Ed25519 via `openssl pkeyutl` uses a
  tool that IS in the package set, adding no runtime dependency. See
  [`privilege-model.md`](privilege-model.md) and `docs/security-remediation-design.md` §1.
- **Signing at build (mkpkg.sh).** After creating the deterministic `.clay`
  tarball, mkpkg.sh signs the byte string `clay-package-v1 <sha256 of the .clay file>` with
  `openssl pkeyutl -sign -rawin`, producing `<pkg>.sig`, and then verifies what it wrote
  before declaring success. **There is no "no key" path**: mkpkg.sh fails rather than
  building an unsigned package, and pkg-closure.sh treats a missing signature as a FAIL
  rather than skipping the check. (It previously printed a warning and exited 0.)
- **Enforcement at closure (pkg-closure.sh).** When the keyring exists, every
  package's `.sig` is verified with `gpg --verify`. Missing or invalid
  signatures = FAIL. 39/39 packages pass.
- **On-box manager: clay-pkg.** A self-contained bash script
  (`src/clay-pkg/clay-pkg.sh`, packaged as `clay-pkg-1.0.clay`). Installed to
  `/usr/bin/clay-pkg`, state in `/var/lib/clay/installed/`. Commands:
  `install` (verifies sig + deps), `remove`, `upgrade`, `list`, `info`,
  `verify` (a .clay file), `verify-installed` (state integrity). Verifies against
  `/usr/lib/clay/trusted-keys/*.pub` — the same trust anchor `clay-install` uses, so the two
  install paths cannot disagree about what is trusted.
  No runtime deps beyond bash + openssl + tar (all in base).

  `verify-installed` used to claim to verify signatures while only checking that three state
  files existed; a tampered file reported "OK: <name> (state intact)". It now re-derives every
  hash in each package's manifest and labels its own limits — packages are not retained after
  installation, so no detached signature can be re-checked there, and it says so.
- **Verified on-box.** `verify-signing.sh` boots the installed image and runs
  `clay-pkg verify/list/info/verify-installed` — all pass. The system can now
  install/upgrade packages from `.clay` files with full signature verification.

---
 
### 5.14 Installed-system workflows (Phase 10)
 
- **Why remote operations.** Phase 9 gave us a working on-box package manager for
  local `.clay` files — install, remove, upgrade, verify. But a real distro needs
  to fetch packages from a repository. Phase 10 adds the missing pieces:
  repository configuration, index synchronization, search, remote install,
  bulk upgrade, and transaction history with rollback.
- **Repository model.** A CLAY repository is a directory (local or HTTP) with:
  - An `index.txt` file listing all packages (name, version, arch, deps, sha256,
    description, download URL).
  - The `.clay` package files and their `.sig` signatures.
  The `repos.conf` file at `/etc/clay/repos.conf` lists enabled repos
  (one per line: `name|url|enabled`). Signatures are verified against
  `/usr/lib/clay/trusted-keys/*.pub`, which ships with CLAY and is **not** delivered by a
  repository — a key served alongside the packages it signs would not be a trust anchor.
- **Sync & index.** `clay-pkg sync` fetches `index.txt` from each enabled repo
  via `curl` (supports `file://`, `http://`, `https://`). The parsed index is
  stored in `/var/lib/clay/index/<repo>.idx`. This local index enables fast
  search and version comparison without network round-trips.
- **Search & remote install.** `clay-pkg search <term>` does a case-insensitive
  grep over the local index (name + description). `clay-pkg install-remote
  <name>` looks up the latest version in the index, downloads the `.clay` and
  `.sig` from the URL, verifies the signature, checks dependencies, and installs.
- **Upgrade-all.** `clay-pkg upgrade-all` compares each installed package's
  version against the index. For each outdated package, it downloads the new
  version and runs the upgrade (remove old, install new) — all with signature
  verification and dependency checking.
- **Transaction history & rollback.** Every install, remove, or upgrade appends
  a line to `/var/lib/clay/history.log`: `txn-id|type|timestamp|details`. The
  txn-id is `YYYYMMDDHHMMSS-PID`. `clay-pkg history` prints the log.
  `clay-pkg rollback <txn-id>` reverses the transaction: an install becomes a
  remove, a remove becomes a reinstall (if the old package is available), an
  upgrade becomes a downgrade. This is a safety net for broken upgrades.
- **Verified on-box.** `verify-phase10.sh` boots the installed image and runs
  `sync`, `search`, `list`, `history`, `upgrade-all`, `rollback`, `info`,
  `install-remote` — 13 checks total. All commands execute; network operations
  fail gracefully when no repository server is available (exit code 0, helpful
  message). The framework is ready; a repository server (Phase 11+) will make
  it fully functional.
 
---
 
## Chapter 6+ — Release — *to be written*
 
Phase 8 (user accounts), Phase 9 (signing + clay-pkg), and Phase 10
(installed workflows) are done; remaining release-gate work: package
repository server, delta upgrades, graphical installer, more hardened defaults.
 
---

## Glossary (grows with the doc)

- **triplet** (`x86_64-clay-linux-gnu`): CPU-vendor-OS-ABI naming a
  build/host/target platform. `clay` as vendor marks our binaries.
- **sysroot**: directory shaped like the target `/`, used as the root for
  headers/libraries during cross builds.
- **PIE** (position-independent executable): binaries that load at any
  address (ASLR); need `Scrt1.o`+`rcrt1.o`-style startup objects.
- **SSP** (stack protector): compiler-inserted canaries; `--enable-default-ssp`.
- **INTERP / NEEDED**: ELF dynamic section entries — loader path / needed
  libraries (see 2.8).
- **crt objects** (`crt1.o crti.o crtn.o Scrt1.o`): C runtime startup files
  the linker prepends/appends to every executable.
- **UAPI headers**: kernel's exported userspace API (`linux/`, `asm/`).
- **bwrap chroot**: unprivileged container via user namespaces (uid 0
  inside, ordinary user outside); our build jail.
- **defconfig / olddefconfig**: kernel default config / non-interactive
  dependency resolution of `.config`.
- **Kconfig `select`**: A selects B — B is force-enabled while A is on; the
  classic reason a `--disable` does not stick (see 4.2).
- **DESTDIR**: `make install DESTDIR=$dir` installs to `$dir` while the
  binary still believes its prefix (`/usr`); the packaging/staging trick.
- **switch_root**: replace the root filesystem and exec a fresh PID 1 on it;
  transfers the mounted `/proc /sys /dev` (5.5).
- **slirp / user-mode networking**: QEMU's built-in NAT (10.0.2.0/24;
  .15 guest / .2 gateway / .3 DNS forwarder); no host privileges.
- **DHCP lease**: address + route + DNS temporarily assigned by a DHCP
  server; `udhcpc` hands it to a handler script (`default.script`).
- **merged-usr**: `bin sbin lib lib64 → usr/*` symlink layout; one true tree
  under `/usr`.
- **initramfs / cpio**: RAM-resident early root filesystem; `gen_init_cpio`
  builds the archive, listing device nodes textually (no root needed).

---

## How to memorize (recommended method)

1. **Why before what.** For every flag, first say aloud what breaks without
   it — the doc gives you the failure for each one. If you cannot name the
   failure, you do not know the flag yet.
2. **One package by hand.** Re-run a single script (binutils pass 1 is
   fastest), then break one thing deliberately (wrong `--target`, missing
   `PATH` entry) and read the resulting error. Each toolchain-notes entry
   started exactly this way.
3. **Read binaries, not just logs.** After each build, run the 2.8 trio
   (`file`, INTERP, NEEDED) on one artifact and narrate the load chain.
4. **Spaced check-ins.** Revisit one chapter per session and re-derive its
   configure lines from the dependency story before looking.
5. This file grows with the project — stub chapters get written at phase
   closeouts, same as the roadmap commits.
