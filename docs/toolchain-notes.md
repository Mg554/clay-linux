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
## 2026-09-19 — native binutils 2.46.1: ldmain.c missing <limits.h> (<unistd.h>)

First chroot-native binutils build died in `ld/ldmain.c` (`set_program_name`):
`error: 'PATH_MAX' undeclared`. `ldmain.c` uses `PATH_MAX`/`readlink` without
including `<limits.h>`/`<unistd.h>` — older glibc headers provided them
transitively (the host cross-build passed), CLAY glibc 2.44 does not.
Fix: `chroot-pass1-native.sh` step 1 seds both includes in after
`#include <string.h>` before configuring (fresh extract each run, so the
patch applies cleanly).
## 2026-09-19 — native gcc self-test: libmpc.so.3 not found (stale ld.so.cache)

First chroot-native gcc build compiled fine but died running its own cc1 in
`s-selftest-c/c++`: `error while loading shared libraries: libmpc.so.3`.
GMP/MPFR/MPC install to `/usr/lib`, which is NOT in the loader compiled-in
default path — it resolves only via the cache (`/etc/ld.so.conf` lists it),
and the cache dated from before the install (step 0). Fix: `/sbin/ldconfig`
right after the numeric-libs install in `chroot-pass1-native.sh` (and after
zlib/elfutils in `chroot-pass2-native.sh` for the same reason).
## 2026-09-19 — bootstrap gcc installed a BARE glimits.h (no #include_next)

The native-binutils `PATH_MAX` failure survived the `<limits.h>` sed patch:
the preprocessed TU only ever saw gcc's own freestanding `limits.h`.
Root cause one level deeper: the pass-2-native bootstrap compiler
(`build-gcc-pass2-native.sh`, `--host=$tgt` cross, no `--with-sysroot`)
installed `include/limits.h` as RAW `glimits.h` — no `limitx.h` wrapper, no
`limity.h` `#include_next` tail. gcc generates the chaining wrapper only when
`LIMITS_H_TEST` (`[ -f $(BUILD_SYSTEM_HEADER_DIR)/limits.h ]`) passes, and
for this configuration that dir defaults to `$tooldir/sys-include`, which
does not exist (proven in `build/gcc-pass2-native.log`: the `else` branch
`cat glimits.h > tmp-xlimits.h` ran). Every TU built inside the chroot then
got ISO-only limits and NEVER saw glibc's `limits.h` (`PATH_MAX`, …).
Fix: `--with-build-sysroot=$PREFIX` (build-time only; runtime paths
unchanged — `/` is the sysroot in the chroot), so the test finds the glibc
`limits.h` and the chaining header is installed. Regression gate added to
the script: installed `limits.h` must contain `#include_next <limits.h>`.
Bonus: target libs now also build against CLAY headers instead of missing
dirs. The `ldmain.c` sed in `chroot-pass1-native.sh` stays as belt-and-braces
for the genuine upstream missing-include fragility.
## 2026-09-19 — perl Configure defaults to `cc`, chroot has only `gcc`

Step 3c died in Configure: `cc: command not found … aborting`. Perl defaults
its compiler to `cc`; the chroot ships `gcc` with no `cc` alias, and `-e`
answered the fatal "try gcc anyway?" prompt with its default `n`. Fix:
`-Dcc=gcc` in the Configure flags. (Checked: kernel and busybox both default
to `gcc` explicitly, so no global `cc` symlink is needed yet.)
## 2026-09-20 — installed boot: busybox links, merged-usr, quoting geology

First installed-image boot failed three times, three lessons:
1. `switch_root: can't execute /bin/sh`: `busybox --install` points every
   applet link at `/proc/self/exe` (the absolute stage path) — dead once
   packed. Fixed in the pack driver by repointing the whole farm to relative
   `busybox` (all links sit beside the binary).
2. Same boot, missing merged-usr: staged payloads land in top `bin/ sbin/
   lib64/` (busybox farm, util-linux sbindir, glibc rtlddir loader) but the
   system is merged-usr. `mkunion.sh` now folds them into `usr/*` with
   no-clobber (`cp -rn`, quiet — unlike `tar -k`, which exits nonzero on
   every skip) so real tools beat same-named applets (bash `sh`, coreutils
   `test`, util-linux `ipcrm`…), then links the dirs. Precedence rule
   recorded: existing `usr/` files win, matching the live rootfs.
3. Self-deleted `--install` line: a rewrite of the initramfs block dropped
   the applet-farm command; the cpio loop over an empty dir fails silently
   (empty loop, exit 0) and the kernel panics on missing `/bin/sh`. Now
   guarded by an explicit `[ -e bin/sh ] || FATAL` right after install.
4. The deep one: `/init` shipped with `$(uname -r)` EXPANDED (host kernel
   baked in) despite a `<<'EOF'` heredoc. Root cause: the heredoc sits
   inside the single-quoted `driver='…'` string, so its quotes terminate
   the OUTER string and arrive stripped — the variable holds `<<EOF`
   (verified by dumping `$driver` through hexdump). Rule: inside
   driver strings, single-quote characters are FORBIDDEN (use `\"`,
   backticks, or unquoted heredoc + `\$`). Fix here: `<<EOF` + `\$(…)`.
Boot verdict: `CLAY-INSTALLED-ROOT-OK` + `sh-5.3#` from the disk image.
## 2026-09-20 — installed networking: rc.boot proto-init + udhcpc

Roadmap Phase 5 networking. Everything needed was already in the image —
kernel `VIRTIO_NET=y` (x86_64 defconfig keeps it built-in even with MODULES
off), busybox `udhcpc/ifconfig/ip/ping/nslookup` applets survived the
merged-usr fold (no real-tool collisions), iproute2 `ip` present. So: no
kernel/busybox rebuild, only `/etc` + boot path.
- `init-etc.sh` now also generates `/etc/hostname`, `/etc/udhcpc/default.script`
  (lease handler: ifconfig address, `ip route add default`, resolv.conf from
  `$dns`) and `/etc/rc.boot` — a proto-init that runs as PID 1 after
  `switch_root`: `CLAY-INSTALLED-ROOT-OK`, hostname, lo+eth0 up, bounded
  `udhcpc -q -t 5 -T 1` (dead NIC must not hang boot), prints
  `CLAY-NET-OK`/`CLAY-NET-FAIL` on the lease, then `exec /bin/sh`.
- initramfs `/init` now hands off to `/etc/rc.boot` when present (fallback:
  bare shell via switch_root, old images keep working).
- `run-qemu.sh --installed` gained `-netdev user -device virtio-net-pci`.
- Verified live in QEMU: `inet 10.0.2.15/8` via DHCP, default via 10.0.2.2,
  resolv.conf = 10.0.2.3, and `nslookup example.com` returned real A records
  through slirp's DNS forwarder. Plain initramfs boot unchanged (PASS).
## 2026-09-20 — pkgconf searches ONE libdir; consolidate stray .pc files

e2fsprogs linked with no `-lblkid -luuid` despite direct `-l` probes passing:
`uuid/blkid.pc` were invisible because pkgconf 2.3.0 searches only
`<its-libdir>/pkgconfig` (+datadir) — no multi-dir support, and the
`--with-pkg-config-path` knob I first reached for does not exist in 2.3.0
(zero hits in configure.ac; unrecognized flags only warn). Two-part fix:
(1) pkgconf configured `--libdir=/usr/lib64` (matches the tree convention),
rebuilt live; (2) producers that drop `.pc` files in `/usr/lib/pkgconfig`
(pass-1 numeric libs, python, elfutils) are consolidated into
`/usr/lib64/pkgconfig` — file location is independent of the lib paths
inside the metadata. A consolidation step at the end of the pass-2 driver
keeps full rebuilds convergent. Verified: `pkg-config --libs uuid blkid`
and the gmp/python/libelf set all resolve.
## 2026-09-20 — install-time chown/setuid impossible in single-mapped userns

`make install` died at `chgrp tty /usr/bin/wall` — not "invalid group" this
time (the group now exists) but `Invalid argument`: bwrap maps only uid/gid
0, so any id change is EINVAL. Fix uses util-linux's own gates:
`--disable-makeinstall-chown --disable-makeinstall-setuid
--disable-makeinstall-tty-setgid`. Correct for two independent reasons: the
operations are *impossible* here, and *meaningless* yet on a single-user
rootfs (wall/write work for root without setgid; bits can be set later on a
real multi-user install). Lesson: distinguish missing-prerequisite failures
from impossible-operation failures — the first wants the prereq, the second
wants the operation disabled.
## 2026-09-20 — project move broke 15 absolute symlinks (now relative)

After rsyncing to `/mnt/WD/testproject`, `init-etc.sh` failed linking its
smoke test: `ld: cannot find Scrt1.o`. Root cause: 15 symlinks with absolute
targets under the old prefix — 4 crt seeds (`toolchain/$tgt/lib/`, from both
gcc-pass2 scripts) and 11 kernel-header merges (`toolchain/usr/include/`,
from build-glibc.sh) — all dangling at `/home/clay/…`. Fix: re-pointed as
relative links (`../../usr/lib64/…`, `../../include/…`; verified each
resolves, full-tree scan for absolute project links now clean) and switched
all three scripts to `ln -sfnr` so rebuilds never reintroduce absolute ones.
Lesson: `rsync -a` preserves links faithfully — including faithfully-broken
ones. Any future move needs this scan.
## 2026-09-20 — procps install wants po4a-generated mans; empty LINGUAS

`make install` died wanting `po-man/sv/free.1` etc.: translated mans generate
via po4a (absent; `--disable-nls` does not empty that loop). Fix: `make
install LINGUAS=` — `po-man/Makefile` declares `LINGUAS ?= …`, i.e. the
override point exists for exactly this; English mans install normally and
ungeneratable translations are skipped rather than faked. (Building po4a —
a perl-module tree — for docs would invert the dependency pyramid.)
## 2026-09-20 — procps translated mans need po4a (first attempt: --disable-nls)

First failure mode: `make install` wanted `po-man/*/free.1`, generated via
po4a (absent). First attempt `--disable-nls` (consistent with the tree) did
NOT clear it — the man-translation loop is independent of message catalogs.
Real fix is the previous entry (empty LINGUAS).
## 2026-09-20 — procps finds curses only via pkg-config; enable ncurses pc-files

procps configure died: `ncurses support missing/incomplete` — it probes
curses EXCLUSIVELY through `pkg-config` (`ncursesw`, then `ncurses`), and our
ncurses installed no `.pc` files at all (needs `--enable-pc-files`, off with
our flag set). Fix: rebuild ncurses natively with `--enable-pc-files`
appended — metadata only, zero ABI change (same narrow libs, existing
binaries untouched), and the flag is now pinned in the pass-2 driver. Fourth
instance of the narrow-ncurses fallout, each hitting a different consumer
mechanism (missing symbols, missing metadata). The wide transition stays
deferred: it would rename the libs out from under bash/readline-linked
binaries and cascade.
## 2026-09-20 — util-linux cfdisk needs wide curses; starve the detector

Native util-linux died in `disk-utils/cfdisk.c`: `get_wch` undeclared — same
narrow-ncurses root cause as python `_curses` (wide symbols missing from the
temp narrow ncurses). There is deliberately no `--disable-cfdisk`: the
`UL_BUILD_INIT([cfdisk])` macro reads `$enable_cfdisk`, but no
`AC_ARG_ENABLE` ever defines it (verified: zero hits in generated
`configure`). Fix: `--without-ncursesw --without-ncurses` — with no curses
detected, cfdisk's `UL_REQUIRES_HAVE` fails and only cfdisk is skipped;
`fdisk`/`sfdisk` (the scriptable tools the installer needs) do not use
curses. (Broad `--disable-fdisks` would have killed those too.)
## 2026-09-19 — glibc PERL=no must be a CACHE override, not env

Follow-up: moving perl after glibc was NOT sufficient — an earlier run had
already installed perl into the live rootfs, so glibc configure still found
`PERL=/usr/bin/perl` and ran the test. Worse, naive `PERL=no ../configure`
does nothing: autoconf honors `$PERL` only when it looks like a path
(`[\\/]*`), otherwise it falls through to the PATH search. The working
spelling is the cache override `ac_cv_path_PERL=no` (verified: `config.make`
shows `PERL = no`). This is a supported upstream configuration, not a lie:
every PERL-guarded build use is a test-suite memcheck helper (catgets/
dirent/elf/iconvdata/intl are all `tests-special`; we do not run the suite),
and the installed payload is identical. Deterministic on fresh and stale
trees alike.
## 2026-09-19 — glibc install self-test fails on 3 libs upstream never ships

`make install` (native, live rootfs) died at the end in
`test-installation.pl`: `ld: cannot find -lnsl -lnss_dns -lunwind`. Root
causes, all by design: nss modules are dlopen-only (no linker names),
`libnsl.so` is deliberately not installed (`install-lib-ldscripts` pretends
it away in nis/Makefile), and libunwind is external LLVM. The test runs only
when `prefix=/usr` + no `install_root` + `PERL != no` — which is exactly why
the phase-1 cross install (install_root) skipped it silently. Fix is ORDER,
not fakery: perl moved to step 5b, AFTER glibc, so glibc configures with
`PERL=no` and upstream skips its own test — the same condition LFS trips
over naturally. (Forcing `ac_cv_prog_PERL=no` with perl present would have
been lying to configure; absence is honest.) The install itself was always
complete and coherent — files land before the test runs.
## 2026-09-19 — busybox tc applet vs removed kernel CBQ UAPI

Static busybox build died in `networking/tc.c`: `TCA_CBQ_MAX` etc.
undeclared — the CBQ scheduler UAPI was removed from new kernel headers
(6.12) while busybox 1.38.0 still references it. Fix: disable the `tc`
applet (`CONFIG_TC` off) in the defconfig tweak — traffic control is not
needed for an initramfs boot shell. (Notably, the kernel itself built clean
before this: bzImage 6.12.110 verified as a proper x86 boot executable.)
## 2026-09-19 — kernel needs perl (OID registry generator); building it natively

With the keyring gone, the kernel died at `GEN lib/oid_registry_data.c`:
`perl: command not found` (`lib/build_OID_registry` is a perl host script;
`OID_REGISTRY` stays via the KEYS/X.509 stack). Two paths: amputate the
consumers, or build perl. Amputation was rejected — `KEYS` is selected by
NVMe, NFS, SMB, fscrypt, Ceph, rxrpc (real filesystems, not boot trivia).
So **perl 5.44.0** joins as pass-2 step 3c (LFS-style `Configure`, shrplib+
threads), pinned checksum-only via metacpan API cross-check. Remaining host
tool gap for kbuild is now, as far as known: none (python/bison/flex/bc/
pkgconf/elfutils/perl all native; BTF/pahole and openssl deliberately out).
## 2026-09-19 — kernel extract-cert needs openssl headers (fixed at the selector)

Native kernel build died at `HOSTCC certs/extract-cert`: `openssl/bio.h`
missing. That host tool parses the module-signing trusted keyring
(`SYSTEM_TRUSTED_KEYRING=y` in defconfig) — pointless with `MODULES=n`, so
the first attempt disabled the keyring directly. It did NOT stick:
`olddefconfig` re-enabled it, because a `select`ed symbol cannot be turned
off while its selector holds. Chain traced through Kconfig: defconfig
wireless → `CFG80211_REQUIRE_SIGNED_REGDB` (hidden `default y`) selects
`SYSTEM_DATA_VERIFICATION` → selects `SYSTEM_TRUSTED_KEYRING`. Fix: `--disable
CFG80211_REQUIRE_SIGNED_REGDB` (nothing selects it; no wireless hardware or
signed regdb needed for QEMU boot). Lesson: when `--disable X` will not
stick, trace the `select` chain and disable the top selector. No openssl pin
needed.

CORRECTION, same evening: the story above is incomplete. Host-side testing
against `olddefconfig` showed (a) disabling the regdb symbol alone leaves
`SYSTEM_TRUSTED_KEYRING=y` in place — an explicitly-set visible `=y` is kept
even with no selectors left; and (b) the regdb disable itself is ignored
because the symbol is INVISIBLE (prompt gated on `CFG80211_CERTIFICATION_ONUS`
← `EXPERT`), and olddefconfig forces invisible defaults. The combination
that verifies clean (no keyring, no regdb, no data-verification): enable
`EXPERT` + `CFG80211_CERTIFICATION_ONUS` first (makes the prompt visible),
then disable both symbols. That exact set is now in the driver. Full lesson:
`--disable` fails silently in three distinct ways — live `select` holder,
invisible-symbol default forcing, and stale explicit `=y` — check all three.
## 2026-09-19 — gnulib refuses configure as root (coreutils)

`configure: error: you should not run configure as root (set
FORCE_UNSAFE_CONFIGURE=1 …)`. Inside bwrap we are uid 0 (single-mapped
userns); the cross builds never hit this (they run as non-root clay).
Fix: `export FORCE_UNSAFE_CONFIGURE=1` in the pass-2 driver (harmless for
packages without the check). m4 passed only because its configure never
reached a privileged probe; coreutils `mknod` test tripped it.
## 2026-09-19 — native python _bz2 vs static-only libbz2.a (non-PIC)

With step-3b bzip2 installed, python configure enabled `_bz2` — then the
shared-module link died: `relocation R_X86_64_PC32 … recomile with -fPIC`
against `/usr/lib/libbz2.a`. The plain bzip2 Makefile builds a non-PIC static
lib only. Fix (LFS sequence in step 3b): `make -f Makefile-libbz2_so` first,
`make clean`, then the normal static build + `PREFIX=/usr` install, shipping
`libbz2.so.1.0.8` (+ `.so`/`.so.1` links) into `/usr/lib` manually with an
`ldconfig` after. Self-inflicted ordering interaction: an earlier pass-2 run
had already installed static-only libbz2 into the live rootfs, so a later
python rebuild picked it up. Resolution: bzip2 moved to step 0, AHEAD of
python — python configure enables `_bz2` whenever libbz2 exists, so the
shared lib must already be installed when python configures.
## 2026-09-19 — native elfutils: pkg-config binary required

`configure: error: pkg-config not found` — elfutils demands the tool itself
even with debuginfod/libdebuginfod disabled. Fix: pinned **pkgconf 2.3.0**
(checksum-only: upstream publishes no signature) and build it natively as
step 3c ahead of elfutils, symlinking `pkg-config -> pkgconf` (what
configure probes for).
## 2026-09-19 — chroot tar cannot unpack .tar.bz2 (no lbzip2/bzip2)

Pass-2 elfutils died at unpack: `tar (child): lbzip2: Cannot exec`. The CLAY
tar execs `lbzip2` for bzip2 archives (hard failure, no bzip2 fallback), and
no bzip2-family tool was ever in scope — elfutils and busybox are the only
`.tar.bz2` pins. Fix, all in `chroot-pass2-native.sh` (+ one line in the
kernel script): pinned **bzip2 1.0.8** (sourceware, GPG Good — Mark Wielaard;
see `versions.md`), new step 3b builds/installs it natively (plain Makefile,
`PREFIX=/usr`, roundtrip-verified) before elfutils, and `unpack()` routes
`*.tar.bz2` through `bzip2 -dc … | tar -x` deterministically instead of
relying on tar's decompressor choice. Kernel script busybox extract hardened
the same way (runs after pass 2, so bzip2 exists by then).
## 2026-09-19 — native bc: makeinfo missing for .info rebuild

Pass-2 bc died in `doc/`: `makeinfo: command not found` (`bc.info`, `dc.info`
targets). texinfo was never in the temp-tool scope (the host cross-build had
host makeinfo, hiding this). bc 1.08.1 has no `--disable-doc` knob, but the
tarball ships PREBUILT `.info` files — automake only rebuilds them when the
`.texi` looks newer. Fix: `touch ../doc/bc.info ../doc/dc.info` after unpack
so make treats them as current and installs them as-is. (Same latent trap as
binutils man pages, which benignly ignored their Error 127 — bc does not.)
Ordering trap found on retry: the touch must come AFTER `../configure`,
because config.status regenerates `doc/texi-ver.incl` (a prerequisite of the
`.info` targets) — an earlier touch is still out of date.
## 2026-09-19 — native python: _curses fails against narrow temp ncurses

Pass-2 step 1 died in `Modules/_cursesmodule.c`: wide symbols (`mvwget_wch`,
`mvwins_wstr`, …) implicitly declared — a hard error under python's
`-Werror=implicit-function-declaration`. The temp ncurses in `/usr` is NARROW
(`--disable-widec`); its headers simply lack those prototypes (this is a
missing-feature failure, not a C23 regression). python here is a glibc BUILD
TOOL (stdlib only), so `_curses`/`_curses_panel` are disabled explicitly via
`Modules/Setup.local` (`*disabled*`, the supported mechanism — no
`--without-curses` flag exists). The wide-ncurses transition stays deferred:
swapping the lib ABI mid-rebuild would endanger the running shell and tools
linked against narrow `libncurses.so.6`. Subtlety found on the retry: with an
out-of-tree build, `Setup.local` must be written into the BUILD dir
(`build/Modules/Setup.local`) — makesetup reads it next to the generated
`Setup.stdlib`, and the Makefile silently creates an EMPTY one there when it
is missing, so a source-dir copy is ignored (`MODDISABLED_NAMES` stayed
empty and the module rebuilt).
## 2026-09-19 — pass-1 step-4 test snippet missing #include <stdio.h>

The native toolchain was fully installed, yet the script died SILENTLY at the
hello test: `puts` without a declaration is a hard error under the native gcc
15 C23 default, and `out=$(clay_run …)` failing under `set -e` aborts without
any FAIL line. Same fix applied to the pass-2 hello snippet. Lesson: every
`$(…)` command substitution on a failing path needs an explicit `||`/FAIL
handler nearby, or failures vanish without a trace.
## 2026-09-19 — pipefail + multi-path find trips set -e silently

`cc1=$(find A B -name cc1 … | head -1)` with `set -o pipefail`: when dir B
does not exist, find exits non-zero (message hidden by 2>/dev/null) and the
assignment aborts the script with NO error printed. Fix: `|| true` on the
substitution so the empty result reaches the explicit `FAIL` check.
## 2026-09-19 — `make && make install` under `set -e` hides build failures

Both failures above went UNNOTICED by the driver: `make -j … && make install`
as a statement does not trigger `set -e` when the first make fails (commands
in `&&`-lists are exempt), so the driver marched on and printed a false
`== native toolchain built ==` — binutils/ld and gcc never installed, yet the
driver exited 0. Fix: `make` and `make install` are separate statements in
both native drivers (`chroot-pass1-native.sh`, `chroot-pass2-native.sh`), plus
a `gcc -dumpmachine` native-triplet check in pass-1 step 4 so a surviving
bootstrap compiler can never report PASS. Same-class fix in pass 2: the
temp-tools `echo … | while` pipe-subshell loop is now heredoc-fed so a
mid-list failure aborts the driver.
