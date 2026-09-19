# Toolchain build notes

Dated log of build failures, root causes, and resolutions. Keep entries short;
the fix should also be visible in the relevant `scripts/` file.

## 2026-09-18 — GMP 6.3.0 configure aborts with GCC 16 (host gcc 16.2.1)

**Symptom:** `configure: error: could not find a working compiler` after
"long long reliability test 1" fails, while a plain `gcc -m64` test program
builds fine on the same host.

**Root cause:** GCC 16 defaults to the C23 standard, in which an empty
parameter list `void g(){}` means "no parameters" (previously "unspecified").
GMP 6.3.0's configure long-long reliability test declares `void g(){}` and
then calls `g(i, src, n, got, want, 9)` with six arguments. Under C23 this is
a hard error (`too many arguments to function 'g'; expected 0, have 6`), so
the test never compiles. GMP 6.3.0 (2023) predates GCC 16.

**Resolution:** build GMP/MPFR/MPC with `CFLAGS="-std=gnu17 -O2"` (GNU17 is
the last standard permitting the old-style form). Verified: the failing test
snippet compiles and runs under `-std=gnu17`. Applied in
`scripts/build-gmp-mpfr-mpc.sh`.

**Watch out:** the same C23-vs-old-source clash can reappear in other pre-2024
packages; if a configure test fails to compile for no obvious reason, check
whether it's an old-style prototype issue and consider `-std=gnu17`.

## 2026-09-18 — gcc pass 1 libgcc fails: pthread.h missing (no sysroot yet)

**Symptom:** `gthr-default.h: fatal error: pthread.h: No such file or directory`
while building libgcc (`unwind-dw2.o`), then `make all` Error 2.

**Root cause:** with `--without-headers` and no sysroot, the pass-1 bootstrap
compiler still defaulted to the *posix* thread model, so libgcc's gthread shim
included pthread.h — which cannot exist until glibc is built.

**Resolution:** configure the pass-1 compiler with `--disable-threads`
(single-thread model: no libc headers referenced) and `--with-newlib`
(libgcc assumes no target libc). Applied in `scripts/build-gcc-pass1.sh`.
Pass 2 (final gcc) is built against the new glibc with threads enabled, so the
real threading support is unaffected.

## 2026-09-18 — gcc pass 1 target runtimes fail to configure (no target libc)

**Symptom:** `configure-target-libatomic/libgomp` → `C compiler cannot create
executables`; `libquadmath/libssp` → `Link tests are not allowed after
GCC_NO_EXECUTABLES`; `make all` Error 2.

**Root cause:** the aux target-side runtimes (libgomp, libatomic, libquadmath,
libssp, libitm, libvtv, libsanitizer, libstdc++) are enabled by default for a
linux target, but their configure scripts run link tests against the target
libc, which does not exist yet (`--without-headers` bootstrap). Pass 1 only
needs `gcc` itself plus libgcc.

**Resolution:** explicitly disable all of them in the pass-1 configure
(`--disable-lib{atomic,gomp,quadmath,ssp,itm,vtv,sanitizer,stdc++-v3}`).
Applied in `scripts/build-gcc-pass1.sh`. These runtimes are built properly in
pass 2, once glibc exists.

## 2026-09-18 — glibc 2.44 `make install` fails on `prefix=` override

**Symptom:** the full glibc cross build succeeded, but `make install
install_root=… prefix=/usr` aborts:
`Makerules:914: *** Overriding prefix is not supported. Set DESTDIR instead.`

**Root cause:** glibc 2.44 explicitly forbids overriding `prefix` on the make
command line. The same /usr value was already set at configure time, so the
override was redundant anyway.

**Resolution:** drop `prefix=/usr` from the install line and use only
`make install install_root="$PREFIX"`. (install_root is glibc's classic
equivalent of DESTDIR and is still honored.) Applied in
`scripts/build-glibc.sh`. The script is incremental: it no longer wipes the
build tree on re-run, so the successful compile is reused and only the install
step re-runs.

## 2026-09-18 — gcc pass 2 configure: `gmp.h: No such file or directory`

**Symptom:** pass-2 configure aborts with "Building GCC requires GMP 4.2+,
MPFR 3.1.0+ and MPC 0.8.0+", even though `--with-gmp/mpfr/mpc=$PREFIX` pass
the right `-I`/`-L` flags (visible in config.log). Pass 1 had configured fine
with identical flags.

**Root cause:** a **header-wipe ordering bug**. `build-linux-headers.sh`
originally did `rm -rf "$PREFIX/include"` before copying the kernel UAPI
headers there. That directory also held the gmp/mpfr/mpc headers from
`build-gmp-mpfr-mpc.sh`. Timeline: gmp/mpfr/mpc → gcc pass 1 (headers still
present, configure OK) → **linux-headers `rm -rf` wiped them** → glibc (only
needs kernel headers, unaffected) → gcc pass 2 (gmp.h gone → configure
fails).

**Resolution:**
1. Kernel UAPI headers now install to the **sysroot** `$PREFIX/usr/include`
   (their proper home for `--with-sysroot` compilers); `$PREFIX/include`
   stays reserved for gcc's host-side deps.
2. GMP/MPFR/MPC headers re-installed via `make install` in their existing
   build trees (no rebuild needed).
Both changes applied to `scripts/build-linux-headers.sh` (and verified by
re-running gcc pass 2).

## 2026-09-18 — gcc pass 2 libgcc fails: gnu/stubs-32.h missing (multilib)

**Symptom:** `fatal error: gnu/stubs-32.h: No such file or directory` while
building `x86_64-clay-linux-gnu/32/libgcc` (`generic-morestack.o` via
`shared-object.mk`); the configure probe had already reported
`-m32 … ISO C89 … unsupported`.

**Root cause:** for an x86-64 linux target, GCC defaults to **multilib** and
tries to build a 32-bit libgcc alongside the 64-bit one. Its headers include
glibc's `gnu/stubs.h`, which on x86_64 references `gnu/stubs-32.h` — but our
sysroot glibc is 64-bit only, so that file cannot exist.

**Resolution:** configure gcc pass 2 with `--disable-multilib` (CLAY targets
64-bit only; same choice as LFS). Applied in `scripts/build-gcc-pass2.sh`.

## 2026-09-18 — gcc pass 2 libgcc_s.so link: "cannot find crti.o"

**Symptom:** `ld: cannot find crti.o: No such file or directory` while linking
`libgcc_s.so` (build-in-tree `xgcc` driver uses `-B$PREFIX/$tgt/lib/`).

**Root cause:** the pass-2 compiler's in-tree driver looks for the target's
startup objects (`crt1.o/crti.o/crtn.o`) in `$PREFIX/<target>/lib/`, but
glibc installed them to `$PREFIX/usr/lib64/`.

**Resolution:** seed `$PREFIX/$tgt/lib/` with symlinks to the three crt
objects from `usr/lib64` before running make (CLFS-style). Applied in
`scripts/build-gcc-pass2.sh`.

## 2026-09-18 — gcc pass 2 target runtimes: "cannot find Scrt1.o"

**Symptom:** after the crt.o fix, `libgcc` builds, but configure for the target
runtime libraries (`libgomp`, `libatomic`, `libquadmath`, `libssp`) fails:
`ld: cannot find Scrt1.o` → `C compiler cannot create executables`.

**Root cause:** gcc pass 2 is configured `--enable-default-pie`, so its test
executables (and every future executable) are PIE links, which use **Scrt1.o**
as the startup object. `$PREFIX/$tgt/lib/` had only `crt1.o crti.o crtn.o`
symlinks; glibc does install `Scrt1.o` (in `$PREFIX/usr/lib64/`), it just
wasn't seeded.

**Resolution:** add `Scrt1.o` to the crt symlink seed in
`scripts/build-gcc-pass2.sh` (`crt1.o crti.o crtn.o Scrt1.o`).

## 2026-09-18 — fetch-sources.sh silently skips m4 (digit in package name)

**Symptom:** after extending `docs/versions.md` to 23 packages,
`scripts/fetch-sources.sh` reported "22 verified, 0 failed" — `m4` was never
downloaded, verified, or reported, with no error.

**Root cause:** the table parser matched package rows with
`grep -E '^\| [a-z]+ \|'` and validated names with `^[a-z]+$`. `m4` contains a
digit, so its row failed the regex and was silently skipped (the original 8
packages are all pure-alpha, so the bug went unnoticed).

**Resolution:** broaden both patterns to `[a-z0-9]+` in
`scripts/fetch-sources.sh`. Re-run: **23 verified, 0 failed**.
## 2026-09-18 — m4 1.4.19 (gnulib) fails under GCC 15 C23 default

**Symptom:** cross-build of m4 1.4.19 dies in `lib/gl_avltree_oset.o`:
`gl_oset.h:275: error: expected identifier or '(' before 'int'` plus
`'nodiscard' attribute ignored`.

**Root cause:** the cross gcc is GCC 15.3.0, whose default C standard is
C23 (`__STDC_VERSION__ 202311L`). m4's bundled gnulib then defines
`_GL_ATTRIBUTE_NODISCARD` as `[[__nodiscard__]]`, which is invalid between
`inline` and `int` (`GL_OSET_INLINE _GL_ATTRIBUTE_NODISCARD int`). Same
family as the Phase 1 GMP `-std=gnu17` issue.

**Resolution:** `scripts/build-temp-tools.sh` exports
`CFLAGS="-std=gnu17 -O2"` for all temp-tool cross builds, so gnulib selects
the `__attribute__ ((__warn_unused_result__))` form (config.h line ~2592).

## 2026-09-18 — ncurses 6.5 widec default + bash mkbuiltins host-cc C23

**ncurses 6.5:** since 6.0 the wide-character build is the configure default,
so a plain build installs `libncursesw.so*` and `-lncurses` fails against it.
For the temp-tool stage we add `--disable-widec` (8-bit `libncurses`); wide
support returns with the native rebuild in the chroot.

**bash 5.3:** `builtins/mkbuiltins.c` etc. are built by a host-compiler
detected by configure (`BUILD_CC`, here the host `gcc` 16). Host GCC 16
defaults to C23, where `bashansi.h`'s `typedef unsigned char bool` is a hard
error (`'bool' is a keyword with -std=c23 onwards`). Fix: export
`CC_FOR_BUILD=gcc CFLAGS_FOR_BUILD="-std=gnu17 -O2"` for bash in
`scripts/build-temp-tools.sh`.

**Also fixed:** `verify()` in build-temp-tools.sh always returned 0 because
its final statement was an informational `printf|head`; the `[[ $out == … ]]`
test result was discarded (a failed ncurses smoke test was reported PASS).
Verification now captures an explicit `rc` and returns it.

## 2026-09-18 — pass-2 binutils: plain names in usr/bin, not $tgt-prefixed

When binutils is configured `--host=$tgt --build=<host>` (host==target for
the produced tools), `make install` puts PLAIN-named programs (`as`, `ld`,
`ar`, …) into `$(bindir)` (`usr/bin`) plus per-target copies in
`usr/$tgt/bin/`. There are no `x86_64-clay-linux-gnu-as` files. Inside the
chroot this is what gcc (host==target) expects: it searches plain `as`/`ld`
on `PATH=/usr/bin`. Both `build-binutils-pass2.sh` verification and
`build-gcc-pass2-native.sh` pre-flight were initially written for the
$tgt-prefixed layout and were corrected.
## 2026-09-18 — static GMP/MPFR/MPC need -fPIC for the pass-2-native gcc

`build-gmp-mpfr-mpc.sh` builds STATIC-only numeric libs. The phase-1 gcc
config's gmp link test ran on the host (host==build) and linked non-PIE, so
non-PIC `.a` members were fine. The pass-2-native gcc build runs its config
link test with the cross gcc (`--enable-default-pie`): "relocation
R_X86_64_32 against .rodata… can not be used when making a PIE object".
Fix: `CFLAGS="-std=gnu17 -O2 -fPIC"` for the static libs.
## 2026-09-18 — pass-2-native gcc: zstd host-link leak + libstdc++ not installed

Two bugs found by reading NEEDED of the built cc1 (would have broken gcc
INSIDE the chroot):

1. **zstd:** GCC's configure probes zstd with the BUILD machine's `g++`
   (`g++ -o conftest conftest.cpp -lzstd`), which linked the HOST Fedora
   libzstd; the resulting cc1 has `NEEDED libzstd.so.1` which does not exist
   in the rootfs. Fix: `--without-zstd` (gcc 15 supports it). Verified by
   checking `readelf -d cc1` for zstd / host paths.
2. **libstdc++:** cc1 is a C++ program, but `--enable-languages=c` builds
   libstdc++ for cc1 WITHOUT installing it — no `libstdc++.so.6` in
   `usr/lib64`. Fix: `--enable-languages=c,c++` (also LFS-standard; the C++
   runtime ships with the compiler).

Both flags now also pinned in the chroot-native driver
(`chroot-pass1-native.sh`) for build determinism.
## 2026-09-18 — pass-2-native needs a c,c++ driver for C++ self-tests

Enabling c,c++ in the pass-2-native gcc made its build run `s-selftest-c++`,
which invokes the build-time driver found on PATH — the PHASE-1 cross gcc is
`--enable-languages=c` only and dies with "language c++ not recognized"
(although all C++ front-end sources compile fine with the C compiler).
Fix: rebuild the phase-1 cross compiler (scripts/build-gcc-pass2.sh) with
--enable-languages=c,c++ (also LFS-style) + --without-zstd (same host-zstd
leak guard as pass-2-native).
## 2026-09-19 — target-bound compilers cannot smoke-run on the host

Attempted on-host `hello` smoke with the pass-2-native (target-bound) gcc was
WRONG: the kernel gives the driver AND its forked cc1/collect2 the HOST
loader + HOST libc (compilers are not leaf processes like the temp tools).
Removed from build-gcc-pass2-native.sh — static checks (interp, NEEDED,
libstdc++ presence) are the host-side gate; the runtime proof is the
in-chroot compile+run in chroot-pass1-native.sh step 4.
## 2026-09-19 — glibc binaries request /lib/ld-linux… (getconf/ldconfig dead in chroot)

First run of chroot-pass1-native.sh died at the driver's `getconf` probe:
"/usr/bin/getconf: cannot execute: required file not found". Root cause: the
cross glibc was configured `libc_cv_rtlddir=/lib`, so glibc's OWN binaries
(getconf, ldconfig, ldd, …) request INTERP `/lib/ld-linux-x86-64.so.2`, while
the loader lives in `/usr/lib64` and cross-gcc-linked binaries request
`/lib64/…` (which resolves via the merged-usr symlink). `/lib -> usr/lib` did
NOT serve the loader. Side effect: the chroot's `/sbin/ldconfig` had been
silently failing behind `|| true` — the loader cache was never populated
(dynamic binaries only worked via the loader's default search dirs).
Fix: init-rootfs.sh now adds `usr/lib/ld-linux-x86-64.so.2 ->
../lib64/ld-linux-x86-64.so.2` and verifies the `/lib/...` path resolves.
The native glibc rebuild (pass 2) will use rtlddir=/lib64 and drop the need.
## 2026-09-19 — init-rootfs imported the CROSS gcc's libexec over the native one

After rebuilding the pass-2-native gcc with
`--with-native-system-header-dir=/usr/include`, the chroot STILL showed an
empty cc1 include search list (all dirs "nonexistent", prefixed with
/home/clay/testproject/toolchain). Root cause: that cc1 was the CROSS pass-2
gcc's cc1 (--with-sysroot=<host toolchain> baked in), copied over the native
one by init-rootfs.sh's `for d in bin sbin libexec share` loop: the sysroot
has BOTH libexec layouts — toolchain/libexec/ (cross gcc, --prefix=$toolchain)
and toolchain/usr/libexec/ (pass-2-native gcc, --prefix=/usr + DESTDIR). The
libexec import ran AFTER the usr/ copy and shadowed it. The cross libexec is
host-side state and is never valid inside the rootfs. Fix: libexec removed
from the import list; init-rootfs now only ships the native /usr/libexec.
Verification: chroot `gcc -E -v` shows /usr/lib64/gcc/…/include + /usr/include,
and compile+run works inside the chroot.
## 2026-09-19 — pass-1 native builds must NOT use cross-style --host=$tgt

GMP's native configure died with "could not determine
x86_64-clay-linux-gnu-ar interface": with --host=$tgt, libtool looks up
$tgt-ar and finds the pass-1 CROSS binutils binaries imported from
toolchain/bin into rootfs/usr/bin — those are HOST-linked (built with the
host gcc) and unusable as build tools inside the chroot. Fix: drop
--host/--build everywhere in chroot-pass1-native.sh (true native configure,
LFS chroot style). Plain tool lookups then hit the CLAY-built tools: the
pass-2 cross binutils' plain as/ld/ar (target-bound, chroot-valid) and, once
built, the native binutils. Order changed to binutils → GMP/MPFR/MPC → gcc
(everything after binutils wants its native ar/ld). Same fix applied to the
--rebuild-check driver.
## 2026-09-19 — gawk 5.4.1 mis-compiles gcc's option tables (downgraded to 5.3.2)

chroot-native gcc build died in `make all-gcc`: options.cc (GENERATED) threw
`#error 0Wunused-variable does not have a Var() flag` and ~dozens like it.
options.cc differs from the same generator run on the host — traced upstream
to `optionlist`, produced by gcc's `opt-gather.awk`: gawk 5.4.1 output DROPS
the `###Driver` section marker and injects a stray `0` line (verified by
running opt-gather.awk over the same .opt files with host gawk 5.3.2 vs CLAY
gawk 5.4.1 — different sha256, host output correct). Downstream
optc-gen.awk then mismatches Var flags and emits the #error cascade.
Fix: pin gawk 5.3.2 (the version proven correct by both host gcc builds);
re-fetched, GPG Good (Arnold Robbins), re-cross-built into the sysroot.
