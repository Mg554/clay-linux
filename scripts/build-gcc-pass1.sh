#!/usr/bin/env bash
# Build gcc pass 1: the cross C compiler for the CLAY target triplet.
#
# Minimal bootstrap compiler: C only, --without-headers (glibc does not exist
# yet), static libgcc. It is used to build glibc; a second full gcc pass
# (scripts/build-gcc-pass2.sh) then produces the final compiler.
#
# Requires: cross binutils (scripts/build-binutils-pass1.sh) and static
# GMP/MPFR/MPC (scripts/build-gmp-mpfr-mpc.sh) in $PREFIX.
#
# Run from any directory: bash scripts/build-gcc-pass1.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/gcc-pass1"
prefix="$project_root/toolchain"
tgt="x86_64-clay-linux-gnu"
src="$sources/gcc-15.3.0.tar.xz"

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

for f in "$src" "$prefix/bin/$tgt-as" "$prefix/lib/libmpc.a"; do
    if [[ ! -e "$f" ]]; then
        printf 'ERROR: missing prerequisite %s\n' "$f" >&2
        exit 1
    fi
done

# Our cross binutils must be found before the host's.
export PATH="$prefix/bin:$PATH"

rm -rf "$build_dir"
mkdir -p "$build_dir"
tar -xf "$src" -C "$build_dir"

cd "$build_dir"/gcc-15.3.0
mkdir -p build && cd build
../configure \
    --target="$tgt" \
    --prefix="$prefix" \
    --disable-nls \
    --disable-shared \
    --disable-threads \
    --with-newlib \
    --enable-languages=c \
    --disable-libatomic \
    --disable-libgomp \
    --disable-libquadmath \
    --disable-libssp \
    --disable-libitm \
    --disable-libvtv \
    --disable-libsanitizer \
    --disable-libstdc++-v3 \
    --disable-bootstrap \
    --without-headers \
    --with-gmp="$prefix" \
    --with-mpfr="$prefix" \
    --with-mpc="$prefix" \
    --enable-default-pie \
    --enable-default-ssp
make -j"$jobs"
make install

# --- verification -----------------------------------------------------------
probe="$prefix/bin/$tgt-gcc"
if [[ ! -x "$probe" ]]; then
    printf 'FAIL: %s missing\n' "$probe" >&2
    exit 1
fi
ver=$("$probe" --version | head -1)
printf 'cross gcc: %s\n' "$ver"

# Compile a tiny C file to an object; must succeed without any libc present.
obj="$build_dir/hello-pass1.o"
printf 'int f(void){return 42;}\n' > "$build_dir/hello-pass1.c"
"$probe" -c "$build_dir/hello-pass1.c" -o "$obj"
file "$obj"
if "$probe" -c "$build_dir/hello-pass1.c" -o "$obj" && file "$obj" | grep -q ELF; then
    printf 'PASS: cross gcc pass 1 produces ELF objects.\n'
    exit 0
fi
printf 'FAIL: cross gcc pass 1 object check failed.\n' >&2
exit 1