#!/usr/bin/env bash
# Phase 4: rebuild the runtime set natively with DESTDIR staging and pack
# each stage into a .clay package (decision 0004).
#
# Usage: bash scripts/chroot-pkg-all.sh [pkg ...]   # empty = all packages
# Pilot example: bash scripts/chroot-pkg-all.sh gzip
#
# Flow per package (all inside the chroot; sources ro, scratch rw):
#   1. fresh extract + native build with the SAME flags as the live builds
#      (pass-1/native, pass-2, base-packages drivers — no flag drift)
#   2. make install into /build/pkg-stage/<name> (DESTDIR, live tree untouched)
#   3. append "realname|ver|deps" to /build/pkg-stage/built.list
# Then, on the HOST: scripts/mkpkg.sh packs each stage listed there, and
# scripts/pkg-closure.sh verifies every depends is satisfied by the set.
# Manifest names are canonical (util-linux, procps-ng); the versions.md row
# names (utillinux, procps — parser allows [a-z0-9]+ only) are mapped here.
#
# Prereq: pass-2 + base packages live (native toolchain, ncurses, .pc files).
set -eu
set -o pipefail
export LC_ALL=C
project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sources="$project_root/sources"
native_dir="$project_root/build/phase2-native"
pkg_dir="$project_root/packages"
log="$native_dir/pkg-all.log"

jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
binds="--ro-bind $sources /sources --bind $native_dir /build --ro-bind $project_root/src /src --ro-bind $pkg_dir /packages"
# Package filter. Positional args take precedence, but fall back to $CLAY_PKGS so
# that both of these select a subset and behave identically:
#     bash scripts/chroot-pkg-all.sh mesa
#     CLAY_PKGS=mesa bash scripts/chroot-pkg-all.sh
# Empty (the default) means "build every package".
if [ "$#" -gt 0 ]; then
    export CLAY_PKGS="$*"
else
    export CLAY_PKGS="${CLAY_PKGS:-}"
fi

clay_run() {
    # Run a shell command inside the CLAY chroot. bash -c is used (not /bin/sh)
    # so driver functions (want/auto) and bashisms behave identically to the
    # driver file below.
    local out rc=0
    out=$(CLAY_BWRAP_BINDS="$binds" \
        bash "$project_root/scripts/chroot-clay.sh" /usr/bin/bash -c "$1" 2>&1) || rc=$?
    printf '%s\n' "$out"
    return "$rc"
}

echo "== pre-flight: native toolchain =="
out=$(clay_run 'export PATH=/usr/bin:/bin; gcc -dumpmachine')
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -q 'x86_64-pc-linux-gnu' \
    || { echo "FAIL: native toolchain missing" >&2; exit 1; }

mkdir -p "$native_dir" "$pkg_dir"
: > "$log"
rm -rf "$native_dir/pkg-stage"
mkdir -p "$native_dir/pkg-stage"

# Write the driver script directly to a file in the chroot (via /build bind mount)
# Using a heredoc avoids all quoting/escaping issues with the driver string variable.
cat > "$native_dir/driver.sh" <<'DRIVER_EOF'
set -e
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
export TAR_OPTIONS=--no-same-owner
jobs=${CLAY_JOBS:-$(getconf _NPROCESSORS_ONLN)}; jobs=${jobs:-1}
# Hardened compiler flags (Phase 11):
#  -std=gnu17/gnu++17   C17 / C++17 standard (C++ option must be a C++
#                        standard — a C-only -std=gnu17 in CXXFLAGS breaks
#                        every -Werror C++ build, e.g. gcc's libitm)
#  -O2                Optimization
#  -fstack-protector-strong  Stack smashing protection (all functions with arrays)
#  -fstack-clash-protection  Stack clash protection (large stack allocations)
#  -fcf-protection=full      CET: IBT + SHSTK (Indirect Branch Tracking + Shadow Stacks)
#  -D_FORTIFY_SOURCE=3       Glibc 2.34+ enhanced buffer overflow checks
#  -fPIC               Position Independent Code — required by every .so
#                      (shared libs); also fine for executables
export CFLAGS="-std=gnu17 -O2 -fstack-protector-strong -fstack-clash-protection -fcf-protection=full -D_FORTIFY_SOURCE=3 -fPIC"
export CXXFLAGS="-std=gnu++17 -O2 -fstack-protector-strong -fstack-clash-protection -fcf-protection=full -D_FORTIFY_SOURCE=3 -fPIC"
# Linker hardening:
#  -Wl,-z,relro        Partial RELRO (GOT read-only after relocation)
#  -Wl,-z,now          BIND_NOW (Full RELRO: resolve all symbols at load)
#  -Wl,-z,noexecstack  No executable stack
# NO -pie / -fPIE here on purpose:
#  * -pie in LDFLAGS breaks every -shared link (ld pulls in Scrt1.o and
#    demands main) — glibc/perl/python/zlib/libxcrypt/elfutils all build .so
#  * PIE still holds: gcc 15.3.0 is configured --enable-default-pie, so every
#    executable link is PIE by default (verified with readelf inside the chroot)
export LDFLAGS="-Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack"
export CC_FOR_BUILD=gcc CFLAGS_FOR_BUILD="-std=gnu17 -O2"
export FORCE_UNSAFE_CONFIGURE=1
STAGE=/build/pkg-stage
BUILT=$STAGE/built.list
: > "$BUILT"

want() {
    case " ${CLAY_PKGS:-} " in
        "  ") return 0 ;;
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

unpack() {
    case "$1" in
        *.tar.bz2) rm -rf "${1%.tar.*}" && bzip2 -dc "/sources/$1" | tar --no-same-owner -x ;;
        *) rm -rf "${1%.tar.*}" && tar --no-same-owner -xf "/sources/$1" ;;
    esac
}

# auto <name> <ver> <tarball> <deps> <extra configure args...>
# Out-of-tree autotools with our standard prefix/libdir.
auto() {
    local name=$1 ver=$2 tarball=$3 deps=$4; shift 4
    want "$name" || return 0
    echo "== pkg: $name $ver =="
    local stage=$STAGE/$name
    rm -rf "$stage"
    cd /build
    unpack "$tarball"
    cd "${tarball%.tar.*}" && mkdir -p build && cd build
    ../configure --prefix=/usr --libdir=/usr/lib64 $* \
        > configure.log 2>&1
    make -j "$jobs" > make.log 2>&1
    make install DESTDIR="$stage" > install.log 2>&1
    printf "%s|%s|%s\n" "$name" "$ver" "$deps" >> "$BUILT"
}

# meson_ <name> <ver> <tarball> <deps> <srcdir> <meson args...>
# Meson out-of-tree build: setup, ninja, DESTDIR install to stage, THEN live
# install into the rootfs so chained builds in the same run can use headers/.pc.
meson_() {
    local name=$1 ver=$2 tarball=$3 deps=$4 srcdir=$5; shift 5
    want "$name" || return 0
    echo "== pkg: $name $ver =="
    local stage=$STAGE/$name
    rm -rf "$stage"
    cd /build
    unpack "$tarball"
    cd "$srcdir" && rm -rf build
    # Optional source patch, applied after unpack and before configure.  Set the
    # meson_patch global before calling meson_ (e.g. meson_patch=/sources/foo.patch).
    local patch_file=${meson_patch:-}
    meson_patch=
    if [ -n "$patch_file" ]; then
        patch -p1 < "$patch_file" > patch.log 2>&1 || {
            echo "FAIL: patch $patch_file did not apply cleanly" >&2
            cat patch.log >&2
            return 1
        }
    fi
    meson setup build --prefix=/usr --libdir=/usr/lib64 $* > configure.log 2>&1
    ninja -C build -j "$jobs" > make.log 2>&1
    DESTDIR="$stage" ninja -C build install > install.log 2>&1
    # Live install so later packages in this run can find headers, .pc files, libs
    cp -a "$stage/." /
    ldconfig 2>/dev/null || true
    printf "%s|%s|%s\n" "$name" "$ver" "$deps" >> "$BUILT"
}

# --- toolchain (native pass-1 flags) ---------------------------------------
# The hardened flags exported above apply to the RUNTIME packages below.
# binutils/gcc are built with the plain native flags, matching the pass-1
# native toolchain that produced them:
#  * GCC builds its host tools (gcov, cc1, ...) as -fno-PIE objects — forcing
#    -pie/-fPIE on them breaks relocations.
#  * GCC's target libs (libitm, ...) compile C++ with -Werror, so CFLAGS must
#    not leak a C-only option like -std=gnu17 into CXXFLAGS.
#  * LDFLAGS must stay empty: a -pie/-Wl,-z,now link of a .so would fail.
# The gcc package itself is configured --enable-default-pie
# --enable-default-ssp, so the binaries it PRODUCES are hardened by default.
save_cflags=$CFLAGS; save_cxxflags=$CXXFLAGS; save_ldflags=$LDFLAGS
export CFLAGS="-std=gnu17 -O2"
unset CXXFLAGS LDFLAGS
if want binutils; then
echo "== pkg: binutils 2.46.1 =="
cd /build
unpack binutils-2.46.1.tar.xz
cd binutils-2.46.1 && mkdir -p build && cd build
sed -i "s|#include <string.h>|#include <string.h>\\\\n#include <limits.h>\\\\n#include <unistd.h>|" ../ld/ldmain.c
../configure --prefix=/usr --libdir=/usr/lib64 \
    --disable-nls --disable-werror \
    --enable-64-bit-bfd --enable-default-hash-style=gnu --enable-gprofng=no \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/binutils" > install.log 2>&1
printf "binutils|2.46.1|glibc\n" >> "$BUILT"
fi

if want gcc; then
echo "== pkg: gcc 15.3.0 =="
cd /build
unpack gcc-15.3.0.tar.xz
cd gcc-15.3.0 && mkdir -p build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 \
    --disable-nls --disable-multilib \
    --enable-languages=c,c++ --disable-bootstrap --disable-libsanitizer \
    --without-zstd \
    --enable-default-pie --enable-default-ssp \
    --with-gmp=/usr --with-mpfr=/usr --with-mpc=/usr \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/gcc" > install.log 2>&1
/sbin/ldconfig
printf "gcc|15.3.0|glibc\n" >> "$BUILT"
fi
# restore the hardened flags for the runtime packages below
export CFLAGS="$save_cflags" CXXFLAGS="$save_cxxflags" LDFLAGS="$save_ldflags"

if want glibc; then
echo "== pkg: glibc 2.44 =="
cd /build
unpack glibc-2.44.tar.xz
cd glibc-2.44 && mkdir -p build && cd build
# glibc must build with ITS OWN flags: external CFLAGS (esp. -D_FORTIFY_SOURCE
# and -fPIC/-pie on its .so links) break libc's self-hosted build. Hardening
# comes from glibc's configure switches instead: --enable-stack-protector=strong
# (SSP on libc itself) + --enable-bind-now (full RELRO) + CET auto-detect
# (-fcf-protection passes through to the crt/libc objects it compiles).
unset CFLAGS CXXFLAGS LDFLAGS
ac_cv_path_PERL=no ../configure --prefix=/usr --libdir=/usr/lib64 \
    --enable-kernel=6.12 --enable-bind-now --enable-stack-protector=strong \
    --disable-nls --disable-werror \
    libc_cv_slibdir=/usr/lib64 libc_cv_rtlddir=/lib64 \
    > configure.log 2>&1
export CFLAGS="-std=gnu17 -O2"
make -j "$jobs" > make.log 2>&1
make install install_root="$STAGE/glibc" > install.log 2>&1
printf "glibc|2.44|\n" >> "$BUILT"
fi
# restore the hardened flags for the runtime packages below (glibc ran unset)
export CFLAGS="$save_cflags" CXXFLAGS="$save_cxxflags" LDFLAGS="$save_ldflags"

# --- interpreters ------------------------------------------------------------
if want python; then
echo "== pkg: python 3.12.12 =="
cd /build
unpack Python-3.12.12.tar.xz
cd Python-3.12.12 && mkdir -p build && cd build
../configure --prefix=/usr --without-ensurepip > configure.log 2>&1
echo "*disabled*" > Modules/Setup.local
echo "_curses _curses_panel" >> Modules/Setup.local
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/python" > install.log 2>&1
printf "python|3.12.12|glibc,zlib,bzip2,xz\n" >> "$BUILT"
fi

if want perl; then
echo "== pkg: perl 5.44.0 =="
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
make install DESTDIR="$STAGE/perl" > install.log 2>&1
printf "perl|5.44.0|glibc\n" >> "$BUILT"
fi

if want go || want clay-repo-server; then
# go is a build-time dependency of clay-repo-server: stage it in the same
# run even for a partial "chroot-pkg-all.sh clay-repo-server" invocation.
echo "== pkg: go 1.22.5 =="
cd /build
unpack go1.22.5.linux-amd64.tar.gz
# Go binary distribution - just copy to stage
rm -rf "$STAGE/go"
mkdir -p "$STAGE/go/usr/lib"
cp -a go "$STAGE/go/usr/lib/go-1.22"
# Create symlinks in /usr/bin
mkdir -p "$STAGE/go/usr/bin"
ln -sf ../lib/go-1.22/bin/go "$STAGE/go/usr/bin/go"
ln -sf ../lib/go-1.22/bin/gofmt "$STAGE/go/usr/bin/gofmt"
printf "go|1.22.5|glibc\n" >> "$BUILT"
fi

# --- compression / metadata libs (in-tree or special builds) ------------------
if want zlib; then
echo "== pkg: zlib 1.3.1 =="
cd /build
unpack zlib-1.3.1.tar.xz
cd zlib-1.3.1
CFLAGS="-O2" ./configure --prefix=/usr --libdir=/usr/lib64 \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/zlib" > install.log 2>&1
printf "zlib|1.3.1|glibc\n" >> "$BUILT"
fi

if want bzip2; then
echo "== pkg: bzip2 1.0.8 =="
cd /build
unpack bzip2-1.0.8.tar.gz
cd bzip2-1.0.8
make -f Makefile-libbz2_so CC=gcc "CFLAGS=-fpic -fPIC -Wall -O2 -g -D_FILE_OFFSET_BITS=64 -std=gnu17" > make-so.log 2>&1
make clean > /dev/null 2>&1
make CC=gcc "CFLAGS=-std=gnu17 -O2 -D_FILE_OFFSET_BITS=64" > make.log 2>&1
rm -rf "$STAGE/bzip2"
make install PREFIX="$STAGE/bzip2/usr" > install.log 2>&1
mkdir -p "$STAGE/bzip2/usr/lib64"
cp -v libbz2.so.1.0.8 "$STAGE/bzip2/usr/lib64/" > /dev/null
ln -sf libbz2.so.1.0.8 "$STAGE/bzip2/usr/lib64/libbz2.so"
ln -sf libbz2.so.1.0.8 "$STAGE/bzip2/usr/lib64/libbz2.so.1"
printf "bzip2|1.0.8|glibc\n" >> "$BUILT"
fi

if want pkgconf; then
echo "== pkg: pkgconf 2.3.0 =="
cd /build
unpack pkgconf-2.3.0.tar.xz
cd pkgconf-2.3.0 && mkdir -p build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 --disable-static \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/pkgconf" > install.log 2>&1
ln -sf pkgconf "$STAGE/pkgconf/usr/bin/pkg-config"
printf "pkgconf|2.3.0|glibc\n" >> "$BUILT"
fi

if want elfutils; then
echo "== pkg: elfutils 0.196 =="
cd /build
unpack elfutils-0.196.tar.bz2
cd elfutils-0.196 && mkdir -p build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 --disable-nls \
    --disable-debuginfod --disable-libdebuginfod > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/elfutils" > install.log 2>&1
printf "elfutils|0.196|glibc,zlib,bzip2,xz\n" >> "$BUILT"
fi

# --- 15 temp tools (pass-2 step-6 flags) --------------------------------------
auto m4 1.4.19 m4-1.4.19.tar.xz glibc --disable-nls
auto ncurses 6.5 ncurses-6.5.tar.gz glibc --with-shared --without-normal --without-debug --without-ada --disable-stripping --disable-widec --enable-pc-files
auto bash 5.3 bash-5.3.tar.gz glibc,ncurses --disable-nls --without-bash-malloc
auto coreutils 9.7 coreutils-9.7.tar.xz glibc --enable-install-program=hostname
auto diffutils 3.11 diffutils-3.11.tar.xz glibc
auto file 5.46 file-5.46.tar.gz glibc,zlib
auto findutils 4.10.0 findutils-4.10.0.tar.xz glibc --localstatedir=/var/lib/locate
auto gawk 5.3.2 gawk-5.3.2.tar.xz glibc --without-mpfr
auto grep 3.12 grep-3.12.tar.xz glibc
auto gzip 1.14 gzip-1.14.tar.xz glibc
auto make 4.4.1 make-4.4.1.tar.gz glibc --without-guile
auto patch 2.7.6 patch-2.7.6.tar.xz glibc
auto sed 4.9 sed-4.9.tar.xz glibc
auto tar 1.35 tar-1.35.tar.xz glibc
auto xz 5.6.4 xz-5.6.4.tar.xz glibc --disable-static

if want bash; then echo "== pkg: bash sh link =="; ln -sf bash "$STAGE/bash/usr/bin/sh"; fi

# --- base set (base-packages flags) -------------------------------------------
auto util-linux 2.42.3 util-linux-2.42.3.tar.xz glibc --disable-nls --disable-chfn-chsh --disable-login --disable-nologin --disable-su --disable-setpriv --disable-runuser --disable-pylibmount --disable-static --without-python --without-systemd --without-systemdsystemunitdir --without-ncursesw --without-ncurses --disable-makeinstall-chown --disable-makeinstall-setuid --disable-makeinstall-tty-setgid
auto e2fsprogs 1.47.4 e2fsprogs-1.47.4.tar.xz glibc,util-linux --sysconfdir=/etc --enable-elf-shlibs --disable-libblkid --disable-libuuid --disable-uuidd --disable-fsck

if want procps-ng; then
echo "== pkg: procps-ng 4.0.7 =="
cd /build
unpack procps-ng-4.0.7.tar.xz
cd procps-ng-4.0.7 && mkdir -p build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 --disable-nls \
    --disable-static --disable-kill > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
# LINGUAS=: translated mans need absent po4a (live-build lesson preserved).
make install LINGUAS= DESTDIR="$STAGE/procps-ng" > install.log 2>&1
printf "procps-ng|4.0.7|glibc,ncurses\n" >> "$BUILT"
fi

if want vim; then
echo "== pkg: vim 9.2.1122 =="
cd /build
unpack vim-9.2.1122.tar.gz
cd vim-9.2.1122/src
./configure --prefix=/usr --with-features=huge --enable-multibyte \
    --without-x --disable-gui --disable-nls > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
rm -rf "$STAGE/vim"
make install DESTDIR="$STAGE/vim" > install.log 2>&1
ln -sf vim "$STAGE/vim/usr/bin/vi"
printf "vim|9.2.1122|glibc,ncurses\n" >> "$BUILT"
fi
if want nano; then
echo "== pkg: nano 9.2 =="
cd /build
unpack nano-9.2.tar.xz
cd nano-9.2
# --disable-utf8/--disable-nls match the narrow-only CLAY ncurses; libmagic
# would pull a libbz2.so.1.0 soname that the bzip2 package does not ship.
./configure --prefix=/usr --disable-utf8 --disable-nls --disable-libmagic > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
rm -rf "$STAGE/nano"
make install DESTDIR="$STAGE/nano" > install.log 2>&1
printf "nano|9.2|glibc,ncurses\n" >> "$BUILT"
fi

if want mandoc; then
echo "== pkg: mandoc 1.14.6 =="
cd /build
unpack mandoc-1.14.6.tar.gz
cd mandoc-1.14.6
sed -i 's/^CC=cc$/CC=gcc/' configure
./configure > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
rm -rf "$STAGE/mandoc"
make install DESTDIR="$STAGE/mandoc" PREFIX=/usr BINDIR=/usr/bin SBINDIR=/usr/sbin MANDIR=/usr/share/man > install.log 2>&1
printf "mandoc|1.14.6|glibc\n" >> "$BUILT"
fi

if want manpages; then
echo "== pkg: manpages 6.19 =="
cd /build
unpack man-pages-6.19.tar.xz
cd man-pages-6.19
rm -rf "$STAGE/manpages"
mkdir -p "$STAGE/manpages/usr/share/man"
# top-level man0..man9 are symlinks into man/ — dereference, skip the aggregate dir
for md in man*; do
    [ "$md" = man ] && continue
    [ -d "$md" ] && cp -aL "$md" "$STAGE/manpages/usr/share/man/"
done > copy.log 2>&1
# NOTE: mandoc.db is NOT built here — per-package dbs would bake build-time
# paths; mkunion.sh indexes the final union tree once (see its makewhatis step).
printf "manpages|6.19|\n" >> "$BUILT"
fi

if want iproute2; then
echo "== pkg: iproute2 7.2.0 =="
cd /build
unpack iproute2-7.2.0.tar.xz
cd iproute2-7.2.0
make -j "$jobs" > make.log 2>&1
rm -rf "$STAGE/iproute2"
make install SBINDIR=/usr/sbin DESTDIR="$STAGE/iproute2" > install.log 2>&1
printf "iproute2|7.2.0|glibc\n" >> "$BUILT"
fi

if want kernel; then
echo "== pkg: kernel 6.12.110 =="
# This block only PACKAGES an already-built bzImage; it does not build the
# kernel.  bzImage is produced by scripts/chroot-build-kernel.sh, which must
# have been run first.  Fail loudly with that instruction rather than letting
# a bare `cp: cannot stat` abort the run with no explanation.
if [ ! -f /build/bzImage ]; then
    echo "FATAL: /build/bzImage is missing." >&2
    echo "       The kernel is built by a separate script, not by this driver." >&2
    echo "       Run:  CLAY_JOBS=\$jobs bash scripts/chroot-build-kernel.sh" >&2
    exit 1
fi
rm -rf "$STAGE/kernel"
mkdir -p "$STAGE/kernel/boot"
cp -f /build/bzImage "$STAGE/kernel/boot/vmlinuz-6.12.110"
printf "kernel|6.12.110|\n" >> "$BUILT"
fi

if want busybox; then
echo "== pkg: busybox 1.38.0 =="
cd /build
unpack busybox-1.38.0.tar.bz2
cd busybox-1.38.0
make defconfig > configure.log 2>&1
sed -i "s/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/" .config
sed -i "s/^CONFIG_TC=y/# CONFIG_TC is not set/" .config
yes "" | make oldconfig > /dev/null 2>&1
make -j "$jobs" > make.log 2>&1
rm -rf "$STAGE/busybox"
mkdir -p "$STAGE/busybox/bin"
cp -f busybox "$STAGE/busybox/bin/"
( cd "$STAGE/busybox" && ./bin/busybox --install -s ./bin )
# --install points every link at /proc/self/exe (the absolute stage path) —
# useless once packed. All links sit beside the binary: repoint to busybox.
( cd "$STAGE/busybox/bin" && for l in *; do
    [ -L "$l" ] || continue
    ln -sfn busybox "$l"
done )
[ -e "$STAGE/busybox/bin/sh" ] \
    || { echo "FATAL: busybox applet farm missing sh" >&2; exit 1; }
printf "busybox|1.38.0|\n" >> "$BUILT"
fi

if want clay-init; then
echo "== pkg: clay-init 1.0 (in-tree source, no tarball) =="
rm -rf "$STAGE/clay-init"
mkdir -p "$STAGE/clay-init/sbin"
# Phase 6 real init: a minimal C PID 1, statically linked against CLAY
# glibc (zero runtime deps). Source lives in the repo under src/clay-init,
# bound read-only into the chroot as /src. Everything an init daemon must
# do that a shell proto-init cannot: own the console, waitpid-reap orphans,
# respawn the console shell, and power off on SIGTERM.
gcc -static -O2 -Wall \
    -o "$STAGE/clay-init/sbin/init" /src/clay-init/init.c \
    > clay-init-build.log 2>&1 \
    || { echo "FAIL: clay-init compile — see clay-init-build.log" >&2; exit 1; }
file "$STAGE/clay-init/sbin/init" | grep -q "statically linked" \
    || { echo "FAIL: clay-init not statically linked" >&2; exit 1; }
printf "clay-init|1.0|\n" >> "$BUILT"
fi

if want grub; then
echo "== pkg: grub 2.14 (BIOS + UEFI dual-target) =="
# grub must build with ITS OWN flags (like gcc/glibc): its BIOS target
# compiles freestanding i386 (-m32) code where the hardened flags are not
# applicable — -fcf-protection=full is rejected outright by cc1 for -m32,
# and SSP/FORTIFY/PIC don't belong in bootloader modules either. grub's
# configure sets -fno-stack-protector -fno-PIE for its kernel/module code;
# the exported hardened flags appended afterward override those.
save_cflags=$CFLAGS; save_cxxflags=$CXXFLAGS; save_ldflags=$LDFLAGS
unset CFLAGS CXXFLAGS LDFLAGS
cd /build
unpack grub-2.14.tar.xz
cd grub-2.14

# BIOS target (i386-pc)
mkdir -p build-bios && cd build-bios
../configure --prefix=/usr --with-platform=pc \
    --disable-grub-mkfont --disable-gettext --disable-device-mapper \
    --disable-fuse --disable-werror \
    > configure-bios.log 2>&1
make -j "$jobs" > make-bios.log 2>&1
make install DESTDIR="$STAGE/grub" > install-bios.log 2>&1
cd ..

# UEFI target (x86_64-efi)
mkdir -p build-efi && cd build-efi
../configure --prefix=/usr --with-platform=efi \
    --disable-grub-mkfont --disable-gettext --disable-device-mapper \
    --disable-fuse --disable-werror \
    > configure-efi.log 2>&1
make -j "$jobs" > make-efi.log 2>&1
make install DESTDIR="$STAGE/grub" > install-efi.log 2>&1
cd ..
# restore the hardened flags for the runtime packages below (grub ran unset)
export CFLAGS="$save_cflags" CXXFLAGS="$save_cxxflags" LDFLAGS="$save_ldflags"

# Verify both target module dirs exist
[ -d "$STAGE/grub/usr/lib/grub/i386-pc" ] || { echo "FAIL: grub i386-pc modules missing" >&2; exit 1; }
[ -d "$STAGE/grub/usr/lib/grub/x86_64-efi" ] || { echo "FAIL: grub x86_64-efi modules missing" >&2; exit 1; }
[ -x "$STAGE/grub/usr/sbin/grub-install" ] || { echo "FAIL: grub-install missing" >&2; exit 1; }
[ -x "$STAGE/grub/usr/sbin/grub-mkconfig" ] || { echo "FAIL: grub-mkconfig missing" >&2; exit 1; }

# GRUB depends on freetype (optional, we disabled), but needs device-mapper
# for some modules; we build without. Runtime deps: none (static modules)
printf "grub|2.14|\n" >> "$BUILT"
fi

if want libxcrypt; then
echo "== pkg: libxcrypt 4.5.2 (crypt(3) — glibc no longer ships libcrypt) =="
cd /build
unpack libxcrypt-4.5.2.tar.xz
cd libxcrypt-4.5.2
./configure --prefix=/usr --libdir=/usr/lib64 --disable-static --disable-werror \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/libxcrypt" > install.log 2>&1
[ -e "$STAGE/libxcrypt/usr/lib64/libcrypt.so.1" ] \
    || { echo "FAIL: libxcrypt libcrypt.so.1 missing" >&2; exit 1; }
printf "libxcrypt|4.5.2|glibc\n" >> "$BUILT"
fi

if want shadow; then
echo "== pkg: shadow 4.20.2 (login/su/passwd/useradd — no PAM) =="
cd /build
unpack shadow-4.20.2.tar.xz
cd shadow-4.20.2
# CLAY has no PAM, so --without-libpam makes login/su authenticate directly
# against /etc/shadow (libxcrypt crypt(3)). --disable-nls keeps the build
# gettext-free; --disable-logind because CLAY has no libsystemd.
# --with-libbsd=no: use the bundled OpenBSD readpassphrase() (lib/),
# which is what compiles when libbsd is off - no external libbsd needed.
# libxcrypt was built earlier in this same driver run; use its stage directly
# (installed to $STAGE/libxcrypt) instead of extracting from /packages/.
# This works because both are built in the same chroot invocation.
rm -rf /build/libxcrypt-sysroot
mkdir -p /build/libxcrypt-sysroot
cp -a "$STAGE/libxcrypt/usr" "/build/libxcrypt-sysroot/"
./configure --prefix=/usr --libdir=/usr/lib64 --sysconfdir=/etc \
    --without-libpam --with-libcrypt --disable-nls --disable-logind \
    --with-libbsd=no \
    CPPFLAGS="-I/build/libxcrypt-sysroot/usr/include" \
    LDFLAGS="-L/build/libxcrypt-sysroot/usr/lib64" \
    > configure.log 2>&1
LD_LIBRARY_PATH=/build/libxcrypt-sysroot/usr/lib64 \
    make -j "$jobs" > make.log 2>&1
LD_LIBRARY_PATH=/build/libxcrypt-sysroot/usr/lib64 \
    make install DESTDIR="$STAGE/shadow" > install.log 2>&1
rm -rf /build/libxcrypt-sysroot
# login and su must be setuid root to switch users; the mode (4755) is
# recorded in the .clay manifest and re-applied by mkunion.sh at install.
# (mkpkg.sh keeps %m modes; tar -xpf as an unprivileged user strips setuid,
#  so mkunion re-applies any 4xxx/2xxx mode from the manifest afterwards.)
chmod 4755 "$STAGE/shadow/bin/login" 2>/dev/null || true
chmod 4755 "$STAGE/shadow/bin/su" 2>/dev/null || true
[ -x "$STAGE/shadow/bin/login" ] || { echo "FAIL: shadow login missing" >&2; exit 1; }
[ -x "$STAGE/shadow/bin/su" ] || { echo "FAIL: shadow su missing" >&2; exit 1; }
[ -x "$STAGE/shadow/usr/sbin/useradd" ] || [ -x "$STAGE/shadow/usr/bin/useradd" ] \
    || { echo "FAIL: shadow useradd missing" >&2; exit 1; }
printf "shadow|4.20.2|glibc,libxcrypt\n" >> "$BUILT"
fi

if want clay-pkg; then
echo "== pkg: clay-pkg (on-box package manager) =="
cd /build
# clay-pkg is an in-tree script; copy it to the stage
rm -rf "$STAGE/clay-pkg"
mkdir -p "$STAGE/clay-pkg/usr/bin"
mkdir -p "$STAGE/clay-pkg/etc/clay"
cp /src/clay-pkg/clay-pkg.sh "$STAGE/clay-pkg/usr/bin/clay-pkg"
chmod 755 "$STAGE/clay-pkg/usr/bin/clay-pkg"
# The public signing key will be installed by mkunion.sh from keys/
# (it is a host-side file, not built in the chroot)
printf "clay-pkg|1.0|\n" >> "$BUILT"
fi

if want clay-repo-server; then
echo "== pkg: clay-repo-server (package repository HTTP server) =="
cd /build
# Build Go binary from source. Go itself was staged earlier in THIS driver
# run (go -> $STAGE/go), not installed in the live rootfs — point PATH at
# the staged binary and give go a writable cache dir (bwrap /tmp is tmpfs).
export PATH=$PATH:$STAGE/go/usr/lib/go-1.22/bin
mkdir -p "$STAGE/clay-repo-server/usr/bin"
cd /src/clay-repo-server
GOCACHE=/tmp/go-cache GOPATH=/tmp/go-path CGO_ENABLED=0 \
    go build -o "$STAGE/clay-repo-server/usr/bin/clay-repo-server" .
# Also install systemd service file
mkdir -p "$STAGE/clay-repo-server/usr/lib/systemd/system"
cat > "$STAGE/clay-repo-server/usr/lib/systemd/system/clay-repo-server.service" <<'SVC_EOF'
[Unit]
Description=CLAY Package Repository Server
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/clay-repo-server
Environment=CLAY_REPO_PKGS=/var/lib/clay/repo
Environment=CLAY_REPO_ADDR=:8080
Restart=on-failure
User=clay-repo
Group=clay-repo

[Install]
WantedBy=multi-user.target
SVC_EOF
printf "clay-repo-server|1.0|go\n" >> "$BUILT"
fi

# --- Phase 12: Graphics Foundation (new to CLAY, must live-install) ---------
# Order: toolchain first (meson/ninja), then deps bottom-up. Each package
# stages to $STAGE/name for .clay packing AND live-installs to / (rootfs)
# so subsequent chroot builds can find headers/.pc files/libs.

# meson (pure Python; no compiler) — install as source tree + wrapper
if want meson; then
echo "== pkg: meson 1.12.1 =="
cd /build
unpack meson-1.12.1.tar.gz
cd meson-1.12.1
stage=$STAGE/meson
rm -rf "$stage"
mkdir -p "$stage/usr/lib/meson-1.12.1" "$stage/usr/bin"
cp -a mesonbuild data meson.py "$stage/usr/lib/meson-1.12.1/"
cat > "$stage/usr/bin/meson" <<'EOF'
#!/usr/bin/env python3
import sys, os
sys.path.insert(0, '/usr/lib/meson-1.12.1')
from mesonbuild.mesonmain import main
sys.exit(main())
EOF
chmod +x "$stage/usr/bin/meson"
cp -a "$stage/." /
printf "meson|1.12.1|python\n" >> "$BUILT"
fi

# ninja (bootstrap via python3 configure.py --bootstrap)
if want ninja; then
echo "== pkg: ninja 1.13.2 =="
cd /build
unpack ninja-1.13.2.tar.gz
cd ninja-1.13.2
python3 configure.py --bootstrap > bootstrap.log 2>&1
stage=$STAGE/ninja
rm -rf "$stage"
mkdir -p "$stage/usr/bin"
cp ninja "$stage/usr/bin/ninja"
cp -a "$stage/." /
printf "ninja|1.13.2|python\n" >> "$BUILT"
fi

# libffi (autotools) — needed by wayland
auto libffi 3.8.0 libffi-3.8.0.tar.gz glibc
# Live install so wayland can find libffi.pc. Guarded: when a package filter
# (CLAY_PKGS) excludes libffi, $STAGE/libffi does not exist and must not be copied.
if want libffi; then
cp -a "$STAGE/libffi/." /
ldconfig 2>/dev/null || true
fi

# libudev-zero (meson) — tiny libudev.so shim for libinput (no systemd)
meson_ libudev-zero 1.0.5 libudev-zero-1.0.5.tar.gz glibc libudev-zero-1.0.5

# libevdev (autotools) — needed by libinput
auto libevdev 1.13.7 libevdev-1.13.7.tar.xz glibc
# Live install for libinput (guarded — see libffi note above)
if want libevdev; then
cp -a "$STAGE/libevdev/." /
ldconfig 2>/dev/null || true
fi

# libdrm (meson) — core only, disable per-vendor drivers we don't need
meson_ libdrm 2.4.134 libdrm-2.4.134.tar.xz glibc libdrm-2.4.134 \
    -Dintel=disabled -Dradeon=disabled -Damdgpu=disabled -Dnouveau=disabled \
    -Dvmwgfx=disabled -Domap=disabled -Dfreedreno=disabled -Dtegra=disabled \
    -Detnaviv=disabled -Dexynos=disabled -Dvc4=disabled -Dvalgrind=disabled \
    -Dman-pages=disabled -Dcairo-tests=disabled -Dtests=false

# expat (autotools) — XML parser needed by wayland
auto expat 2.8.5 expat-2.8.5.tar.bz2 glibc
# Live install so wayland can find expat.pc (guarded — see libffi note above)
if want expat; then
cp -a "$STAGE/expat/." /
ldconfig 2>/dev/null || true
fi

# mako (pure Python) — template engine needed by mesa build
if want mako; then
echo "== pkg: mako 1.4.3 =="
cd /build
unpack mako-1.4.3.tar.gz
cd mako-1.4.3
stage=$STAGE/mako
rm -rf "$stage"
mkdir -p "$stage/usr/lib/python3.12/site-packages"
cp -a mako "$stage/usr/lib/python3.12/site-packages/"
cp -a "$stage/." /
printf "mako|1.4.3|python\n" >> "$BUILT"
fi

# packaging (pure Python) — version parsing needed by mesa's mako check
if want packaging; then
echo "== pkg: packaging 26.3 =="
cd /build
unpack packaging-26.3.tar.gz
cd packaging-26.3
stage=$STAGE/packaging
rm -rf "$stage"
mkdir -p "$stage/usr/lib/python3.12/site-packages"
cp -a src/packaging "$stage/usr/lib/python3.12/site-packages/"
cp -a "$stage/." /
printf "packaging|26.3|python\n" >> "$BUILT"
fi

# setuptools (pure Python) — provides distutils needed by mesa's mako check
if want setuptools; then
echo "== pkg: setuptools 84.0.0 =="
cd /build
unpack setuptools-84.0.0.tar.gz
cd setuptools-84.0.0
stage=$STAGE/setuptools
rm -rf "$stage"
mkdir -p "$stage/usr/lib/python3.12/site-packages"
cp -a setuptools "$stage/usr/lib/python3.12/site-packages/"
cp -a "$stage/." /
printf "setuptools|84.0.0|python\n" >> "$BUILT"
fi

# pyyaml (pure Python) — YAML parsing needed by mesa build
if want pyyaml; then
echo "== pkg: pyyaml 6.0.3 =="
cd /build
unpack pyyaml-6.0.3.tar.gz
cd pyyaml-6.0.3
stage=$STAGE/pyyaml
rm -rf "$stage"
mkdir -p "$stage/usr/lib/python3.12/site-packages"
cp -a lib/yaml "$stage/usr/lib/python3.12/site-packages/"
cp -a "$stage/." /
printf "pyyaml|6.0.3|python\n" >> "$BUILT"
fi

# pygments (pure Python) — syntax highlighting for mako (needed by mesa)
if want pygments; then
echo "== pkg: pygments 2.21.0 =="
cd /build
unpack pygments-2.21.0.tar.gz
cd pygments-2.21.0
stage=$STAGE/pygments
rm -rf "$stage"
mkdir -p "$stage/usr/lib/python3.12/site-packages"
cp -a pygments "$stage/usr/lib/python3.12/site-packages/"
cp -a "$stage/." /
printf "pygments|2.21.0|python\n" >> "$BUILT"
fi

# markupsafe (pure Python) — safe string handling for mako (needed by mesa)
if want markupsafe; then
echo "== pkg: markupsafe 3.0.3 =="
cd /build
unpack markupsafe-3.0.3.tar.gz
cd markupsafe-3.0.3
stage=$STAGE/markupsafe
rm -rf "$stage"
mkdir -p "$stage/usr/lib/python3.12/site-packages"
cp -a src/markupsafe "$stage/usr/lib/python3.12/site-packages/"
cp -a "$stage/." /
printf "markupsafe|3.0.3|python\n" >> "$BUILT"
fi

# wayland (meson) — needs libffi + expat; disable docs/tests/dtd validation
meson_ wayland 1.26.0 wayland-1.26.0.tar.xz "libffi,expat" wayland-1.26.0 \
    -Ddocumentation=false -Dtests=false -Ddtd_validation=false

# wayland-protocols (meson) — data only, needs wayland-scanner from wayland
meson_ wayland-protocols 1.49 wayland-protocols-1.49.tar.xz wayland wayland-protocols-1.49 \
    -Dtests=false

# pixman (meson) — disable tests/demos/gtk
meson_ pixman 0.46.4 pixman-0.46.4.tar.xz glibc pixman-0.46.4 \
    -Dtests=disabled -Ddemos=disabled -Dgtk=disabled

# libxkbcommon (meson) — srcdir mismatch: extracts to libxkbcommon-xkbcommon-1.13.2
meson_ libxkbcommon 1.13.2 libxkbcommon-1.13.2.tar.gz glibc libxkbcommon-xkbcommon-1.13.2 \
    -Denable-x11=false -Denable-xkbregistry=false -Denable-tools=false -Denable-docs=false

# libinput (meson) — needs libevdev + libudev-zero; disable libwacom/mtdev/tests
meson_ libinput 1.32.0 libinput-1.32.0.tar.gz "libevdev,libudev-zero" libinput-1.32.0 \
    -Dlibwacom=false -Dmtdev=false -Dtests=false -Ddebug-gui=false -Ddocumentation=false

# seatd (meson) — libseat-logind=disabled (no elogind/systemd); no man pages (no scdoc)
# -Uunix: avoid 'unix' macro conflict with struct sockaddr_un variable
CFLAGS="${CFLAGS} -Uunix" meson_ seatd 0.9.3 seatd-0.9.3.tar.gz glibc seatd-0.9.3 \
    -Dlibseat-logind=disabled -Dman-pages=disabled -Dexamples=disabled

# libglvnd (meson) — srcdir mismatch: extracts to libglvnd-v1.7.0-<sha>
meson_ libglvnd 1.7.0 libglvnd-1.7.0.tar.gz glibc libglvnd-v1.7.0-faa23f21fc677af5792825dc30cb1ccef4bf33a6 \
    -Dx11=disabled

# cairo (meson) — needs pixman; disable fontconfig/freetype/xlib/xcb/png/glib/tests
meson_ cairo 1.18.6 cairo-1.18.6.tar.xz pixman cairo-1.18.6 \
    -Dfontconfig=disabled -Dfreetype=disabled -Dpng=disabled -Dglib=disabled \
    -Dxlib=disabled -Dxcb=disabled -Dtests=disabled -Dspectre=disabled \
    -Dquartz=disabled -Dtee=disabled -Ddwrite=disabled -Dlzo=disabled

# mesa (meson) — gallium virgl+swrast; no vulkan/llvm/glx; egl+gbm+wayland platform
# glibc 2.38+ provides native C11 <threads.h>; the patch teaches Mesa's
# meson.build to select it, avoiding the bundled once_flag/call_once conflict.
if want mesa; then
meson_patch=/sources/mesa-glibc238-threads.patch
meson_ mesa 23.3.6 mesa-23.3.6.tar.xz "libdrm,libglvnd,wayland,wayland-protocols" mesa-23.3.6 \
    -Dgallium-drivers=virgl,swrast \
    -Dvulkan-drivers= \
    -Dllvm=disabled \
    -Dglx=disabled \
    -Degl=enabled \
    -Dgbm=enabled \
    -Dplatforms=wayland \
    -Dtools= \
    -Dzstd=disabled \
    -Dxmlconfig=disabled \
    -Dvalgrind=disabled \
    -Dlibunwind=disabled \
    -Dselinux=false \
    -Dopengl=true \
    -Dgles1=disabled \
    -Dgles2=enabled \
    -Dshared-glapi=enabled \
    -Dglvnd=true
fi

echo "== stages built =="
cat "$BUILT"
DRIVER_EOF

echo "== running packaging driver inside the chroot =="
if ! CLAY_BWRAP_BINDS="$binds" \
    bash "$project_root/scripts/chroot-clay.sh" /usr/bin/bash /build/driver.sh \
    | tee "$log"; then
    echo "FAIL: packaging driver failed — see $log" >&2
    exit 1
fi

echo "== packing stages on the host =="
while IFS='|' read -r name ver deps; do
    [ -n "$name" ] || continue
    bash "$project_root/scripts/mkpkg.sh" \
        "$native_dir/pkg-stage/$name" "$name" "$ver" "$deps" \
        "$pkg_dir/$name-$ver-x86_64.clay"
done < "$native_dir/pkg-stage/built.list"

echo "== dependency closure over the set =="
bash "$project_root/scripts/pkg-closure.sh" "$pkg_dir"
echo "PASS: packaging complete."
