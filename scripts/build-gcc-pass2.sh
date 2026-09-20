#!/usr/bin/env bash
# Build gcc pass 2: the final CLAY cross compiler.
#
# Unlike pass 1 (a throwaway bootstrap), this gcc produces fully-linked
# executables against CLAY's glibc. It runs ON the host and targets
# x86_64-clay-linux-gnu, using $PREFIX as its sysroot:
#   headers  : $PREFIX/usr/include      (glibc + kernel UAPI)
#   libraries: $PREFIX/usr/lib64       (libc.so.6, libm, crt*.o …)
#   dynamic  : $PREFIX/lib/ld-linux-x86-64.so.2
#
# Requires: glibc installed (scripts/build-glibc.sh), pass-1 binutils,
# static GMP/MPFR/MPC (scripts/build-gmp-mpfr-mpc.sh).
#
# Languages: c,c++ (the pass-2-native compiler build invokes its driver for
# C++ self-tests; a C-only driver rejects "-xc++").
# --without-zstd: gcc's zstd probe uses the build machine's g++ and can leak a
# host libzstd dependency into the compiler binaries (see toolchain-notes).
#
# Verification runs a real hello-world: the binary is linked with the
# --dynamic-linker pointing at CLAY's own loader, and executed on this host
# (the host is x86-64, and the binary runs against our libc via
# LD_LIBRARY_PATH), which proves the whole toolchain end to end.
#
# Run from any directory: bash scripts/build-gcc-pass2.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/gcc-pass2"
prefix="$project_root/toolchain"
tgt="x86_64-clay-linux-gnu"
src="$sources/gcc-15.3.0.tar.xz"

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

# --- pre-flight checks ------------------------------------------------------
for f in \
    "$src" \
    "$prefix/bin/$tgt-as" \
    "$prefix/usr/include/stdio.h" \
    "$prefix/usr/lib64/libc.so" \
    "$prefix/usr/lib64/crt1.o" \
    "$prefix/lib/ld-linux-x86-64.so.2"
do
    if [[ ! -e "$f" ]]; then
        printf 'ERROR: missing prerequisite %s\n' "$f" >&2
        exit 1
    fi
done

export PATH="$prefix/bin:$PATH"

if [[ ! -d "$build_dir/gcc-15.3.0" ]]; then
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    tar -xf "$src" -C "$build_dir"
fi

cd "$build_dir"/gcc-15.3.0
mkdir -p build && cd build

# The in-tree xgcc links libgcc_s.so (and later the installed gcc links
# executables) via -B$PREFIX/$tgt/lib — seed that dir with the target's crt
# objects from glibc so crt1.o/crti.o/crtn.o are found during the build.
# Scrt1.o is required too: gcc is configured --enable-default-pie, so every
# executable link is a PIE link and needs the PIE startup object.
mkdir -p "$prefix/$tgt/lib"
for f in crt1.o crti.o crtn.o Scrt1.o; do
    # -r (relative): absolute links would rot on the next project move —
    # this exact failure broke the tree once (old /home/clay prefix).
    ln -sfnr "$prefix/usr/lib64/$f" "$prefix/$tgt/lib/$f"
done

# --- configure ---------------------------------------------------------------
# A canonical cross compiler: runs on the host, emits binaries for $tgt.
# --with-sysroot=$PREFIX makes the compiler look up target headers/libs via
#   the CLAY sysroot (usr/include, usr/lib64, lib/…) instead of the host's.
# GMP/MPFR/MPC are the static libs we built earlier.
../configure \
    --target="$tgt" \
    --prefix="$prefix" \
    --with-sysroot="$prefix" \
    --disable-nls \
    --disable-multilib \
    --enable-languages=c,c++ \
    --without-zstd \
    --enable-default-pie \
    --enable-default-ssp \
    --with-gmp="$prefix" \
    --with-mpfr="$prefix" \
    --with-mpc="$prefix"

make -j"$jobs"
make install

# --- verification -----------------------------------------------------------
probe="$prefix/bin/$tgt-gcc"
if [[ ! -x "$probe" ]]; then
    printf 'FAIL: %s missing\n' "$probe" >&2
    exit 1
fi
printf 'cross gcc: %s\n' "$("$probe" --version | head -1)"

# hello-world: compile + link against CLAY glibc.
hdir="$build_dir/hello"
mkdir -p "$hdir"
cat > "$hdir/hello.c" <<'EOF'
#include <stdio.h>
int main(void) {
    puts("Hello, I am CLAY!");
    return 0;
}
EOF

# 1) Default link (PIE, dynamic) — proves the full sysroot linker path works.
"$probe" "$hdir/hello.c" -o "$hdir/hello"
file "$hdir/hello" || true

# 2) Re-link with CLAY's own dynamic linker, then RUN it on this host.
"$probe" "$hdir/hello.c" -o "$hdir/hello-clay" \
    -Wl,--dynamic-linker="$prefix/lib/ld-linux-x86-64.so.2"
out=$(LD_LIBRARY_PATH="$prefix/usr/lib64:$prefix/lib" "$hdir/hello-clay" 2>&1)
printf 'hello output: %s\n' "$out"

if [[ "$out" == *"Hello, I am CLAY!"* ]]; then
    printf 'PASS: full toolchain verified — cross-compiled hello runs against CLAY glibc.\n'
    exit 0
fi
printf 'FAIL: hello-world run did not print the expected string.\n' >&2
exit 1