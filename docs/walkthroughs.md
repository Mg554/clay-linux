# CLAY Walkthroughs — How Linux Gets Built (and Why Each Command Exists)

My personal study notes for this project: not a transcript of commands, but
the *reason* behind each one. Every section follows the same shape —
**goal → concept → commands → why each flag → how to verify → how it breaks**.
That order is deliberate (see "How to memorize" at the bottom).

Status: Chapters 0–2 are complete (Phases 0–1). Chapters 3+ are stubs that
get filled in as each phase consolidates. Raw command output for everything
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

## Chapter 3 — Phase 2: Base System (chroot self-hosting) — *to be written*

Planned contents: merged-usr rootfs layout + loader symlinks; bubblewrap
userns chroot mechanics; pass-2-native bootstrap compiler
(`--host=$tgt`, `--with-native-system-header-dir`, `--with-build-sysroot`
and the bare-glimits.h incident); pure-native pass 1 (binutils→GMP→gcc,
ldconfig cache timing, `set -e`/`&&` masking); pass 2 (glibc live-replace,
15 tools, C23 policy, `FORCE_UNSAFE_CONFIGURE`, bzip2/pkgconf/perl additions,
`PERL=no` cache override); retiring the cross sysroot.

## Chapter 4 — Phase 3: Kernel & Boot — *to be written*

Planned contents: defconfig tuning for QEMU (virtio/serial/8250,
no-modules, Kconfig `select`-chain tracing: regdb→keyring→extract-cert);
perl/OID-registry host-tool gap; static busybox (+`tc`/CBQ incompatibility);
`gen_init_cpio` initramfs without privileges; `/init` design; QEMU
`-kernel/-initrd`, KVM vs tcg, serial-marker boot test.

## Chapter 5+ — Packaging, installer, networking, release — *to be written*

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
