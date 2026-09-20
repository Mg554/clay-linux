#!/usr/bin/env bash
# Phase 2 closeout: build the minimal core base set NATIVELY inside the bwrap
# chroot with the pass-2 toolchain (decision: minimal base 2026-09-20).
#
# Order matters: util-linux first (libuuid/libblkid providers), then
# e2fsprogs against the system libs; procps-ng, iproute2, vim are
# independent (vim links the narrow ncurses already in /usr).
#
#   util-linux 2.42.3 — mount/login-core, blkid, lsblk (LFS flag set:
#       login/su/chfn stay off — no shadow/PAM in this tree)
#   e2fsprogs 1.47.4  — mkfs/e2fsck (against system uuid/blkid, not bundled)
#   procps-ng 4.0.7   — ps/top/free (kill off: shell builtins cover it)
#   iproute2 7.2.0    — ip/ss (plain Makefile, no configure; needs the
#       bison/flex already native for tc's parser)
#   vim 9.2.1122      — editor (huge, multibyte, no X/GUI)
#
# Prereq: chroot-pass2-native.sh (native toolchain + glibc + ncurses).
# DO NOT refresh the rootfs here (same rule as pass 2: the rootfs is live).
#
# Run from any directory: bash scripts/chroot-base-packages.sh
set -eu
set -o pipefail
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sources="$project_root/sources"
native_dir="$project_root/build/phase2-native"
log="$native_dir/base-packages.log"

jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
binds="--ro-bind $sources /sources --bind $native_dir /build"

clay_run() {
    local out rc=0
    out=$(CLAY_BWRAP_BINDS="$binds" \
        bash "$project_root/scripts/chroot-clay.sh" /bin/sh -c "$1" 2>&1) || rc=$?
    printf '%s\n' "$out"
    return "$rc"
}

echo "== pre-flight: native toolchain =="
out=$(clay_run 'export PATH=/usr/bin:/bin; gcc -dumpmachine; ld --version | head -1')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'x86_64-pc-linux-gnu' \
    || { echo "FAIL: native toolchain missing (run chroot-pass1/2-native.sh first)" >&2; exit 1; }

mkdir -p "$native_dir"
: > "$log"

driver='
set -e
# Full default PATH (bin + sbin): base tools install across both (mke2fs,
# ip live in /usr/sbin); the verification block uses this same PATH.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
export TAR_OPTIONS=--no-same-owner
jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
# Same build policy as pass 2: gnu17 for pre-C23 sources, build-compiler
# flags for generator tools, root-tolerant gnulib configures.
export CFLAGS="-std=gnu17 -O2"
export CC_FOR_BUILD=gcc CFLAGS_FOR_BUILD="-std=gnu17 -O2"
export FORCE_UNSAFE_CONFIGURE=1

unpack() {
    case "$1" in
        *.tar.bz2) rm -rf "${1%.tar.*}" && bzip2 -dc "/sources/$1" | tar -x ;;
        *) rm -rf "${1%.tar.*}" && tar -xf "/sources/$1" ;;
    esac
}

echo "== base: util-linux 2.42.3 =="
cd /build
unpack util-linux-2.42.3.tar.xz
cd util-linux-2.42.3 && mkdir -p build && cd build
# No curses at all: the tree ncurses is narrow-only, but cfdisk needs wide
# symbols (get_wch) — and there is no --disable-cfdisk knob (UL_BUILD_INIT
# reads $enable_cfdisk with no AC_ARG_ENABLE behind it). Starving the
# detector (--without-ncursesw --without-ncurses) skips cfdisk only;
# fdisk/sfdisk (the scriptable tools) do not need curses. Install-time
# chown/setuid/setgid are also off: inside the single-mapped userns only
# uid/gid 0 exist, so any id change fails EINVAL (wall chgrp tty) — and a
# single-user rootfs has no use for them yet anyway.
../configure --prefix=/usr --libdir=/usr/lib64 --disable-nls \
    --disable-chfn-chsh --disable-login --disable-nologin --disable-su \
    --disable-setpriv --disable-runuser --disable-pylibmount \
    --disable-static --without-python --without-systemd \
    --without-systemdsystemunitdir \
    --without-ncursesw --without-ncurses \
    --disable-makeinstall-chown --disable-makeinstall-setuid \
    --disable-makeinstall-tty-setgid > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
mount --version | head -1

echo "== base: e2fsprogs 1.47.4 =="
cd /build
unpack e2fsprogs-1.47.4.tar.xz
cd e2fsprogs-1.47.4 && mkdir -p build && cd build
# system uuid/blkid (just built above), shared libs on.
../configure --prefix=/usr --sysconfdir=/etc --libdir=/usr/lib64 \
    --enable-elf-shlibs --disable-libblkid --disable-libuuid \
    --disable-uuidd --disable-fsck > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
make install-libs >> install.log 2>&1
/sbin/ldconfig
mke2fs -V 2>&1 | head -1

echo "== base: procps-ng 4.0.7 =="
cd /build
unpack procps-ng-4.0.7.tar.xz
cd procps-ng-4.0.7 && mkdir -p build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 --disable-nls \
    --disable-static --disable-kill > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
# LINGUAS=: translated man pages generate via po4a (absent), and install
# expects the generated files. po-man/Makefile declares LINGUAS ?= ... —
# the ?= is the documented override point — so empty it: English mans
# install normally, ungeneratable translations are skipped, not faked.
make install LINGUAS= > install.log 2>&1
ps --version | head -1

echo "== base: iproute2 7.2.0 =="
cd /build
unpack iproute2-7.2.0.tar.xz
cd iproute2-7.2.0
# No configure script: plain Makefile. SBINDIR honors merged-usr.
make -j "$jobs" > make.log 2>&1
make install SBINDIR=/usr/sbin > install.log 2>&1
ip -V

echo "== base: vim 9.2.1122 =="
cd /build
unpack vim-9.2.1122.tar.gz
cd vim-9.2.1122/src
./configure --prefix=/usr --with-features=huge --enable-multibyte \
    --without-x --disable-gui --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
ln -sf vim /usr/bin/vi
vim --version | head -1

/sbin/ldconfig
echo "== base packages built =="
'

echo "== running base-packages driver inside the chroot =="
if ! clay_run "$driver" | tee "$log"; then
    echo "FAIL: base-packages driver failed — see $log" >&2
    exit 1
fi

echo "== verification =="
clay_run '/sbin/ldconfig' >/dev/null
out=$(clay_run 'export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    mount --version | head -1
    mke2fs -V 2>&1 | head -1
    ps --version | head -1
    ip -V
    vim --version | head -1
    vi --version | head -1')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'mount from util-linux' || { echo "FAIL: util-linux" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'mke2fs'                 || { echo "FAIL: e2fsprogs" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'ps from procps-ng'     || { echo "FAIL: procps" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'ip utility'            || { echo "FAIL: iproute2" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'VIM - Vi IMproved'     || { echo "FAIL: vim" >&2; exit 1; }

echo "PASS: base packages native — util-linux, e2fsprogs, procps-ng, iproute2, vim."
