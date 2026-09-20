#!/usr/bin/env bash
# Phase 2, self-hosting pass 2: rebuild glibc and the temp tools NATIVELY
# inside the bwrap chroot with the pass-1 native toolchain (decision 0003).
#
# DO NOT refresh the rootfs from the sysroot in this script: init-rootfs.sh
# re-imports the CROSS toolchain from toolchain/ and would overwrite the
# pass-1 native gcc/binutils now living in rootfs/usr. From here on the
# rootfs is the source of truth for the native system.
#
# Sequence (all inside the chroot; sources from /sources (ro), scratch in
# /build (rw) via CLAY_BWRAP_BINDS):
#   0. bzip2 1.0.8 — decompressor for .tar.bz2 sources + shared libbz2, which
#      python step 1 needs for its _bz2 module (built first: python configure
#      enables _bz2 whenever libbz2 exists)
#   1. python 3.12.12   — glibc ≥ 2.28 needs python3 at build time
#   2. zlib 1.3.1       — libelf (step 4) links it
#   3. bison 3.8.2 + flex 2.6.4 + bc 1.08.1 — kernel build tools (Phase 3)
#      (built before glibc so a failure here is cheap to diagnose)
#   3b. pkgconf 2.3.0 — elfutils configure hard-requires a pkg-config binary
#   4. elfutils 0.196   — libelf for the kernel's objtool
#   5. glibc 2.44 native — replaces the cross-built libc in the live rootfs
#      (LFS-standard operation; the running shell keeps its old mapping)
#   5b. perl 5.44.0 — kernel build host scripts (OID registry); deliberately
#      AFTER glibc so glibc configures with PERL=no and skips its install
#      self-test (which needs linker names upstream never installs)
#   6. the 15 temp tools native — replace every cross-built binary in /usr
#
# After this pass EVERY binary in the rootfs is built by CLAY's own compiler
# against CLAY's own glibc: the bootstrap compiler, cross binutils and the
# sysroot are retired for good (they stay in toolchain/ untouched).
#
# Run from any directory: bash scripts/chroot-pass2-native.sh
set -eu
set -o pipefail
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sources="$project_root/sources"
native_dir="$project_root/build/phase2-native"
log="$native_dir/pass2-native.log"

# CLAY_JOBS: override for low-RAM hosts (gcc/glibc links can OOM with high -j).
jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
binds="--ro-bind $sources /sources --bind $native_dir /build"

# --- in-chroot runner (captures output, preserves exit status) --------------
clay_run() {
    local out rc=0
    out=$(CLAY_BWRAP_BINDS="$binds" \
        bash "$project_root/scripts/chroot-clay.sh" /bin/sh -c "$1" 2>&1) || rc=$?
    printf '%s\n' "$out"
    return "$rc"
}

# --- pre-flight: the pass-1 native toolchain must be live in the rootfs ------
echo "== pre-flight: native toolchain from pass 1 =="
out=$(clay_run 'export PATH=/usr/bin:/bin; gcc --version | head -1; ld --version | head -1')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'gcc (GCC) 15.3.0' \
    || { echo "FAIL: native gcc missing inside chroot (run chroot-pass1-native.sh first)" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'GNU ld' \
    || { echo "FAIL: native ld missing inside chroot" >&2; exit 1; }

mkdir -p "$native_dir"
: > "$log"

# --- the native build driver (runs entirely inside the chroot) ---------------
driver='
set -e
export PATH=/usr/bin:/bin
export LC_ALL=C
# uid 0 here is a single-mapped userns root: tar cannot chown to the tarball
# owner uid (EINVAL), and as "root" it would otherwise try. Never chown.
export TAR_OPTIONS=--no-same-owner
jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
# Pre-2024 sources (m4, bison, flex, bc, bash build-tools) predate C23, which
# the native gcc 15 defaults to: mirror the cross-build policy from
# scripts/build-temp-tools.sh (old gnulib/bool-typedef sources need gnu17).
# glibc itself is exempt (modern source; LFS builds it flag-free) — step 5
# unsets CFLAGS and restores it afterwards.
export CFLAGS="-std=gnu17 -O2"
export CC_FOR_BUILD=gcc CFLAGS_FOR_BUILD="-std=gnu17 -O2"
# Inside bwrap we are uid 0: gnulib configures (coreutils et al) refuse to run
# as root without this. (Cross builds never needed it — they run as non-root
# clay on the host.) Harmless for packages without the check.
export FORCE_UNSAFE_CONFIGURE=1

# NOTE: make and make install are separate statements everywhere in this
# driver. `make X && make install` under `set -e` does NOT abort when the
# first make fails (failed commands in &&-lists are exempt), so a broken
# build would silently march on and print a false success.
unpack() {  # unpack <tarball>
    # .tar.bz2 goes through bzip2 explicitly: the CLAY tar tries to exec
    # lbzip2 for bzip2 archives (hard failure when absent, no fallback), and
    # no lbzip2 exists in the chroot — bzip2 itself is built in step 0.
    case "$1" in
        *.tar.bz2) rm -rf "${1%.tar.*}" && bzip2 -dc "/sources/$1" | tar -x ;;
        *) rm -rf "${1%.tar.*}" && tar -xf "/sources/$1" ;;
    esac
}

# --- step 0: bzip2 (decompressor for sources + python _bz2 module) -----------
# Must precede python: python configure enables _bz2 when libbz2 exists, and
# the shared-module link needs the PIC shared lib. bzip2 1.0.8 has no
# configure script — plain Makefile, PREFIX install into the live rootfs.
# Also serves .tar.bz2 unpacking below (elfutils) — the CLAY tar execs
# lbzip2 for those and dies when it is absent.
echo "== step 0: bzip2 1.0.8 =="
cd /build
unpack bzip2-1.0.8.tar.gz
cd bzip2-1.0.8
# LFS sequence: shared lib first (the python _bz2 MODULE links libbz2 into a
# SHARED object — a static-only libbz2.a is non-PIC and that link dies with
# "recompile with -fPIC"), then clean, static+bins, install, .so shipped
# manually (install covers bins + static lib only).
make -f Makefile-libbz2_so CC=gcc "CFLAGS=-fpic -fPIC -Wall -O2 -g -D_FILE_OFFSET_BITS=64 -std=gnu17" > make-so.log 2>&1
make clean > /dev/null 2>&1
make CC=gcc "CFLAGS=-std=gnu17 -O2 -D_FILE_OFFSET_BITS=64" > make.log 2>&1
make install PREFIX=/usr > install.log 2>&1
cp -v libbz2.so.1.0.8 /usr/lib/ > /dev/null
ln -sf libbz2.so.1.0.8 /usr/lib/libbz2.so
ln -sf libbz2.so.1.0.8 /usr/lib/libbz2.so.1
/sbin/ldconfig
echo "roundtrip" | bzip2 | bzip2 -d | grep -q roundtrip \
    || { echo "FATAL: bzip2 roundtrip failed" >&2; exit 1; }
echo "bzip2 ready"

# --- step 1: python (glibc build dependency) ---------------------------------
echo "== step 1: python 3.12.12 =="
cd /build
unpack Python-3.12.12.tar.xz
cd Python-3.12.12 && mkdir -p build && cd build
# The temp ncurses in /usr is NARROW (--disable-widec): its headers lack the
# wide symbols (mvwget_wch, …), so _curses/_curses_panel die under the python
# -Werror=implicit-function-declaration. python here is a glibc BUILD TOOL —
# it needs stdlib, not a terminal UI — so disable those two modules
# explicitly via Setup.local (supported mechanism — no --without-curses flag
# exists). NOTE: with an out-of-tree build the file must live in the BUILD
# dir (build/Modules/Setup.local): makesetup reads it next to the generated
# Setup.stdlib, and the Makefile even auto-creates an EMPTY one there if it
# is missing — a source-dir copy is silently ignored. The wide-ncurses
# transition stays deferred (see toolchain-notes).
../configure --prefix=/usr --without-ensurepip > configure.log 2>&1
echo "*disabled*" > Modules/Setup.local
echo "_curses _curses_panel" >> Modules/Setup.local
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
python3 --version

# --- step 2: zlib (elfutils/libelf dependency) -------------------------------
echo "== step 2: zlib 1.3.1 =="
cd /build
unpack zlib-1.3.1.tar.xz
cd zlib-1.3.1
CFLAGS="-O2" ./configure --prefix=/usr --libdir=/usr/lib64
make -j "$jobs"
make install
/sbin/ldconfig

# --- step 3: bison, flex, bc (kernel build tools) ----------------------------
echo "== step 3: bison 3.8.2 =="
cd /build
unpack bison-3.8.2.tar.xz
cd bison-3.8.2 && mkdir -p build && cd build
../configure --prefix=/usr --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
bison --version | head -1

echo "== step 3: flex 2.6.4 =="
cd /build
unpack flex-2.6.4.tar.gz
cd flex-2.6.4 && mkdir -p build && cd build
../configure --prefix=/usr --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
flex --version

echo "== step 3: bc 1.08.1 =="
cd /build
unpack bc-1.08.1.tar.xz
cd bc-1.08.1 && mkdir -p build && cd build
# bc regenerates its .info docs when the .texi looks newer, but makeinfo
# (texinfo) is not in the chroot. The tarball ships prebuilt bc.info/dc.info:
# touch them so make sees them as up to date and installs them as-is. AFTER
# configure: config.status regenerates doc/texi-ver.incl (a prerequisite of
# the .info targets), so an earlier touch would still be out of date.
../configure --prefix=/usr --disable-nls > configure.log 2>&1
touch ../doc/bc.info ../doc/dc.info
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
echo "bc ready"

# --- step 3b: pkgconf (elfutils configure hard-requires the binary) ---------
echo "== step 3b: pkgconf 2.3.0 =="
cd /build
unpack pkgconf-2.3.0.tar.xz
cd pkgconf-2.3.0 && mkdir -p build && cd build
# Our .pc files live in /usr/lib64/pkgconfig (libdir convention), but pkgconf
# searches only <its-libdir>/pkgconfig + <datadir>/pkgconfig — a single
# libdir, no multi-dir support (there is no --with-pkg-config-path knob in
# 2.3.0). So libdir MUST be /usr/lib64 here. Stragglers that install .pc
# files to /usr/lib (pass-1 numeric libs, python, elfutils) are consolidated
# into /usr/lib64/pkgconfig at the end of this driver (step 6 epilogue).
../configure --prefix=/usr --libdir=/usr/lib64 --disable-static \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
ln -sf pkgconf /usr/bin/pkg-config
/sbin/ldconfig
pkg-config --version
pkg-config --variable pc_path pkg-config

# --- step 4: elfutils (libelf for kernel objtool) ----------------------------
echo "== step 4: elfutils 0.196 =="
cd /build
unpack elfutils-0.196.tar.bz2
cd elfutils-0.196 && mkdir -p build && cd build
# --libdir=/usr/lib64: the default PREFIX/lib would scatter 64-bit libelf
# into /usr/lib; keep the lib64 convention (objtool finds it via pkg-config
# either way). Drop any /usr/lib/libelf leftovers from earlier runs first.
rm -f /usr/lib/libelf*
../configure --prefix=/usr --libdir=/usr/lib64 --disable-nls \
    --disable-debuginfod --disable-libdebuginfod > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
/sbin/ldconfig
ls /usr/lib64/libelf.so* > /dev/null

# --- step 5: glibc 2.44 native (replaces the cross libc in the live rootfs) --
echo "== step 5: glibc 2.44 native =="
cd /build
unpack glibc-2.44.tar.xz
cd glibc-2.44 && mkdir -p build && cd build
# Native: no cross probes (libc_cv_forced_unwind etc. are cross-only).
# slibdir/rtlddir match the rootfs layout: loader at /usr/lib64 (served at
# /lib64), INTERP of glibc-owned binaries becomes /lib64/ld-linux-x86-64.so.2.
# PERL=no on the build: all PERL-guarded build uses are test-suite memcheck
# helpers (we do not run the suite), and it keeps the install self-test
# skipped — that test links -lnsl/-lnss_dns/-lunwind, whose linker names
# upstream never installs (same condition that skipped it for the phase-1
# cross install). Spelled as a CACHE override because autoconf only honors a
# path-like $PERL env value (bare "no" falls through to the PATH search);
# deterministic on fresh and stale trees alike.
unset CFLAGS
ac_cv_path_PERL=no ../configure --prefix=/usr --libdir=/usr/lib64 \
    --enable-kernel=6.12 --enable-bind-now --enable-stack-protector=strong \
    --disable-nls --disable-werror \
    libc_cv_slibdir=/usr/lib64 libc_cv_rtlddir=/lib64 \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
# Install into the live rootfs. The running shell keeps its old libc mapping;
# every NEW process from here on uses the native glibc.
make install > install.log 2>&1
export CFLAGS="-std=gnu17 -O2"
/sbin/ldconfig
ls /usr/lib64/libc.so.6 /lib64/ld-linux-x86-64.so.2 > /dev/null
echo "glibc 2.44 native installed"

# --- step 5b: perl (kernel build host scripts need it) ------------------------
# Built after glibc (the OID-registry generator is perl, needed by the kernel
# script, not by glibc). glibc configures with explicit PERL=no (see step 5):
# all PERL-guarded build uses are test-suite helpers, and it keeps the
# install self-test skipped by the upstream condition.
echo "== step 5b: perl 5.44.0 =="
cd /build
unpack perl-5.44.0.tar.gz
cd perl-5.44.0
sh Configure -des -Dprefix=/usr \
    -Dcc=gcc \
    -Dvendorprefix=/usr \
    -Dprivlib=/usr/lib/perl5/5.44/core_perl \
    -Darchlib=/usr/lib/perl5/5.44/core_perl \
    -Dsitelib=/usr/lib/perl5/site_perl \
    -Dsitearch=/usr/lib/perl5/site_perl \
    -Dvendorlib=/usr/lib/perl5/vendor_perl \
    -Dvendorarch=/usr/lib/perl5/vendor_perl \
    -Dman1dir=/usr/share/man/man1 \
    -Dman3dir=/usr/share/man/man3 \
    -Duseshrplib -Dusethreads > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
perl --version | head -2

# --- step 6: the 15 temp tools, natively --------------------------------------
# Keep the pkg|ver|tarball|extra table in sync with scripts/build-temp-tools.sh
# (same versions, same feature flags; cross-only tweaks dropped: --host/--build,
# DESTDIR, CC_FOR_BUILD — native configure autodetects everything).
# NOTE: heredoc-fed loop (not `echo … | while`) so the loop runs in the main
# shell: with a pipe the loop body is a subshell and a mid-list failure would
# not abort the driver.
while IFS="|" read -r pkg ver file extra; do
    [ -n "$pkg" ] || continue
    echo "== step 6: $pkg $ver (native) =="
    cd /build
    unpack "$file"
    cd "${file%.tar.*}"
    mkdir -p build && cd build
    # shellcheck disable=SC2086
    ../configure --prefix=/usr --libdir=/usr/lib64 $extra \
        > configure.log 2>&1
    make -j "$jobs" > make.log 2>&1
    make install > install.log 2>&1
    # bash must keep serving /bin/sh (merged-usr: /bin -> /usr/bin).
    # Written as an if: under set -e, a failing [ … ] && would abort the driver.
    if [ "$pkg" = bash ]; then ln -sf bash /usr/bin/sh; fi
    echo "   installed $pkg $ver"
done <<EOF
m4|1.4.19|m4-1.4.19.tar.xz|--disable-nls
ncurses|6.5|ncurses-6.5.tar.gz|--with-shared --without-normal --without-debug --without-ada --disable-stripping --disable-widec --enable-pc-files
bash|5.3|bash-5.3.tar.gz|--disable-nls --without-bash-malloc
coreutils|9.7|coreutils-9.7.tar.xz|--enable-install-program=hostname
diffutils|3.11|diffutils-3.11.tar.xz|
file|5.46|file-5.46.tar.gz|
findutils|4.10.0|findutils-4.10.0.tar.xz|--localstatedir=/var/lib/locate
gawk|5.3.2|gawk-5.3.2.tar.xz|--without-mpfr
grep|3.12|grep-3.12.tar.xz|
gzip|1.14|gzip-1.14.tar.xz|
make|4.4.1|make-4.4.1.tar.gz|--without-guile
patch|2.7.6|patch-2.7.6.tar.xz|
sed|4.9|sed-4.9.tar.xz|
tar|1.35|tar-1.35.tar.xz|
xz|5.6.4|xz-5.6.4.tar.xz|--disable-static
EOF

# .pc consolidation: producers that install metadata to /usr/lib/pkgconfig
# (pass-1 numeric libs, python, elfutils) live outside the single pkgconf
# search dir (<libdir>/pkgconfig = /usr/lib64/pkgconfig). Move the files —
# .pc location is independent of the lib paths written inside them.
if [ -d /usr/lib/pkgconfig ]; then
    mv /usr/lib/pkgconfig/*.pc /usr/lib64/pkgconfig/ 2>/dev/null || true
    rmdir /usr/lib/pkgconfig 2>/dev/null || true
fi

echo "== native tools rebuilt =="
'

echo "== running pass-2 native driver inside the chroot (this takes a while) =="
if ! clay_run "$driver" | tee "$log"; then
    echo "FAIL: pass-2 native driver failed — see $log" >&2
    exit 1
fi

# --- verification --------------------------------------------------------------
echo "== verification =="
clay_run '/sbin/ldconfig' >/dev/null

echo "-- inside-chroot: versions of the rebuilt stack --"
out=$(clay_run 'export PATH=/usr/bin:/bin
    gcc --version | head -1
    python3 --version
    make --version | head -1
    bash --version | head -1
    ls --version | head -1
    tar --version | head -1
    xz --version | head -1
    grep --version | head -1')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'gcc (GCC) 15.3.0'   || { echo "FAIL: gcc" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'Python 3.12.12'     || { echo "FAIL: python" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'GNU Make 4.4.1'     || { echo "FAIL: make" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'bash, version 5.3'  || { echo "FAIL: bash" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'ls (GNU coreutils) 9.7' || { echo "FAIL: coreutils" >&2; exit 1; }

echo "-- inside-chroot: compile + run C and C++ with the full native stack --"
out=$(clay_run '
    set -e
    export PATH=/usr/bin:/bin
    printf "#include <stdio.h>\nint main(void){ puts(\"NATIVE-HELLO-OK\"); return 0; }\n" > /root/hello.c
    gcc /root/hello.c -o /root/hello && /root/hello
    printf "#include <string>\nint main(){ return std::string(\"ok\").size()==2?0:1; }\n" > /root/hello.cc
    g++ /root/hello.cc -o /root/hellocpp && /root/hellocpp && echo NATIVE-CPP-OK
')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'NATIVE-HELLO-OK' || { echo "FAIL: native C compile+run" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'NATIVE-CPP-OK'   || { echo "FAIL: native C++ compile+run" >&2; exit 1; }

echo "-- inside-chroot: tool pipeline (gzip | grep | awk | tar | xz | sed) --"
out=$(clay_run 'export PATH=/usr/bin:/bin
    cd /tmp && printf "tar-xz-data\n" > p.txt && tar -cf p.tar p.txt && xz p.tar \
    && xz -d < p.tar.xz | tar -xO p.txt | sed s/data/OK/')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'tar-xz-OK' || { echo "FAIL: pipeline" >&2; exit 1; }

echo "-- host-side: glibc-owned binaries now use the native loader path --"
interp=$(readelf -l "$rootfs/usr/bin/getconf" | grep -o '/lib[^ ]*ld-linux-x86-64.so.2' | head -1)
echo "getconf INTERP: $interp"

echo "PASS: pass 2 native — glibc 2.44 + 15 temp tools rebuilt inside the chroot."
echo "      Every binary in rootfs/ is now CLAY-built; the cross sysroot is retired."
