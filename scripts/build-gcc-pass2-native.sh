#!/usr/bin/env bash
# Build gcc pass 2 (native/target-bound): the compiler that will RUN INSIDE
# the CLAY chroot (LFS ch 5.37 equivalent).
#
# Phase 1's gcc-pass2 (build-gcc-pass2.sh) is a classic cross compiler: it
# runs ON the host and emits target binaries. This pass builds gcc with
# --host=$tgt --build=<host>, so cc1/cc1plus/collect2/gcc themselves are
# TARGET binaries — linked against CLAY's glibc with the CLAY loader
# interpreter — and therefore execute inside the chroot (rootfs/). No
# --with-sysroot: at runtime inside the chroot, /usr/include and /usr/lib64
# ARE the system paths. This is the bootstrap compiler for the self-hosting
# native rebuild (scripts/chroot-pass1-native.sh).
#
# Prereqs: build-binutils-pass2.sh (target-bound as/ld in $PREFIX/usr/bin),
# glibc+headers in the sysroot, static GMP/MPFR/MPC in $PREFIX/lib.
#
# Run from any directory: bash scripts/build-gcc-pass2-native.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/gcc-pass2-native"
prefix="$project_root/toolchain"
tgt="x86_64-clay-linux-gnu"
host_build=$(gcc -dumpmachine)
src="$sources/gcc-15.3.0.tar.xz"

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

for f in \
    "$src" \
    "$prefix/usr/bin/as" \
    "$prefix/usr/bin/ld" \
    "$prefix/usr/include/stdio.h" \
    "$prefix/usr/lib64/libc.so" \
    "$prefix/usr/lib64/crt1.o" \
    "$prefix/lib/libmpc.a"
do
    if [[ ! -e "$f" ]]; then
        printf 'ERROR: missing prerequisite %s\n' "$f" >&2
        exit 1
    fi
done

export PATH="$prefix/bin:$PATH"

rm -rf "$build_dir"
mkdir -p "$build_dir"
tar -xf "$src" -C "$build_dir"

cd "$build_dir"/gcc-15.3.0
mkdir -p build && cd build

# The in-tree xgcc links target executables via -B$PREFIX/$tgt/lib; seed that
# dir with the target's crt objects from glibc just like build-gcc-pass2.sh.
# Scrt1.o too: --enable-default-pie makes every executable link a PIE link.
mkdir -p "$prefix/$tgt/lib"
for f in crt1.o crti.o crtn.o Scrt1.o; do
    # -r (relative): absolute links rot on the next project move.
    ln -sfnr "$prefix/usr/lib64/$f" "$prefix/$tgt/lib/$f"
done

# --host=$tgt --build=<host>: target-bound (runs inside the chroot). The C
# source is compiled by the cross gcc (CC=…) so cc1 & friends are target
# binaries. NO --with-sysroot: inside the chroot "/" is the sysroot.
# --enable-languages=c,c++: cc1 is itself a C++ program; with languages=c
# only, libstdc++ is BUILT for cc1 but NOT installed, so the chroot would
# lack libstdc++.so.6 and cc1 would not load. LFS builds c,c++ too.
# --without-zstd: gcc's zstd probe runs with the host g++ and silently links
# the host libzstd (NEEDED libzstd.so.1, absent from the chroot) into cc1.
# --with-native-system-header-dir=/usr/include: this gcc is configured as a
# CROSS compiler (host != build), and cross compilers omit /usr/include from
# their search paths by design. Without --with-sysroot there is no sysroot to
# prepend, so this flag is the only way to bake the chroot's /usr/include
# into cc1's search path (LFS uses it on its pass-2 cross gcc for the same
# reason). Verified needed: GMP's configure died with "cc1: error: no include
# path in which to search for stdc-predef.h" before this flag existed.
CC="$prefix/bin/$tgt-gcc" \
AR="$prefix/bin/$tgt-ar" RANLIB="$prefix/bin/$tgt-ranlib" \
NM="$prefix/bin/$tgt-nm" STRIP="$prefix/bin/$tgt-strip" \
# --with-build-sysroot=$PREFIX: BUILD-TIME ONLY knob (does not alter the
# installed compiler's runtime paths: inside the chroot "/" is the sysroot).
# Without it, BUILD_SYSTEM_HEADER_DIR defaults to $tooldir/sys-include, which
# does not exist, so LIMITS_H_TEST fails and gcc installs a BARE glimits.h
# (no limitx wrapper, no #include_next) as its limits.h. That shadow header
# then hides the real glibc limits.h from every TU the bootstrap compiler
# touches (PATH_MAX etc. undeclared — the native binutils build died on it).
# With the build sysroot set, the test finds $PREFIX/usr/include/limits.h
# (glibc, a prereq above) and the proper chaining limits.h is installed.
# Bonus: target libs (libgcc/libstdc++) also find CLAY headers at build time.
../configure \
    --prefix=/usr --libdir=/usr/lib64 \
    --host="$tgt" --build="$host_build" --target="$tgt" \
    --with-native-system-header-dir=/usr/include \
    --with-build-sysroot="$prefix" \
    --disable-nls \
    --disable-multilib \
    --enable-languages=c,c++ \
    --disable-bootstrap \
    --disable-libsanitizer \
    --without-zstd \
    --enable-default-pie \
    --enable-default-ssp \
    --with-gmp="$prefix" \
    --with-mpfr="$prefix" \
    --with-mpc="$prefix"
make -j"$jobs"
make install DESTDIR="$prefix"    # -> $PREFIX/usr/bin/$tgt-gcc, $PREFIX/usr/lib(64)…

# --- verification -----------------------------------------------------------
probe="$prefix/usr/bin/$tgt-gcc"
if [[ ! -x "$probe" ]]; then
    printf 'FAIL: %s missing\n' "$probe" >&2
    exit 1
fi
printf 'new gcc: %s\n' "$("$probe" --version | head -1)"

if [[ ! -e "$prefix/usr/lib64/libstdc++.so.6" ]]; then
    printf 'FAIL: libstdc++.so.6 not installed (cc1 would not load in chroot)\n' >&2
    exit 1
fi
cc1="$prefix/usr/libexec/gcc/$tgt/15.3.0/cc1"
for p in "$probe" "$cc1"; do
    interp=$(readelf -l "$p" | awk '/Requesting program interpreter/{print $NF}' | tr -d ']')
    printf '%s interp: %s\n' "$(basename "$p")" "$interp"
    if [[ "$interp" != "/lib64/ld-linux-x86-64.so.2" ]]; then
        printf 'FAIL: %s is not target-bound (interp=%s)\n' "$p" "$interp" >&2
        exit 1
    fi
done
deps=$(readelf -d "$cc1" | awk -F'[][]' '/NEEDED/{printf "%s ", $2}')
printf 'cc1 NEEDED: %s\n' "$deps"
if [[ "$deps" == *zstd* ]] || echo "$deps" | grep -qE '/home/|/build/'; then
    printf 'FAIL: cc1 links a host-provided library (%s)\n' "$deps" >&2
    exit 1
fi

# The bootstrap compiler's limits.h must chain to the real glibc limits.h
# (limitx wrapper + #include_next). A bare glimits.h shadows it and hides
# PATH_MAX etc. from everything built inside the chroot (see toolchain-notes).
if ! grep -q '#include_next <limits.h>' "$prefix/usr/lib64/gcc/$tgt/15.3.0/include/limits.h"; then
    printf 'FAIL: bootstrap limits.h lacks #include_next (bare glimits.h installed)\n' >&2
    exit 1
fi
printf 'bootstrap limits.h chains to system limits.h\n'

# The runtime proof of THIS compiler happens inside the chroot
# (chroot-pass1-native.sh step 4 compiles and runs hello with it): a
# target-bound compiler cannot smoke-run on the host — the kernel would give
# the driver and its forked cc1/collect2 the HOST loader and HOST libc
# (compilers are not leaf processes like the temp tools). Static checks above
# (interp, NEEDED, libstdc++ presence) plus the in-chroot run are the gate.
printf 'PASS: pass-2-native gcc is target-bound with clean NEEDED; '\
'in-chroot runtime proof follows in chroot-pass1-native.sh.\n'
exit 0