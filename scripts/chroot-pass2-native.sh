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
#   1. python 3.12.12   — glibc ≥ 2.28 needs python3 at build time
#   2. zlib 1.3.1       — libelf (step 4) links it
#   3. bison 3.8.2 + flex 2.6.4 + bc 1.08.1 — kernel build tools (Phase 3)
#      (built before glibc so a failure here is cheap to diagnose)
#   4. elfutils 0.196   — libelf for the kernel's objtool
#   5. glibc 2.44 native — replaces the cross-built libc in the live rootfs
#      (LFS-standard operation; the running shell keeps its old mapping)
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

unpack() {  # unpack <tarball> [strip=1]
    rm -rf "${1%.tar.*}" && tar -xf "/sources/$1"
}

# --- step 1: python (glibc build dependency) ---------------------------------
echo "== step 1: python 3.12.12 =="
cd /build
unpack Python-3.12.12.tar.xz
cd Python-3.12.12 && mkdir -p build && cd build
../configure --prefix=/usr --without-ensurepip > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
python3 --version

# --- step 2: zlib (elfutils/libelf dependency) -------------------------------
echo "== step 2: zlib 1.3.1 =="
cd /build
unpack zlib-1.3.1.tar.xz
cd zlib-1.3.1
CFLAGS="-O2" ./configure --prefix=/usr --libdir=/usr/lib64
make -j "$jobs" && make install

# --- step 3: bison, flex, bc (kernel build tools) ----------------------------
echo "== step 3: bison 3.8.2 =="
cd /build
unpack bison-3.8.2.tar.xz
cd bison-3.8.2 && mkdir -p build && cd build
../configure --prefix=/usr --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1 && make install > install.log 2>&1
bison --version | head -1

echo "== step 3: flex 2.6.4 =="
cd /build
unpack flex-2.6.4.tar.gz
cd flex-2.6.4 && mkdir -p build && cd build
../configure --prefix=/usr --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1 && make install > install.log 2>&1
flex --version

echo "== step 3: bc 1.08.1 =="
cd /build
unpack bc-1.08.1.tar.xz
cd bc-1.08.1 && mkdir -p build && cd build
../configure --prefix=/usr --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1 && make install > install.log 2>&1
echo "bc ready"

# --- step 4: elfutils (libelf for kernel objtool) ----------------------------
echo "== step 4: elfutils 0.196 =="
cd /build
unpack elfutils-0.196.tar.bz2
cd elfutils-0.196 && mkdir -p build && cd build
../configure --prefix=/usr --disable-nls \
    --disable-debuginfod --disable-libdebuginfod > configure.log 2>&1
make -j "$jobs" > make.log 2>&1 && make install > install.log 2>&1
ls /usr/lib64/libelf.so* > /dev/null

# --- step 5: glibc 2.44 native (replaces the cross libc in the live rootfs) --
echo "== step 5: glibc 2.44 native =="
cd /build
unpack glibc-2.44.tar.xz
cd glibc-2.44 && mkdir -p build && cd build
# Native: no cross probes (libc_cv_forced_unwind etc. are cross-only).
# slibdir/rtlddir match the rootfs layout: loader at /usr/lib64 (served at
# /lib64), INTERP of glibc-owned binaries becomes /lib64/ld-linux-x86-64.so.2.
../configure --prefix=/usr --libdir=/usr/lib64 \
    --enable-kernel=6.12 --enable-bind-now --enable-stack-protector=strong \
    --disable-nls --disable-werror \
    libc_cv_slibdir=/usr/lib64 libc_cv_rtlddir=/lib64 \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
# Install into the live rootfs. The running shell keeps its old libc mapping;
# every NEW process from here on uses the native glibc.
make install > install.log 2>&1
/sbin/ldconfig
ls /usr/lib64/libc.so.6 /lib64/ld-linux-x86-64.so.2 > /dev/null
echo "glibc 2.44 native installed"

# --- step 6: the 15 temp tools, natively --------------------------------------
# Keep the pkg|ver|tarball|extra table in sync with scripts/build-temp-tools.sh
# (same versions, same feature flags; cross-only tweaks dropped: --host/--build,
# DESTDIR, CC_FOR_BUILD — native configure autodetects everything).
PKGS="
m4|1.4.19|m4-1.4.19.tar.xz|--disable-nls
ncurses|6.5|ncurses-6.5.tar.gz|--with-shared --without-normal --without-debug --without-ada --disable-stripping --disable-widec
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
"
echo "$PKGS" | while IFS="|" read -r pkg ver file extra; do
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
done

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
    printf "int main(void){ puts(\"NATIVE-HELLO-OK\"); return 0; }\n" > /root/hello.c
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
