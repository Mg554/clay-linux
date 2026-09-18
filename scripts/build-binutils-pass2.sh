#!/usr/bin/env bash
# Build binutils pass 2: target-bound binutils that will run INSIDE the CLAY
# chroot (LFS ch 5.36 equivalent).
#
# Phase 1 binutils run on the host and emit target binaries. This pass builds
# binutils with --host=$tgt --build=<host>, i.e. the produced as/ld/ar/… are
# THEMSELVES target binaries, linked against CLAY's glibc with CLAY's loader
# interpreter — they execute inside the chroot (rootfs/). They are the
# bootstrap toolchain for the self-hosting native rebuild
# (scripts/chroot-pass1-native.sh, run inside the chroot). Note: because
# host==target for these tools, binutils installs PLAIN-named programs into
# $PREFIX/usr/bin (plus per-target copies in $PREFIX/usr/$tgt/bin); inside the
# chroot gcc finds "as"/"ld" via PATH=/usr/bin.
#
# Prereqs (Phase 1, in $PREFIX): cross binutils (build-binutils-pass1.sh),
# cross gcc pass 2 (build-gcc-pass2.sh), glibc+headers in the sysroot
# (build-glibc.sh, build-linux-headers.sh).
#
# Run from any directory: bash scripts/build-binutils-pass2.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/binutils-pass2"
prefix="$project_root/toolchain"
tgt="x86_64-clay-linux-gnu"
host_build=$(gcc -dumpmachine)
src="$sources/binutils-2.46.1.tar.xz"

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

for f in \
    "$src" \
    "$prefix/bin/$tgt-gcc" \
    "$prefix/bin/$tgt-as" \
    "$prefix/usr/lib64/libc.so" \
    "$prefix/usr/lib64/crt1.o"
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

cd "$build_dir"/binutils-2.46.1
mkdir -p build && cd build

# --host=$tgt: the built tools are target binaries (run inside the chroot).
# CC/AR/... point at the cross tools so the build itself emits target code.
CC="$prefix/bin/$tgt-gcc" \
AR="$prefix/bin/$tgt-ar" RANLIB="$prefix/bin/$tgt-ranlib" \
NM="$prefix/bin/$tgt-nm" STRIP="$prefix/bin/$tgt-strip" \
../configure \
    --prefix=/usr --libdir=/usr/lib64 \
    --host="$tgt" --build="$host_build" \
    --disable-nls --disable-werror \
    --enable-64-bit-bfd --enable-default-hash-style=gnu \
    --enable-gprofng=no
make -j"$jobs"
make install DESTDIR="$prefix"    # -> $PREFIX/usr/bin/$tgt-{as,ld,ar,…}

# --- verification -----------------------------------------------------------
# binutils installed plain-named tools into $PREFIX/usr/bin (and per-target
# copies in $PREFIX/usr/$tgt/bin). Inside the chroot, gcc (host==target) looks
# for plain "as"/"ld" on PATH=/usr/bin — that is the layout we need.
for t in as ld ar ranlib nm; do
    if [[ ! -x "$prefix/usr/bin/$t" ]]; then
        printf 'FAIL: %s missing after install\n' "$prefix/usr/bin/$t" >&2
        exit 1
    fi
done
probe="$prefix/usr/bin/ld"
printf 'file: '; file "$probe"
printf 'interp: '; readelf -l "$probe" | awk '/Requesting program interpreter/{print $NF}' | tr -d ']'
interp=$(readelf -l "$probe" | awk '/Requesting program interpreter/{print $NF}' | tr -d ']')
if [[ "$interp" == "/lib64/ld-linux-x86-64.so.2" ]]; then
    printf 'PASS: pass-2 binutils are target-bound (CLAY loader interpreter).\n'
    exit 0
fi
printf 'FAIL: unexpected interpreter "%s" in pass-2 %s\n' "$interp" "$probe" >&2
exit 1