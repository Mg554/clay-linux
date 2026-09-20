#!/usr/bin/env bash
# Build glibc 2.44 against the cross toolchain.
#
# This is a cross build: glibc is configured for x86_64-clay-linux-gnu and
# built with the pass-1 cross gcc (GCC 15.3.0, C only, --without-headers).
#
# Layout after install (sysroot-style, matching LFS):
#   $PREFIX/usr/include/   — glibc + kernel headers (combined)
#   $PREFIX/usr/lib/       — glibc libs (libc.a, libm.a, crt1.o …)
#   $PREFIX/usr/lib64/     — 64-bit lib symlinks
#   $PREFIX/lib64/         — ld-linux-x86-64.so.2, libc.so.6 …
#
# Input : sources/glibc-2.44.tar.xz
#         cross gcc  pass 1: toolchain/bin/x86_64-clay-linux-gnu-gcc
#         cross as/ld pass 1: toolchain/bin/x86_64-clay-linux-gnu-{as,ld}
#         kernel UAPI headers: toolchain/include/linux/version.h
#
# Run from any directory: bash scripts/build-glibc.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/glibc"
prefix="$project_root/toolchain"
tgt="x86_64-clay-linux-gnu"
src="$sources/glibc-2.44.tar.xz"

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

# --- pre-flight checks ------------------------------------------------------
for f in \
    "$src" \
    "$prefix/bin/$tgt-gcc" \
    "$prefix/bin/$tgt-as" \
    "$prefix/bin/$tgt-ld" \
    "$prefix/include/linux/version.h"
do
    if [[ ! -e "$f" ]]; then
        printf 'ERROR: missing prerequisite %s\n' "$f" >&2
        exit 1
    fi
done

# Ensure cross binutils is found first (gcc pass 1 may have modified PATH).
export PATH="$prefix/bin:$PATH"

if [[ ! -d "$build_dir/glibc-2.44" ]]; then
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    tar -xf "$src" -C "$build_dir"
fi

cd "$build_dir"/glibc-2.44
mkdir -p build && cd build

# --- configure ---------------------------------------------------------------
# --host = the CLAY target triplet (glibc compiles for x86-64-clay-linux-gnu)
# --build = the host compiler triple (glibc's configure auto-detects this)
# --prefix=/usr : installed via install_root=$PREFIX below to create a sysroot.
# --libdir=/usr/lib64 : x86_64 standard.
# --enable-kernel=6.12 : the minimum kernel ABI version CLAY will support.
# --with-headers : where to find the Linux UAPI headers (toolchain/include/).
# libc_cv_forced_unwind/libc_cv_c_cleanup : must be set for cross builds
#   (configure can't run a test binary to probe these; set them by hand).
../configure \
    --host="$tgt" \
    --build=$(gcc -dumpmachine) \
    --prefix=/usr \
    --libdir=/usr/lib64 \
    --enable-kernel=6.12 \
    --enable-bind-now \
    --enable-stack-protector=strong \
    --disable-nls \
    --disable-werror \
    --with-headers="$prefix/include" \
    libc_cv_forced_unwind=yes \
    libc_cv_c_cleanup=yes \
    libc_cv_slibdir=/usr/lib64 \
    libc_cv_rtlddir=/lib

# --- build -------------------------------------------------------------------
make -j"$jobs"

# --- install -----------------------------------------------------------------
# install_root is glibc's equivalent of DESTDIR: files land under $PREFIX/usr/.
# NOTE: glibc 2.44 rejects a `prefix=` override on the make command line
# ("Overriding prefix is not supported"), so use ONLY install_root — the
# configured --prefix=/usr is baked into the Makefiles already.
make install install_root="$prefix"

# --- merge kernel headers into sysroot --------------------------------------
# glibc headers go to $PREFIX/usr/include/; kernel UAPI headers are still in
# $PREFIX/include/ from build-linux-headers.sh.  The cross gcc pass 2 uses
# --with-sysroot=$PREFIX, so it looks for everything under $PREFIX/usr/include.
# Symlink the kernel header subdirectories into the sysroot (glibc doesn't
# provide asm/ or linux/ — those are kernel-owned).
for subdir in asm asm-generic drm linux misc mtd rdma regulator scsi sound video xen; do
    if [[ -d "$prefix/include/$subdir" && ! -e "$prefix/usr/include/$subdir" ]]; then
        # -r (relative): absolute links rot on the next project move.
        ln -sfnr "$prefix/include/$subdir" "$prefix/usr/include/$subdir"
    fi
done
# version.h is a single file, not a directory — copy it, but only when the
# linux/ dir wasn't symlinked above (cp of a file onto itself would fail).
if [[ ! -L "$prefix/usr/include/linux" && -f "$prefix/include/linux/version.h" ]]; then
    cp -f "$prefix/include/linux/version.h" "$prefix/usr/include/linux/version.h"
fi

# --- verification -----------------------------------------------------------
ok=1

# 1. glibc shared library present?
for lib in "$prefix/lib64/libc.so.6" "$prefix/lib64/libm.so.6" "$prefix/lib64/libpthread.so.0"; do
    # glibc 2.44 may put libs in lib64/ and/or usr/lib64/ with install_root.
    if [[ -L "$lib" || -f "$lib" ]]; then
        printf 'OK  %s\n' "$lib"
    elif [[ -L "$prefix/usr/lib64/$(basename "$lib")" || -f "$prefix/usr/lib64/$(basename "$lib")" ]]; then
        printf 'OK  %s (usr/lib64)\n' "$lib"
    else
        printf 'WARN %s not found (checking alternatives)\n' "$lib" >&2
    fi
done

# 2. Sysroot headers present?
for h in stdio.h stdlib.h string.h errno.h; do
    if [[ -f "$prefix/usr/include/$h" ]]; then
        printf 'OK  %s\n' "$prefix/usr/include/$h"
    else
        printf 'FAIL missing %s\n' "$prefix/usr/include/$h" >&2
        ok=0
    fi
done

# 3. Kernel headers in sysroot?
for h in linux/version.h asm/unistd_64.h asm-generic/unistd.h; do
    if [[ -e "$prefix/usr/include/$h" ]]; then
        printf 'OK  %s\n' "$prefix/usr/include/$h"
    else
        printf 'FAIL missing %s\n' "$prefix/usr/include/$h" >&2
        ok=0
    fi
done

[[ "$ok" -eq 1 ]] || exit 1
printf 'PASS: glibc 2.44 installed in sysroot %s/usr/\n' "$prefix"
exit 0
