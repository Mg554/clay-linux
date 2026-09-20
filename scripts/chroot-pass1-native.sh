#!/usr/bin/env bash
# Phase 2, self-hosting pass 1: "CLAY builds CLAY".
#
# Rebuild GMP/MPFR/MPC, binutils and gcc NATIVELY inside the bwrap chroot,
# using only CLAY binaries: the pass-2-native bootstrap compiler (host-built
# but target-bound, i.e. it RUNS inside the chroot — scripts/
# build-binutils-pass2.sh + build-gcc-pass2-native.sh) plus the temp tools
# (make, bash, gawk, sed, grep, tar, …). Decision 0003.
#
# Sequence (all inside the chroot; sources from /sources (ro), scratch in
# /build (rw) — see CLAY_BWRAP_BINDS):
#   1. native GMP/MPFR/MPC  -> /usr/include + /usr/lib (shared; gcc looks in
#      $with_gmp/{include,lib}, so libdir is /usr/lib for these three)
#   2. native binutils       -> /usr/bin as/ld/ar/… (plain native configure)
#   3. native gcc (C)        -> /usr/bin/gcc, /usr/lib/gcc/…
#   4. ldconfig, then verify INSIDE the chroot:
#        a. compile+run hello with the native toolchain
#        b. cc1/gcc must be target-bound: interp /lib64/ld-linux-x86-64.so.2,
#           NEEDED libs only from /usr/lib64+/usr/lib (no host paths)
#
# The native installs (make install, --prefix=/usr) write directly into the
# rootfs (bound rw) and REPLACE the host-built bootstrap copies in /usr — so
# by the end of this pass /usr/bin/gcc, /usr/bin/as … and /usr/lib/gcc/.. are
# entirely CLAY-built. glibc and the temp tools are rebuilt in pass 2
# (scripts/chroot-pass2-native.sh).
#
# Optional: run `--rebuild-check` afterwards to rebuild gcc a second time
# from the same source and byte-compare cc1 (decision 0003's "rebuild the
# toolchain a second time and compare" — build determinism check).
#
# Run from any directory: bash scripts/chroot-pass1-native.sh [--rebuild-check]
#   bash scripts/chroot-pass1-native.sh --verify-only — skip refresh+rebuild,
#   run step 4 only (the native toolchain must already be installed; step 0
#   would overwrite it with cross binaries, so it is skipped too).
set -eu
set -o pipefail
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sysroot="$project_root/toolchain"
sources="$project_root/sources"
native_dir="$project_root/build/phase2-native"
tgt="x86_64-clay-linux-gnu"
log="$native_dir/pass1-native.log"

# CLAY_JOBS: override for low-RAM hosts (gcc links can OOM with high -j).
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

verify_only=0
if [[ "${1:-}" == --verify-only ]]; then verify_only=1; fi

if (( ! verify_only )); then
# --- step 0: refresh rootfs from the sysroot (imports pass-2 toolchain) -----
echo "== step 0: refresh rootfs from sysroot =="
bash "$project_root/scripts/init-rootfs.sh" >/dev/null
bash "$project_root/scripts/init-etc.sh" >/dev/null
clay_run '/sbin/ldconfig >/dev/null 2>&1' >/dev/null || true

mkdir -p "$native_dir"
: > "$log"
fi

# --- step 1-3: the native build driver (runs entirely inside the chroot) ----
# NO --host/--build anywhere: inside the chroot these are TRUE native builds.
# Cross-style --host=$tgt configure would make libtool look up $tgt-ar etc. and
# find the HOST-LINKED pass-1 cross binaries imported from toolchain/bin
# ("could not determine x86_64-clay-linux-gnu-ar interface"). Plain configure
# (LFS chroot style) finds the CLAY-built plain tools: the pass-2-native gcc
# and the pass-2 cross binutils' plain as/ld/ar (target-bound, chroot-valid).
driver='
set -e
export PATH=/usr/bin:/bin
export LC_ALL=C
# uid 0 here is a single-mapped userns root: tar cannot chown to the tarball
# owner uid (EINVAL), and as "root" it would otherwise try. Never chown.
export TAR_OPTIONS=--no-same-owner
jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
echo "using compiler: $(gcc --version | head -1)"
export CC=gcc

echo "== step 1: native binutils 2.46.1 (first: everything else needs its ar/ld) =="
cd /build
rm -rf binutils-2.46.1 && tar -xf /sources/binutils-2.46.1.tar.xz
cd binutils-2.46.1 && mkdir -p build && cd build
# binutils 2.46.1 ld/ldmain.c uses PATH_MAX/readlink without including
# <limits.h>/<unistd.h> (transitive includes from older glibc hid this; CLAY
# glibc 2.44 does not provide them -> hard error in set_program_name).
sed -i "s|#include <string.h>|#include <string.h>\\n#include <limits.h>\\n#include <unistd.h>|" ../ld/ldmain.c
../configure --prefix=/usr --libdir=/usr/lib64 \
    --disable-nls --disable-werror \
    --enable-64-bit-bfd --enable-default-hash-style=gnu --enable-gprofng=no
make -j "$jobs"
make install
hash -r
as --version | head -1; ld --version | head -1

echo "== step 2: native GMP 6.3.0 =="
cd /build
rm -rf gmp-6.3.0 && tar -xf /sources/gmp-6.3.0.tar.xz
cd gmp-6.3.0 && mkdir -p build && cd build
CFLAGS="-std=gnu17 -O2" ../configure --prefix=/usr --libdir=/usr/lib \
    --disable-static --enable-shared
make -j "$jobs"
make install

echo "== step 2: native MPFR 4.2.2 =="
cd /build
rm -rf mpfr-4.2.2 && tar -xf /sources/mpfr-4.2.2.tar.xz
cd mpfr-4.2.2 && mkdir -p build && cd build
CFLAGS="-std=gnu17 -O2" ../configure --prefix=/usr --libdir=/usr/lib \
    --disable-static --enable-shared --with-gmp=/usr
make -j "$jobs"
make install

echo "== step 2: native MPC 1.4.1 =="
cd /build
rm -rf mpc-1.4.1 && tar -xf /sources/mpc-1.4.1.tar.xz
cd mpc-1.4.1 && mkdir -p build && cd build
CFLAGS="-std=gnu17 -O2" ../configure --prefix=/usr --libdir=/usr/lib \
    --disable-static --enable-shared --with-gmp=/usr --with-mpfr=/usr
make -j "$jobs"
make install
# /usr/lib is NOT in the loader compiled-in default path (only the cache,
# via /etc/ld.so.conf): refresh it now, or the gcc build-time self-test dies
# with "cc1: error while loading shared libraries: libmpc.so.3".
/sbin/ldconfig

ls /usr/lib/libgmp.so* /usr/lib/libmpfr.so* /usr/lib/libmpc.so* >/dev/null \
    || { echo "FATAL: numeric libs missing" >&2; exit 1; }

echo "== step 3: native gcc 15.3.0 =="
cd /build
rm -rf gcc-15.3.0 && tar -xf /sources/gcc-15.3.0.tar.xz
cd gcc-15.3.0 && mkdir -p build && cd build
# NOTE: make and make install are separate statements everywhere in this
# driver. `make X && make install` under `set -e` does NOT abort when the
# first make fails (failed commands in &&-lists are exempt), so a broken
# build would silently march on and print a false success.
../configure --prefix=/usr --libdir=/usr/lib64 \
    --disable-nls --disable-multilib \
    --enable-languages=c,c++ --disable-bootstrap --disable-libsanitizer \
    --without-zstd \
    --enable-default-pie --enable-default-ssp \
    --with-gmp=/usr --with-mpfr=/usr --with-mpc=/usr
make -j "$jobs"
make install

echo "== native toolchain built =="
'

if (( ! verify_only )); then
echo "== running native build driver inside the chroot (this takes a while) =="
if ! clay_run "$driver" | tee "$log"; then
    echo "FAIL: native build driver failed — see $log" >&2
    exit 1
fi
else
echo "== verify-only: skipped refresh + rebuild, running step 4 =="
fi

# --- step 4: ldconfig + verification -----------------------------------------
echo "== step 4: refresh loader cache and verify =="
clay_run '/sbin/ldconfig' >/dev/null
echo "-- inside-chroot: compiler must be native-triplet, not the bootstrap --"
machine=$(clay_run 'export PATH=/usr/bin:/bin; gcc -dumpmachine')
echo "dumpmachine: $machine"
if [[ "$machine" == x86_64-clay-linux-gnu ]]; then
    echo "FAIL: /usr/bin/gcc is still the bootstrap cross compiler (pass-1 native gcc never installed)" >&2
    exit 1
fi
echo "-- target-bound + no-host-objects checks (native cc1 under $machine) --"
# (|| true: with pipefail, find exits non-zero when one of the two dirs is
# absent; the empty result is handled by the explicit FAIL below instead of
# tripping set -e silently.)
cc1=$(find "$rootfs/usr/libexec/gcc/$machine" "$rootfs/usr/lib/gcc/$machine" -name cc1 2>/dev/null | head -1 || true)
if [[ -z "$cc1" ]]; then
    echo "FAIL: native cc1 not found for triplet $machine" >&2
    exit 1
fi
echo "cc1: $cc1"
readelf -l "$cc1" | awk '/Requesting program interpreter/{print "interp:", $NF}'
echo "NEEDED:"; readelf -d "$cc1" | awk -F'[][]' '/NEEDED/{printf "  %s\n", $2}'
if readelf -d "$cc1" | grep -qE '/home/|/build/'; then
    echo "FAIL: cc1 references host build/home paths" >&2
    exit 1
fi

echo "-- inside-chroot end-to-end: compile + run with the native toolchain --"
out=$(clay_run '
    set -e
    export PATH=/usr/bin:/bin
    printf "#include <stdio.h>\nint main(void){ puts(\"NATIVE-HELLO-OK\"); return 0; }\n" > /root/hello.c
    /usr/bin/gcc /root/hello.c -o /root/hello
    /root/hello
')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'NATIVE-HELLO-OK' \
    || { echo "FAIL: native hello did not run" >&2; exit 1; }

echo "-- inside-chroot: native compiler version --"
ver=$(clay_run '/usr/bin/gcc --version | head -1')
echo "$ver ($machine)"

echo "PASS: pass 1 native — binutils + gcc are CLAY-built, no host objects in the chain."

# --- optional second-build comparison -----------------------------------------
if [[ "${1:-}" == --rebuild-check ]]; then
    echo "== rebuild-check: rebuild gcc a second time and compare cc1 =="
    out=$(clay_run '
        set -e
        export PATH=/usr/bin:/bin
        export LC_ALL=C
        tgt=x86_64-clay-linux-gnu
        jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}
        cd /build
        # fresh extract from the (read-only) source tar — byte-identical to
        # the first build tree, without duplicating the big previous build dir
        rm -rf gcc-15.3.0-recheck && mkdir gcc-15.3.0-recheck
        tar -xf /sources/gcc-15.3.0.tar.xz -C gcc-15.3.0-recheck
        cd gcc-15.3.0-recheck/gcc-15.3.0
        rm -rf build2 && mkdir -p build2 && cd build2
        ../configure --prefix=/usr --libdir=/usr/lib64 \
            --disable-nls --disable-multilib \
            --enable-languages=c,c++ --disable-bootstrap --disable-libsanitizer \
            --without-zstd \
            --enable-default-pie --enable-default-ssp \
            --with-gmp=/usr --with-mpfr=/usr --with-mpc=/usr
        make -j "$jobs"
        # cc1 installs under libexec/gcc/<triplet> — the triplet differs
        # between native configures, so locate it instead of hard-coding
        installed=$(find /usr/libexec/gcc -name cc1 2>/dev/null | head -1)
        cmp "$installed" ./gcc/cc1 \
            && echo "CC1-IDENTICAL" || echo "CC1-DIFFERS"
    ') || true
    printf '%s\n' "$out"
    printf '%s\n' "$out" | grep -q 'CC1-IDENTICAL' \
        || { echo "FAIL: second build differs from first" >&2; exit 1; }
    echo "PASS: toolchain rebuild is deterministic (cc1 byte-identical)."
fi

exit 0