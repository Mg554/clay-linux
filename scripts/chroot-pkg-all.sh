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
# Reproducible timestamp policy (F.35). Exported on the HOST side so that:
#   - the driver, which inherits this environment through bwrap, carries it; and
#   - mkpkg.sh, which runs on the host after the driver finishes, sees the same
#     value it will pass to tar as --mtime.
# SOURCE_DATE_EPOCH is consumed by GNU ar (verified: it normalises .a member
# mtimes), which is what makes nested static archives deterministic. It is NOT
# consumed by tar, which is why mkpkg.sh also passes --mtime explicitly.
: "${CLAY_BUILD_EPOCH:=1789937088}"
: "${SOURCE_DATE_EPOCH:=$CLAY_BUILD_EPOCH}"
export SOURCE_DATE_EPOCH
echo "== build epoch: $SOURCE_DATE_EPOCH (CLAY_BUILD_EPOCH default 1789937088) =="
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
# F.35 reproducible timestamp policy, repeated inside the driver so the value
# reaches nested `ar` invocations even when the driver is executed directly
# rather than inheriting it from the host side.
: "${CLAY_BUILD_EPOCH:=1789937088}"
: "${SOURCE_DATE_EPOCH:=$CLAY_BUILD_EPOCH}"
export SOURCE_DATE_EPOCH
export LC_ALL=C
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

# ---------------------------------------------------------------------------
# F.33 source-consumption evidence.
#
# WHAT THIS IS: a record, emitted by the build process, of the exact source
# archive bytes that were handed to the extractor, hashed AT THE CONSUMPTION
# BOUNDARY rather than read from a pin table.
#
# WHAT THIS IS NOT: an attestation. It is a claim by the build. It does not make
# this host trustworthy, does not prove the build was honest, and does not
# retroactively cover any previously built package. See
# docs/consumption-evidence-spec.md.
#
# Sidecars go to /build/consumption, NOT into $STAGE/pkg-stage. The packing loop
# at the end of this script reads $STAGE/pkg-stage/built.list; keeping the
# sidecars out of pkg-stage leaves the staging tree byte-identical to before.
# ---------------------------------------------------------------------------
CLAY_CONSUMPTION_DIR=${CLAY_CONSUMPTION_DIR:-/build/consumption}
CLAY_CONSUM_SEQ=0
# Run id from the driver's own bytes plus the shell pid. Both are non-secret and
# already deterministic within a run. No environment dump: an env dump can carry
# credentials, so it is never recorded.
CLAY_RUN_ID="r$(sha256sum /build/driver.sh 2>/dev/null | cut -c1-16)-$$"
# Package context is set ONLY by the helpers that actually know it, and cleared
# immediately after the unpack call. Most of the ~55 unpack call sites are bare
# top-level calls with no package context, so recording it everywhere would mean
# attributing one package's archive to another. Unknown stays UNKNOWN.
CLAY_PKG_CTX=""

_clay_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

_clay_record_consumption() {
    # $1 tarball name as passed to unpack   $2 resolved source path
    # $3 pre-digest   $4 pre-size          $5 post-digest
    # $6 result        $7 sequence number
    local tarball=$1 src=$2 pre=$3 presize=$4 post=$5 result=$6 seq=$7
    local rec ctx final_sha final_size tmp dest

    if [ "$pre" = "$post" ]; then
        final_sha=$pre; final_size=$presize
    else
        final_sha="UNKNOWN"; final_size="UNKNOWN"
    fi

    if [ -n "$CLAY_PKG_CTX" ]; then
        ctx="\"$(_clay_escape "$CLAY_PKG_CTX")\""
    else
        ctx='{"status":"UNKNOWN","reason":"unpack() has no package context at this call site"}'
    fi

    dest="$CLAY_CONSUMPTION_DIR/$(printf '%04d' "$seq")-$(_clay_escape "$tarball").json"
    tmp="$dest.tmp.$$"
    # The directory does not exist on a fresh run: /build is a bind of the host
    # build tree and nothing has created this subdirectory yet. Create it here so
    # the first consumption works, and treat a failure to create it as an
    # evidence failure rather than letting every record silently fail to land.
    mkdir -p "$CLAY_CONSUMPTION_DIR" 2>/dev/null || {
        echo "FAIL: cannot create consumption evidence directory $CLAY_CONSUMPTION_DIR" >&2
        return 1
    }
    # Atomic: a reader must never observe a half-written record. If the rename
    # cannot happen, that is an evidence failure and must not pass silently.
    {
        printf '{\n'
        printf '  "record_type": "clay-source-consumption",\n'
        printf '  "record_version": "0.1",\n'
        printf '  "phase": "F.33",\n'
        printf '  "run_id": "%s",\n' "$(_clay_escape "$CLAY_RUN_ID")"
        printf '  "sequence": %s,\n' "$seq"
        printf '  "package_context": %s,\n' "$ctx"
        printf '  "source_category": "source_archive",\n'
        printf '  "source_filename": "%s",\n' "$(_clay_escape "$tarball")"
        printf '  "source_path_consumed": "%s",\n' "$(_clay_escape "$src")"
        printf '  "sha256_before_consumption": "%s",\n' "$(_clay_escape "$pre")"
        printf '  "sha256_after_consumption": "%s",\n' "$(_clay_escape "$post")"
        printf '  "observed_sha256": "%s",\n' "$(_clay_escape "$final_sha")"
        # size_bytes is a JSON string-or-integer union. UNKNOWN MUST be quoted:
        # an unquoted UNKNOWN is not valid JSON and the entire record silently
        # fails to parse, which is exactly how a record gets lost without anyone
        # noticing. Caught by the F.33 test harness, not by inspection.
        printf '  "size_bytes": "%s",\n' "$final_size"
        printf '  "consumption_result": "%s"\n' "$(_clay_escape "$result")"
        printf '}\n'
    } > "$tmp" || { echo "FAIL: cannot write consumption evidence $tmp" >&2; return 1; }
    mv -f "$tmp" "$dest" || { echo "FAIL: cannot finalize consumption evidence $dest" >&2; return 1; }
    return 0
}

unpack() {
    local tarball=$1 src pre presize post rc
    src="/sources/$tarball"
    # Hash BEFORE the extractor reads the file: this is the identity of the
    # bytes about to be consumed, measured here rather than copied from
    # docs/versions.md, which is a declaration and not an observation.
    pre=$(sha256sum "$src" 2>/dev/null | cut -d' ' -f1) || pre="HASH_FAILED"
    if [ -z "$pre" ] || [ "$pre" = "HASH_FAILED" ]; then
        # Fail closed. A source we cannot identify is exactly the case this
        # evidence exists to make visible, so it aborts rather than proceeding.
        echo "FAIL: cannot hash source archive $src -- refusing to consume an unidentified source" >&2
        return 1
    fi
    presize=$(wc -c < "$src" 2>/dev/null | tr -d ' ') || presize="UNKNOWN"

    case "$tarball" in
        *.tar.bz2) rm -rf "${tarball%.tar.*}" && bzip2 -dc "$src" | tar --no-same-owner -x ;;
        *) rm -rf "${tarball%.tar.*}" && tar --no-same-owner -xf "$src" ;;
    esac
    rc=$?
    if [ "$rc" -ne 0 ]; then
        # No success record for a failed consumption. The driver runs under
        # `set -e`, so the existing failure semantics are unchanged.
        echo "FAIL: unpack of $src failed (rc=$rc) -- no consumption evidence recorded" >&2
        return "$rc"
    fi

    # Hash AGAIN so a source mutated during the extraction is detected rather
    # than recorded as a clean single identity.
    post=$(sha256sum "$src" 2>/dev/null | cut -d' ' -f1) || post="HASH_FAILED"
    CLAY_CONSUM_SEQ=$((CLAY_CONSUM_SEQ + 1))
    if [ "$post" != "$pre" ]; then
        _clay_record_consumption "$tarball" "$src" "$pre" "$presize" "$post" \
            "CHANGED_DURING_CONSUMPTION" "$CLAY_CONSUM_SEQ"
        echo "FAIL: source $src changed between the pre- and post-consumption hashes" >&2
        return 1
    fi
    _clay_record_consumption "$tarball" "$src" "$pre" "$presize" "$post" \
        "CONSUMED" "$CLAY_CONSUM_SEQ"
}

# PKG_CONFIG -- the paths a package ships as CONFIGURATION rather than as immutable payload,
# comma-separated and DESTDIR-relative. Set it before calling a build helper (e.g.
# PKG_CONFIG=etc/sway/config meson_ sway ...) and it becomes the 4th field of that package's
# built.list row, which mkpkg.sh records in the manifest's `config:` section. `verify-installed`
# then reports a changed config file instead of failing on it.
#
# It is a global for the same reason meson_patch is: the helpers take their arguments
# positionally and a package's config paths are a property of the recipe, not of the build
# system it uses. Each helper captures AND clears it on entry -- before `want`, so a filtered
# -out package cannot leak its declaration into the next one, which is exactly the leak the
# meson_patch comment above documents.
PKG_CONFIG=""

# auto <name> <ver> <tarball> <deps> <extra configure args...>
# Out-of-tree autotools with our standard prefix/libdir.
auto() {
    local cfg=${PKG_CONFIG:-}; PKG_CONFIG=""
    local name=$1 ver=$2 tarball=$3 deps=$4; shift 4
    want "$name" || return 0
    echo "== pkg: $name $ver =="
    local stage=$STAGE/$name
    rm -rf "$stage"
    cd /build
    CLAY_PKG_CTX="$name"; unpack "$tarball"; CLAY_PKG_CTX=""
    cd "${tarball%.tar.*}" && mkdir -p build && cd build
    ../configure --prefix=/usr --libdir=/usr/lib64 $* \
        > configure.log 2>&1
    make -j "$jobs" > make.log 2>&1
    make install DESTDIR="$stage" > install.log 2>&1
    # Opt-in live-install (CLAY_LIVE=name) for packages that later builds in the
    # SAME run must find via pkg-config.  Historically only meson_() live-installed,
    # so a plain auto() package is staged and packed but never visible to the
    # rootfs — which silently sends glib to download a pcre2 wrap subproject.
    if [ "${CLAY_LIVE:-}" = "$name" ]; then
        cp -a "$stage/." /
        ldconfig 2>/dev/null || true
    fi
    printf "%s|%s|%s|%s\n" "$name" "$ver" "$deps" "$cfg" >> "$BUILT"
}

# meson_ <name> <ver> <tarball> <deps> <srcdir> <meson args...>
# Meson out-of-tree build: setup, ninja, DESTDIR install to stage, THEN live
# install into the rootfs so chained builds in the same run can use headers/.pc.
meson_() {
    local cfg=${PKG_CONFIG:-}; PKG_CONFIG=""
    local name=$1 ver=$2 tarball=$3 deps=$4 srcdir=$5; shift 5
    # Clear any pending patch on EVERY exit path, including the filtered-out one.
    # meson_patch is a global; if this function returns early (package filtered out
    # by CLAY_PKGS) without clearing it, the patch leaks into the next meson_() call
    # and is applied to the wrong source tree.
    local patch_file=${meson_patch:-}
    meson_patch=
    want "$name" || return 0
    echo "== pkg: $name $ver =="
    local stage=$STAGE/$name
    rm -rf "$stage"
    cd /build
    CLAY_PKG_CTX="$name"; unpack "$tarball"; CLAY_PKG_CTX=""
    cd "$srcdir" && rm -rf build
    # Optional source patch, applied after unpack and before configure.  Set the
    # meson_patch global before calling meson_ (e.g. meson_patch=/sources/foo.patch).
    # It is captured and cleared at the top of this function, on every exit path.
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
    printf "%s|%s|%s|%s\n" "$name" "$ver" "$deps" "$cfg" >> "$BUILT"
}

# CMake-build helper. Needed because LLVM has no Meson build (the root
# meson.build was removed upstream in LLVM 16 and is absent from 15 through 18),
# and Mesa resolves LLVM through llvm-config. So cmake -> llvm -> mesa.
#
# Modelled on meson_(): unpack, out-of-source build in <srcdir>/build, staged
# install, then a live install so a LATER package in the same run can find the
# .pc files and headers. The live install is not optional here, exactly as it is
# not optional in meson_(): if it is skipped, the next package in the run cannot
# see what this one produced.
cmake_() {
    local cfg=${PKG_CONFIG:-}; PKG_CONFIG=""
    local name=$1 ver=$2 tarball=$3 deps=$4 srcdir=$5; shift 5
    want "$name" || return 0
    echo "== pkg: $name $ver =="
    local stage=$STAGE/$name
    rm -rf "$stage"
    cd /build
    CLAY_PKG_CTX="$name"; unpack "$tarball"; CLAY_PKG_CTX=""
    # -S and -B are both explicit, and the source is an ABSOLUTE path.
    #
    # This is not tidiness. cmake with no source directory defaults the source to
    # ".", which here is the empty build directory, so it fails with "The source
    # directory ... does not appear to contain CMakeLists.txt" -- a message that
    # points at the build tree, not at the mistake. And a relative -S would be
    # resolved against the build directory we are standing in, so `srcdir` has to
    # be made absolute before the cd rather than used as given.
    local srcdir_abs=/build/$srcdir
    if [ ! -f "$srcdir_abs/CMakeLists.txt" ]; then
        echo "FAIL: no CMakeLists.txt under $srcdir_abs (wrong srcdir?)" >&2
        return 1
    fi
    # The build tree lives OUTSIDE the unpacked source, and that is the point of
    # this block. unpack() does `rm -rf "${tarball%.tar.*}"`, so a build directory
    # inside the source tree is destroyed by the next run of the driver -- which
    # means an interrupted multi-hour build cannot be resumed, and LLVM is a
    # two-and-a-half hour build. Merely avoiding the rm here is not enough; the
    # directory has to be somewhere unpack will not touch.
    local bdir=/build/.cmake-build/$name
    # Reuse the tree only if its cache was generated for THIS source directory.
    # CMakeCache.txt records absolute paths, so a cache left over from a different
    # srcdir produces confusing failures deep into the build; anything that does
    # not match exactly is discarded.
    if [ -f "$bdir/CMakeCache.txt" ] \
       && grep -qx "CMAKE_HOME_DIRECTORY:INTERNAL=$srcdir_abs" "$bdir/CMakeCache.txt"; then
        echo "  resuming: $(find "$bdir" -name '*.o' 2>/dev/null | wc -l) objects already built"
    else
        rm -rf "$bdir"
        mkdir -p "$bdir"
    fi
    cd "$bdir"
    cmake -G Ninja -S "$srcdir_abs" -B "$bdir" "$@" > configure.log 2>&1
    ninja -j "$jobs" > make.log 2>&1
    DESTDIR="$stage" ninja install > install.log 2>&1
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
# /usr/bin/cc, the traditional name for "the system C compiler", as a symlink to gcc.
#
# Found in Phase 16 Step 1, having cost two builds. CLAY shipped gcc and no cc, and
# that is wrong in a way that only shows up on autotools packages:
#   - autoconf probes `gcc` first and falls back to `cc`, so it mostly got away with it
#   - but a *custom* configure script defaults to `cc` outright, and there is nothing
#     to fall back to. dhcpcd's own configure says:
#         CC=cc
#         ...
#         echo "Using compiler .. $CC"
#     and then dies with
#         cc does not create executables
#     which names a missing program and says nothing about why it is missing.
#   - pciutils' hand-written Makefile does the same in its non-cross branch
#     (`ifdef CROSS_COMPILE / CC=$(CROSS_COMPILE)gcc / else / CC=cc`).
#
# Both failures were worked around by passing CC=gcc explicitly, which is correct but
# incomplete: it fixes the two builds that were tried and leaves the next package with
# a hand-written configure to fail the same way. `cc` is the name every build system
# assumes exists, and a compiler without it is a compiler with a trap in it.
#
# The symlink goes in the gcc PACKAGE rather than in rootfs/ because it is toolchain
# content, not site policy: the same reasoning that keeps package files out of the
# overlay. Asserted, because a silently absent cc is exactly the failure this fixes.
if [ ! -e "$STAGE/gcc/usr/bin/gcc" ]; then
    echo "FATAL: gcc install produced no /usr/bin/gcc to alias cc to" >&2
    exit 1
fi
ln -sf gcc "$STAGE/gcc/usr/bin/cc"
# Live install, and it is not optional. gcc is the compiler that builds every other
# package in this driver, and this block was the one that installed to $STAGE only --
# so the chroot's compiler was not the gcc package at all but an accumulation in
# rootfs/usr/bin from some earlier run, invisible because /rootfs/ is git-ignored.
# That is the same trap that hid the missing UAPI headers in Phase 15 Step 3: a build
# environment that is not derived from the packages will drift from them silently.
# It is also why the /usr/bin/cc symlink added just above had no effect on dhcpcd,
# which configures inside the chroot and therefore never saw it.
cp -a "$STAGE/gcc/." /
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
# glibc's own `make install` runs ldconfig over ITS DESTDIR, so the stage carries
# etc/ld.so.cache -- a cache computed from glibc's libraries alone. Drop it: the cache in
# the image is regenerated by scripts/mkunion.sh (`ldconfig -r "$stage"`, then gated) over
# the MERGED library set, so the two files are not the same bytes and no hash recorded here
# could ever describe the image. A cache is not configuration -- ldconfig owns it and no
# administrator edits it -- so it is neither shipped by the package nor declared config:
# the image's copy is generated, once, at the only point where the answer is knowable.
[ -f "$STAGE/glibc/etc/ld.so.cache" ] \
    || { echo "FATAL: glibc install produced no etc/ld.so.cache to drop" >&2
         echo "       If upstream stops running ldconfig at install, this block is a no-op" >&2
         echo "       and the image's cache would be the only one -- re-measure before ignoring." >&2
         exit 1; }
rm -f "$STAGE/glibc/etc/ld.so.cache"
echo "== glibc: dropped etc/ld.so.cache (mkunion regenerates it over the merged library set)"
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
# --without-readline is deliberate. This package declares deps glibc,zlib,bzip2,xz -- no
# readline -- and configure otherwise probes the LIVE rootfs, where readline 8.3 sits with
# libreadline.so.8.3 carrying undefined terminfo symbols and no ncursesw NEEDED (see the
# readline block below). The probe succeeds, the extension is built, and it then fails to
# import ("undefined symbol: UP"), so `make install` dies on a missing .so. The build must
# not depend on whatever the live tree happens to contain; python here is built without it.
../configure --prefix=/usr --without-ensurepip --without-readline > configure.log 2>&1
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
# ncurses stays NARROW on purpose. Phase 16 Step 2 tried to widen it here and backed
# the attempt out, which is worth recording because the failure is invisible until
# the image refuses to boot.
#
# With --enable-widec, ncurses 6.5's configure emits no libncurses.la rule AT ALL --
# only libncursesw -- so the package came out containing libncursesw, libformw,
# libmenuw and libpanelw, and NOT libncurses.so.6. The image's own bash records:
#     NEEDED  libncurses.so.6
# so replacing the package that way produced an image with no shell. There is no
# flag that fixes this: ncurses 6.x does not build the narrow compatibility library
# when widec is on, which is why every distribution builds it twice. So it is built
# twice here too, as two packages, and this one keeps the narrow build that the
# "15 temp tools" block above depends on. Verified: the narrow libncurses.so.6.5
# needs only libc.so.6, so it is self-contained and libtinfo is not required.
auto ncurses 6.5 ncurses-6.5.tar.gz glibc --with-shared --without-normal --without-debug --without-ada --disable-stripping --disable-widec --enable-pc-files

# ncursesw 6.5 (autotools) -- the wide-character half, from the SAME tarball, as a
# separate package. This is the arrangement every distribution converges on, and it
# is what makes the split safe: `ncurses` keeps libncurses.so.6 for bash and
# coreutils, and this adds libncursesw.so.6 for anything that needs to draw
# non-ASCII.
#
# htop is the reason. It draws its entire interface with box-drawing and meter
# characters, and against the narrow build those render as escapes or blanks -- the
# classic symptom of ncurses configured --disable-widec.
#
#   --with-termlib   builds the terminfo library separately, which is what makes
#                    terminfo lookups cheap -- the whole cost of running a TUI.
#                    Without it configure says "do you want to build a separate
#                    terminfo library... no" and the terminfo data is compiled into
#                    libncursesw itself.
#                    NOTE THE NAME: it is libtinfow.so.6, not libtinfo.so.6. The wide
#                    build suffixes EVERY library with a w -- libncursesw, libformw,
#                    libmenuw, libpanelw, libtinfow -- and the first version of this
#                    block asserted libtinfo.so.6 and failed on a build that was
#                    entirely correct. The assertion is why that was noticed instead
#                    of shipped.
if want ncursesw; then
echo "== pkg: ncursesw 6.5 =="
wstage=$STAGE/ncursesw
rm -rf "$wstage"
cd /build
unpack ncurses-6.5.tar.gz
cd ncurses-6.5 && rm -rf build
./configure --prefix=/usr --libdir=/usr/lib64 \
    --with-shared --without-normal --without-debug --without-ada \
    --disable-stripping --enable-widec --with-termlib --enable-pc-files \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$wstage" > install.log 2>&1
for l in usr/lib64/libncursesw.so.6 usr/lib64/libtinfow.so.6 usr/lib64/pkgconfig/ncursesw.pc; do
    if [ ! -e "$wstage/$l" ]; then
        echo "FATAL: ncursesw install produced no $l" >&2
        find "$wstage/usr/lib64" -maxdepth 1 -name 'lib*' >&2
        exit 1
    fi
done
echo "   libncursesw.so.6, libtinfow.so.6 and ncursesw.pc all present"

# --- prune the wide package down to what only it should own -------------------------
# Phase 16 Step 3. `make install` for the wide build installs EVERYTHING, so as
# first shipped, ncursesw claimed 3830 paths that ncurses already owns: the entire
# terminfo database (3830 files, most of them), plus tic, clear, infocmp, infotocap,
# reset, tabs, toe, tput and the man pages. Which copy landed in the image was decided
# by which package extracted second, which is not a decision anyone made.
#
# It was found by the new file-ownership check in mkunion.sh, which is the point of
# that check: this collision was introduced in Phase 16 Step 2 and survived a full
# step because the dependency checks compare NAMES and cannot see files.
#
# The two packages are built from ONE tarball, so the split has to be enforced rather
# than assumed. What is unique to the wide build is small and enumerable: the w-
# suffixed libraries and form/menu/panel, the wide terminfo library, the w-suffixed
# .pc files, ncursesw.pc, and ncursesw6-config. Everything else is the same build of
# the same source with a different library behind it, and `ncurses` is the package
# that owns it.
#
# Two things the first version of this prune got wrong, both caught by the ownership
# check still reporting 816 collisions after it:
#   - `find -type f` skips SYMLINKS, and ncurses installs most of what it shares as
#     symlinks -- the man pages point at the .3x sources, and tic/captoinfo/infotocap/reset
#     point at one another. 3017 real files went and every one of the 816 survivors was a
#     link, which is why "3017 pruned" looked like a success and was not.
#   - usr/include/* was in the keep-list. Both builds install the same header names with
#     different contents, so keeping them was keeping 18 more collisions. The narrow
#     package owns the headers: the chroot compiled every consumer against those.
#
# Pruned by an explicit keep-list rather than by diffing against the `ncurses` package,
# so the result does not depend on ncurses having been built in the same run -- which
# is exactly what `CLAY_PKGS=ncursesw` does, and exactly the case in which a
# diff-based prune would silently keep all 3830 files.
n_pruned=0
while IFS= read -r _f; do
    _rel=${_f#"$wstage"/}
    case "$_rel" in
        usr/lib64/lib*w.so|usr/lib64/lib*w.so.*|usr/lib64/lib*w.so.*.*)  ;;
        usr/lib64/lib*tinfow.so|usr/lib64/lib*tinfow.so.*|usr/lib64/lib*tinfow.so.*.*)  ;;
        usr/lib64/libncurses++w.a)  ;;
        usr/lib64/pkgconfig/*w.pc|usr/lib64/pkgconfig/ncursesw.pc)  ;;
        usr/bin/ncursesw6-config)  ;;
        *) rm -f "$_f"; n_pruned=$((n_pruned + 1)) ;;
    esac
done < <(find "$wstage" \( -type f -o -type l \) 2>/dev/null)
echo "   pruned $n_pruned file(s) that belong to the narrow ncurses package"
#
# And the three things htop needs must have SURVIVED the prune. Asserting only the
# pre-prune state would let a keep-list typo delete libncursesw and still pass.
for l in usr/lib64/libncursesw.so.6 usr/lib64/libtinfow.so.6 usr/lib64/pkgconfig/ncursesw.pc; do
    if [ ! -e "$wstage/$l" ]; then
        echo "FATAL: the prune removed $l, which htop needs" >&2
        find "$wstage" -name '*.so*' -o -name '*.pc' >&2 2>/dev/null | head -10
        exit 1
    fi
done
echo "   post-prune: libncursesw.so.6, libtinfow.so.6 and ncursesw.pc all survive"
# And the narrow package must still be whole, or bash has no curses again.
if [ -d "$STAGE/ncurses" ] && [ ! -e "$STAGE/ncurses/usr/lib64/libncurses.so.6" ]; then
    echo "FATAL: the narrow ncurses package is missing libncurses.so.6" >&2
    echo "       the image's bash records NEEDED libncurses.so.6" >&2
    exit 1
fi
cp -a "$wstage/." /
/sbin/ldconfig 2>/dev/null || true
printf "ncursesw|6.5|glibc\n" >> "$BUILT"
fi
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
# Claim the `ip` and `route` names from busybox.
#
# busybox's package installs /usr/bin/ip -> busybox and /usr/bin/route -> busybox, and
# /usr/bin precedes /usr/sbin in the session's PATH, so the real iproute2 binaries at
# /usr/sbin/ip and /usr/sbin/route were unreachable by default. Found in Phase 16 Step 1
# because `ip -V` reported BusyBox, which means `ip monitor`, `ip -j` and every other
# iproute2-only feature had been unavailable for thirteen phases while a package that
# provides them sat in the image.
#
# Removing the symlinks here rather than in busybox's block is the right ownership: this
# is the better implementation of the name, so this is where the name is claimed. Doing
# it in busybox's block would mean busybox's build had to know what else CLAY ships,
# which inverts the dependency.
#
# Claim the `ip` name from busybox. Asserted, because a missing `ip` here would be a real
# regression: /usr/bin precedes /usr/sbin in the session's PATH, so busybox's /usr/bin/ip
# would otherwise shadow the real iproute2 binary, and `ip monitor`, `ip -j` and every other
# iproute2-only feature would be unavailable while a package providing them sits in the image.
[ -x "$STAGE/iproute2/usr/sbin/ip" ] || {
    echo "FATAL: iproute2 install produced no /usr/sbin/ip to claim the name" >&2
    exit 1; }
#
# `route` is NOT asserted, and cannot be: iproute2 7.2.0 ships no standalone route binary.
# Measured: the tarball has no ip/route.c, and the shipped iproute2 .clay contains only
# ./usr/sbin/ip. Upstream folded route into `ip route`, so busybox's /usr/bin/route applet is
# the implementation of that name here — the same outcome this block already accepts for
# ifconfig, ping, traceroute and arping, which iproute2 does not replace either. Asserting it
# would be a gate that can never pass, and a gate that cannot pass is a gate that gets
# disabled.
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

if want llvm-runtime; then
echo "== pkg: llvm-runtime (loader reachability for the LLVM runtime) =="
# Mesa virtio_gpu_dri.so has DT_NEEDED libLLVM-17.so and NO RPATH and NO RUNPATH, so where
# the loader finds it is decided entirely by the search path. The loader searches
# /lib64, /usr/lib64, /lib, /usr/lib in that order, and this is not a uniform tree:
#
#     /usr/lib64    536 entries   libc.so.6 present   libLLVM-17.so absent
#     /usr/lib      110 entries   libc.so.6 absent    libLLVM-17.so present
#
# The llvm package puts the runtime in /usr/lib, and clay-install COPIES it into /usr/lib64 on
# an installed disk -- which is why installed disks render and the source image does not:
#
#     libEGL warning: MESA-LOADER: failed to open virtio_gpu: libLLVM-17.so: cannot open
#     shared object file: No such file or directory
#
# The runtime was therefore content that existed only in the installer and in no .clay, which
# is the same gap as the module tree and as regulatory.db, and it is fixed the same way: it
# becomes a package, so the image and an installed root receive it by one path.
#
# SYMLINKS, not copies, and that is a deliberate 84 MB decision. The real file stays owned by
# the llvm package in /usr/lib; this package only makes it reachable at the path the loader
# searches FIRST. Copying it would duplicate 84 MB into a second package for no benefit, and
# two copies of one library is two things that can drift apart.
for l in libLLVM-17.so libLLVM.so; do
    src="/usr/lib/$l"
    [ -e "$src" ] || { echo "FATAL: $src is missing; the llvm package must build first" >&2; exit 1; }
done
lstage=$STAGE/llvm-runtime
rm -rf "$lstage"
mkdir -p "$lstage/usr/lib64"
# Relative, so the link survives being copied to a different root by clay-install.
ln -s ../lib/libLLVM-17.so "$lstage/usr/lib64/libLLVM-17.so"
ln -s ../lib/libLLVM.so    "$lstage/usr/lib64/libLLVM.so"
# Assert against the REAL root, not the stage. The link is ../lib/libLLVM-17.so, so inside
# $lstage it points at $lstage/usr/lib/libLLVM-17.so -- which does not exist, because the real
# file is owned by the llvm package in a different stage. Checking the stage would fail on a
# package that is entirely correct once extracted. The first version of this block did exactly
# that and reported "symlink does not resolve" for a link that resolves perfectly.
_r=/usr/lib/libLLVM-17.so
[ -f "$_r" ] || { echo "FATAL: $_r is missing; the llvm package must build first" >&2; exit 1; }
_tgt=$(readlink "$lstage/usr/lib64/libLLVM-17.so")
case "$_tgt" in
  ../lib/*) ;;
  *) echo "FATAL: llvm-runtime link must be RELATIVE (got $_tgt) so it survives clay-install" >&2; exit 1 ;;
esac
# Resolve it the way the installed root will: /usr/lib64/<link> -> /usr/lib/<file>.
_resolved="/usr/lib64/$_tgt"
[ -f "$_resolved" ] || { echo "FATAL: /usr/lib64/$_tgt does not resolve in the assembled root" >&2; exit 1; }
echo "   /usr/lib64/libLLVM-17.so -> $_tgt ($(stat -c %s "$_resolved") bytes, owned by the llvm package)"
echo "   resolves in the assembled root at $_resolved"
cp -a "$lstage/." /
ldconfig 2>/dev/null || true
printf "llvm-runtime|17.0.6|\n" >> "$BUILT"
fi

if want readline; then
echo "== pkg: readline 8.3 =="
# readline exists for iwctl, for python's readline module and for anything else that links
# it. Three build details are load-bearing, and the first two used to fail silently in a way
# that only showed up at LINK time of a consumer.
#
# ONE. --libdir=/usr/lib64, because that is where this project keeps 64-bit libraries: libc.so.6
# and the other 536 entries are there, and /usr/lib holds a different 110. readline installed to
# /usr/lib while everything that links against it looks in /usr/lib64.
#
# TWO. bash_cv_termcap_lib=libncursesw. readline probes for the termcap functions and on this
# system it settles on "libc", which is simply wrong -- the chroot libc exports no termcap
# symbols at all (checked: zero). The result is a libreadline.so carrying undefined tgetent,
# tputs, tgoto, UP and BC. The autoconf cache variable is the supported override.
#
# THREE. --with-shared-termcap-library=-lncursesw, NEW, and the one that actually mattered.
# bash_cv_termcap_lib sets TERMCAP_LIB, and readline links its SHARED library through a
# different variable: support/shobj-conf emits SHLIB_LIBS='' unconditionally, and configure
# only appends SHARED_TERMCAP when --with-shared-termcap-library is given. The value must
# carry the leading `-l`: configure's case statement matches `[Yy][Ee][Ss]` or `-l*`, so
# `=libncursesw` silently sets nothing. Measured, before the fix:
#
#     NEEDED libreadline.so.8.3: libc.so.6            (no terminfo at all)
#     shlib/Makefile:              SHLIB_LIBS =
# and every consumer that links it with --no-undefined died. Measured, after:
#
#     NEEDED libreadline.so.8.3: libncursesw.so.6, libc.so.6
#     a -Wl,--no-undefined link against it: LINK-OK, and readline() runs.
#
# This block previously did not build readline at all: it required a pre-existing
# /build/rlbuild tree ("run the standalone readline build first") that no script in this
# repository creates, so the package could not be rebuilt from a clean checkout. It builds
# from the pinned tarball now, which is also the only way the third flag can be applied.
cd /build
unpack readline-8.3.tar.gz
rm -rf rlbuild
mkdir -p rlbuild
( cd rlbuild && bash_cv_termcap_lib=libncursesw ../readline-8.3/configure \
      --prefix=/usr --libdir=/usr/lib64 --with-shared-termcap-library=-lncursesw \
      > configure.log 2>&1 ) || { echo "FATAL: readline configure failed" >&2; exit 1; }
( cd rlbuild && make -j "$jobs" > make.log 2>&1 ) \
    || { echo "FATAL: readline make failed" >&2; tail -10 rlbuild/make.log >&2; exit 1; }
rstage=$STAGE/readline
rm -rf "$rstage"
( cd rlbuild && make install DESTDIR="$rstage" > install.log 2>&1 ) \
    || { echo "FATAL: readline make install failed" >&2; tail -10 rlbuild/install.log >&2; exit 1; }
# Assert the property that the flags exist to produce: the shared library must carry a
# terminfo dependency. A symbol count would only be a proxy -- the symbols stay UND in the
# .so by design and are resolved from libncursesw at load time -- so this checks the NEEDED
# entry, which is what the linker and the loader actually consult.
readelf -d "$rstage/usr/lib64/libreadline.so.8.3" | grep -q 'NEEDED.*libncursesw' || {
    echo "FATAL: libreadline.so.8.3 has no NEEDED libncursesw -- it will break every consumer" >&2
    exit 1; }
[ -f "$rstage/usr/lib64/libreadline.so" ] || { echo "FATAL: no libreadline.so" >&2; exit 1; }
cp -a "$rstage/." /
ldconfig 2>/dev/null || true
printf "readline|8.3|ncursesw\n" >> "$BUILT"
fi

if want iwd; then
echo "== pkg: iwd 3.12 =="
# The wireless supervisor, and the daemon CLAY has needed since Phase B1 began.
#
# Three build facts are non-obvious and each one stops the build on its own:
#
#  1. ell is NOT in the iwd repository. There is no .gitmodules and git ls-tree shows no ell
#     directory; the build dies with "No rule to make target 'ell/util.c'". Upstream README
#     says ell must be a SIBLING directory of the iwd source, while iwds Makefile refers to
#     the sources as ell/util.c -- so what the build wants is ells ell/ and unit/ contents
#     FLATTENED into iwds ell/. That flattened tree is baked into the pinned tarball, so this
#     is reproducible from sources/iwd-3.12.tar.xz via scripts/fetch-iwd.sh.
#
#  2. --disable-manual-pages, and this is NOT a workaround for a broken release. The man pages
#     are generated from .rst sources that ARE present, using rst2man, which CLAY does not
#     build. I initially reported this as an upstream packaging defect; that was wrong, and it
#     is what an rst2man-sized mistake looks like. Upstream ships the flag for this case.
#
#  3. LIBS=-lncursesw at link time. iwd itself needs nothing from ncurses, but iwctl links
#     libreadline, whose terminfo symbols readline failed to resolve for itself (see the
#     readline block). Linking ncursesw into the executable resolves them, and the assertion
#     below proves iwctl actually starts rather than merely existing.
if [ ! -f /sources/iwd-3.12.tar.xz ]; then
    echo "FATAL: /sources/iwd-3.12.tar.xz is missing (scripts/fetch-iwd.sh regenerates it)" >&2
    exit 1
fi
istage=$STAGE/iwd
rm -rf "$istage" /build/iwdbuild
mkdir -p "$istage" /build/iwdbuild
tar --no-same-owner -xf /sources/iwd-3.12.tar.xz -C /build/iwdbuild
cd /build/iwdbuild
[ -f ell/util.c ] || { echo "FATAL: the pinned tarball has no ell/util.c" >&2; exit 1; }
./bootstrap > bootstrap.log 2>&1 || { echo "FATAL: iwd bootstrap failed" >&2; tail -10 bootstrap.log >&2; exit 1; }
PKG_CONFIG_PATH=/usr/lib64/pkgconfig ./configure \
    --prefix=/usr --libdir=/usr/lib64 --sysconfdir=/etc --localstatedir=/var \
    --with-dbus-datadir=/usr/share/dbus-1 \
    --enable-wired --disable-manual-pages --disable-dbus-policy --disable-systemd-service \
    LIBS=-lncursesw > configure.log 2>&1 \
    || { echo "FATAL: iwd configure failed" >&2; tail -15 configure.log >&2; exit 1; }
make -j "$jobs" > make.log 2>&1 || { echo "FATAL: iwd make failed" >&2; tail -20 make.log >&2; exit 1; }
make install DESTDIR="$istage" > install.log 2>&1 || { echo "FATAL: iwd make install failed" >&2; tail -15 install.log >&2; exit 1; }
# Assert the binaries EXIST and that iwctl EXECUTES. A wireless supervisor that cannot start
# is indistinguishable from a machine with no radio, and the second is the expected state here.
# Where these actually land, read out of install.log rather than assumed TWICE in a row:
# the daemon goes to $(libexecdir) as /usr/libexec/iwd, and only the tools go to $(bindir) as
# /usr/bin/iwctl and /usr/bin/iwmon. Asserting usr/sbin failed first, then usr/bin failed, both
# times on a package that had installed perfectly -- which is what assuming a path instead of
# reading where it lands costs.
for b in usr/libexec/iwd usr/bin/iwctl; do
    [ -f "$istage/$b" ] || { echo "FATAL: iwd package is missing $b" >&2; exit 1; }
done
if ! ldd "$istage/usr/bin/iwctl" 2>/dev/null | grep -q "not found"; then
    echo "   iwctl links cleanly against $(ldd "$istage/usr/bin/iwctl" 2>/dev/null | wc -l) shared objects"
else
    echo "FATAL: iwctl has unresolved shared libraries:" >&2
    ldd "$istage/usr/bin/iwctl" 2>/dev/null | grep "not found" >&2
    exit 1
fi
# iwctl must actually run. readline linked with unresolved terminfo symbols still produces a
# file that exists, still installs, and still fails here.
"$istage/usr/bin/iwctl" --help > /tmp/iwctl.out 2>&1 || true
grep -qi "usage\|iwctl" /tmp/iwctl.out || { echo "FATAL: iwctl did not run:" >&2; head -5 /tmp/iwctl.out >&2; exit 1; }
echo "   iwctl executes: $(head -1 /tmp/iwctl.out | cut -c1-60)"
cp -a "$istage/." /
ldconfig 2>/dev/null || true
printf "iwd|3.12|openssl,libcap,readline\n" >> "$BUILT"
fi

if want kernel-modules; then
echo "== pkg: kernel-modules 6.12.110 =="
# THE SEVENTH INSTANCE OF THE SAME GAP, and the one that matters most.
#
# mkunion.sh staged /usr/lib/modules into the image, and an installed root got nothing:
# this driver is the only thing that puts content into a .clay, and no package carried the
# module tree. The installer extracts packages and nothing else, so the tree simply did not
# exist on a target disk. The symptom was not a tidy "no modules" message either -- the
# installer exited 2 with no message at all, because `ls` on the absent directory returned 2
# and `set -o pipefail` turned that into a fatal error inside a command substitution.
#
# So the modules are a package like everything else. mkunion no longer needs to stage them by
# hand either: it extracts every package into the stage, so the image and an installed root
# now receive the tree by the same path and cannot diverge.
if [ ! -d /build/modroot/lib/modules/6.12.110 ]; then
    echo "FATAL: /build/modroot/lib/modules/6.12.110 is missing." >&2
    echo "       Modules are produced by scripts/chroot-build-kernel.sh, not here." >&2
    echo "       Every wireless driver is a module as of Phase A2, so without this" >&2
    echo "       package an installed system has no radio at all." >&2
    exit 1
fi
rm -rf "$STAGE/kernel-modules"
mkdir -p "$STAGE/kernel-modules/usr/lib/modules"
cp -a /build/modroot/lib/modules/6.12.110 "$STAGE/kernel-modules/usr/lib/modules/6.12.110"
# depmod here rather than in a later step: modules.dep built for the wrong kernel release
# resolves nothing, and busybox modprobe -- which is what this image has, there being no kmod
# package -- cannot resolve anything without it.
# Only generate an index if the tree does not already carry one. chroot-build-kernel.sh runs
# depmod on the HOST, where kmod exists, and the copied tree therefore already has a valid
# modules.dep built for this exact release. Attempting depmod again here and warning when it
# fails is noise that trains a reader to ignore warnings -- the first version did exactly that
# while the package was in fact fine.
[ -s "$STAGE/kernel-modules/usr/lib/modules/6.12.110/modules.dep" ] \
  || depmod -b "$STAGE/kernel-modules/usr/lib/modules" 6.12.110 2>/dev/null \
  || echo "WARN: no modules.dep and depmod unavailable here" >&2
_nko=$(find "$STAGE/kernel-modules" -name \*.ko\* | wc -l)
_ndep=$(wc -l < "$STAGE/kernel-modules/usr/lib/modules/6.12.110/modules.dep" 2>/dev/null || echo 0)
echo "   packaged $_nko modules, modules.dep $_ndep entries"
# Asserted, because an empty tree packages cleanly and fails at boot instead.
[ "$_nko" -gt 0 ] || { echo "FATAL: kernel-modules package contains no .ko files" >&2; exit 1; }
[ -s "$STAGE/kernel-modules/usr/lib/modules/6.12.110/modules.dep" ] \
  || { echo "FATAL: no modules.dep in the kernel-modules package" >&2; exit 1; }
# Every name here is a driver that was built in until Phase A2 and is a module now. A missing
# one means the symbol silently reverted to built-in or was dropped, which is the failure mode
# that has cost the most time in this project.
for m in iwlwifi mt76 mt7921e ath10k_pci ath11k_pci ath12k rtw88_pci rtw89_pci btusb; do
    find "$STAGE/kernel-modules" -name "${m}.ko*" -print -quit | grep -q . \
      || { echo "FATAL: expected module ${m}.ko is missing from the package" >&2; exit 1; }
done
cp -a "$STAGE/kernel-modules/." /
printf "kernel-modules|6.12.110|glibc\n" >> "$BUILT"
fi

if want kernelheaders; then
echo "== pkg: kernelheaders 6.12.110 =="
# The image shipped NO Linux UAPI headers, and the result was that gcc could not
# compile almost anything. Found in Phase 15 Step 3, and worth being precise about
# because the symptom looked like a working compiler:
#
#   /usr/include/bits/local_lim.h:38:10: fatal error: linux/limits.h: No such file
#      38 | #include <linux/limits.h>
#
# glibc's <limits.h> reaches <linux/limits.h> through bits/local_lim.h, and that
# header belongs to the kernel's UAPI surface -- it is not glibc's. Without it, any
# translation unit touching <limits.h> fails, and <limits.h> arrives transitively
# from gmp.h, from most of stdio-adjacent headers, and from the whole of GTK. A
# trivial `int main(void){return 0;}` still compiles, which is why this survived
# fifteen phases: the toolchain was present, version-correct and able to compile a
# hello world, and that was mistaken for a compiler that works.
#
# The build CHROOT compiled all of it, which hid the bug completely: 786 kernel UAPI
# headers had accumulated in rootfs/usr/include/linux/ across earlier phases,
# invisibly -- the whole of /rootfs/ is git-ignored and verify-repo guards only two
# directories under it. The image is assembled purely from packages, so it never had
# them. A build environment that is a strict superset of the image hides exactly this
# class of bug, and that is the real lesson.
#
# The headers come from CLAY's OWN kernel tree rather than a separately downloaded
# linux-headers tarball. Deliberate: the UAPI headers ARE the kernel ABI, so a version
# mismatch is a silent-wrong-constant bug rather than a build failure. Generating them
# from the same 6.12.110 source that produces vmlinuz makes that impossible by
# construction, and it adds no new pin -- linux-6.12.110.tar.xz is already pinned.
#
# Only a CONFIGURED tree is needed, not a built one: headers_install reads .config and
# include/generated (autoconf.h, uapi/linux/version.h) and does not need bzImage. So
# the check is for the tree and .config rather than for /build/bzImage as the kernel
# block above requires -- making headers wait on a multi-minute kernel build would be
# an artificial dependency. Fail loudly, with the same instruction the kernel block
# gives.
KT=/build/linux-6.12.110
if [ ! -f "$KT/.config" ] || [ ! -f "$KT/include/generated/autoconf.h" ]; then
    echo "FATAL: $KT is missing or not configured (.config / include/generated)." >&2
    echo "       UAPI headers are generated from the kernel tree, not downloaded." >&2
    echo "       Run:  CLAY_JOBS=\$jobs bash scripts/chroot-build-kernel.sh" >&2
    exit 1
fi
rm -rf "$STAGE/kernelheaders"
mkdir -p "$STAGE/kernelheaders/usr/include"
# NOT `make headers_install`. That target is two steps, and only the second one needs
# a tool CLAY does not have:
#     headers_install: headers
#         cmd_headers_install = mkdir -p $(INSTALL_HDR_PATH); \
#             rsync -mrl --include='*/' --include='*\.h' --exclude='*' \
#             usr/include $(INSTALL_HDR_PATH)
# `make headers` populates the objtree's usr/include from include/uapi and
# arch/x86/include/uapi via scripts/Makefile.headersinst, which uses only install and
# mkdir -- no rsync anywhere. The rsync is purely the copy-out. So run the correct half
# and do the copy with find/cp, which is exactly what the rsync expressed:
# every *.h under usr/include, preserving directory structure, nothing else.
(cd "$KT" && make -s headers) > headers.log 2>&1 || {
    echo "FATAL: make headers failed; see $KT/headers.log" >&2
    tail -20 "$KT/headers.log" >&2
    exit 1
}
if [ ! -d "$KT/usr/include/linux" ]; then
    echo "FATAL: make headers left no usr/include/linux in the kernel tree" >&2
    exit 1
fi
# -exec cp --parents is the rsync --include='*\.h' rule, one file at a time, so no
# non-header file can be dragged along by a directory copy.
(cd "$KT/usr/include" && find . -name '*.h' -exec cp --parents -t \
    "$STAGE/kernelheaders/usr/include" {} +) >> headers.log 2>&1 || {
    echo "FATAL: copying the installed headers into the stage failed" >&2
    exit 1
}
n=$(find "$STAGE/kernelheaders/usr/include" -name '*.h' 2>/dev/null | wc -l)
echo "   installed $n UAPI headers into the stage"
# The one header glibc's <limits.h> actually needs is named in the failure above, so
# assert that rather than a count: 900 headers can be present and still be the wrong
# 900, but a tree with no linux/limits.h is precisely the bug this package fixes.
if [ ! -f "$STAGE/kernelheaders/usr/include/linux/limits.h" ]; then
    echo "FATAL: usr/include/linux/limits.h missing after headers_install" >&2
    exit 1
fi
# Live install, unconditionally: any later package whose sources include a <linux/*.h>
# cannot build without these visible in the chroot, and a staging-only install fails
# with a header-not-found error that looks nothing like its real cause.
cp -a "$STAGE/kernelheaders/." /
printf "kernelheaders|6.12.110|kernel\n" >> "$BUILT"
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
# Drop the four applets this image does NOT ship. `busybox --install` creates a link for
# every applet busybox was built with, and CLAY's image is not the union of its packages:
# scripts/mkunion.sh replaces three of these paths and deletes the fourth, by decision.
#
#   halt, poweroff, reboot -- scripts/mkunion.sh copies rootfs/usr/sbin/clay-halt over
#       /bin/{halt,poweroff,reboot}. busybox's applets call reboot(2) directly, which
#       bypasses every step clay-init performs; in practice they did nothing at all.
#       mkunion removes the links first and asserts that what lands is a real script.
#   ip -- iproute2 ships the real /usr/sbin/ip, and /usr/bin precedes /usr/sbin in the
#       session's PATH, so a busybox link there would shadow it (`ip -V` reported BusyBox
#       while iproute2 sat in the image). mkunion deletes it for the same reason.
#
# WHY IT IS FIXED HERE AND NOT IN mkunion alone. mkunion cannot record what it removed: the
# file list lives in a SIGNED .clay built before any of this runs, and every consumer reads
# the manifest, never the staging tree. So a package that ships a file the image does not
# have leaves a recorded path that no file can satisfy, and `clay-pkg verify-installed`
# reports it forever -- as four busybox applets nobody claimed and one that is simply absent.
#
# The knowledge is stated here, in the recipe, because this is where the applet set is
# chosen. The alternative -- keeping the links in the package and deleting them at image
# assembly -- is what produced the dead entries in the first place.
#
# `route` is deliberately NOT dropped: iproute2 7.x folded route into `ip route` and ships no
# standalone binary, so busybox's /usr/bin/route is this system's implementation of that name.
dropped=""
for a in halt poweroff reboot ip; do
    if [ -L "$STAGE/busybox/bin/$a" ]; then
        rm -f "$STAGE/busybox/bin/$a"
        dropped="$dropped $a"
    fi
done
# Assert the removal actually removed something. An upstream busybox that renames or drops an
# applet would otherwise make this block a silent no-op, and the image would go back to
# shipping whatever mkunion then has to clean up.
#
# The pattern matches a whole word ANYWHERE in the list: `$dropped` accumulates one leading
# space per name (" halt poweroff reboot ip"), so an unanchored `*" $a"` would only ever match
# the LAST name and abort the build on the other three (measured: halt/poweroff/reboot FATAL,
# ip ok). Padding both sides of the pattern is what makes it a word match rather than a
# suffix match.
for a in halt poweroff reboot ip; do
    case " $dropped " in
        *" $a "*) ;;
        *) echo "FATAL: busybox $a was not in the applet farm, so this block dropped nothing" >&2
           echo "       Re-measure: CLAY may no longer need to remove it, or busybox changed." >&2
           exit 1 ;;
    esac
done
echo "== busybox: dropped the applets CLAY does not ship --$dropped =="
[ -e "$STAGE/busybox/bin/sh" ] \
    || { echo "FATAL: busybox applet farm missing sh" >&2; exit 1; }
[ -e "$STAGE/busybox/bin/route" ] \
    || { echo "FATAL: busybox applet farm missing route (iproute2 ships none)" >&2; exit 1; }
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

if want clay-splash; then
echo "== pkg: clay-splash 1.0 (in-tree source, no tarball) =="
rm -rf "$STAGE/clay-splash"
mkdir -p "$STAGE/clay-splash/usr/bin"
# The boot splash. Static for the same reason clay-init is: it runs before anything else
# in the system is known to work, so it must not have a shared-library failure mode. It
# uses raw DRM ioctls rather than libdrm because there is no libdrm.so in the image, and
# linking against it would add exactly that failure mode.
#
# A new package, so it is built standalone first and verified alone before the driver ever
# offers it as part of a full run. See docs/decisions for the ordering rule.
gcc -static -O2 -Wall -Wextra \
    -o "$STAGE/clay-splash/usr/bin/clay-splash" /src/clay-splash/clay-splash.c \
    > clay-splash-build.log 2>&1 \
    || { echo "FAIL: clay-splash compile — see clay-splash-build.log" >&2; exit 1; }
file "$STAGE/clay-splash/usr/bin/clay-splash" | grep -q "statically linked" \
    || { echo "FAIL: clay-splash not statically linked" >&2; exit 1; }
printf "clay-splash|1.0|\n" >> "$BUILT"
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
# Live-install from Phase 14 onwards. systemd's meson.build has an unconditional
# `error()` on a missing crypt(3) (meson.build:1068) and no option to skip it, so
# any meson project that wants libcrypt needs libcrypt.pc on the default
# pkg-config path. Before this, shadow had to reach libxcrypt through an
# explicit CPPFLAGS/LDFLAGS/LD_LIBRARY_PATH sysroot hack; a real live install is
# simpler and available to every later package.
cp -a "$STAGE/libxcrypt/." /
ldconfig 2>/dev/null || true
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
# etc/login.defs is CONFIGURATION, not payload. mkunion.sh overlays the tracked site policy
# (rootfs/etc/login.defs) over shadow's own copy, and an administrator edits it per machine --
# so the package's recorded hash is a statement about upstream's default, not about this
# system's file. Declaring it here is what lets `clay-pkg verify-installed` report a change as
# "config changed" instead of failing on it. Measured: the image's copy differs from shadow's.
printf "shadow|4.20.2|glibc,libxcrypt|etc/login.defs\n" >> "$BUILT"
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
# `go` is a BUILD-time dependency (the staged toolchain, above); `xz` is a RUN-time one.
# M5 hardened the server so the index can carry each package's dependency list, which it
# reads out of the package's manifest -- and mkpkg.sh writes .clay/manifest as the last
# member of the archive, so reading it means decompressing the package. Go's standard
# library has no xz decoder and this project takes no new dependency, so the server execs
# `xz -dc`, exactly as clay-pkg and clay-install already do. Without xz declared here, an
# installed system could carry a clay-repo-server that publishes an index with an empty
# dependency column for every package -- see the M5 note in docs/versions.md, which said
# this line had to change at the next package build. It is that build.
printf "clay-repo-server|1.0|go,xz\n" >> "$BUILT"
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

  # libudev-zero is REMOVED in Phase 16 Step 3, and this is the record of why.
  #
  # It was "a tiny libudev.so shim for libinput (no systemd)". By the time the sdlib
  # block ran, systemd's real libudev also owned libudev.so.1, and the two packages
  # extracted in name order -- libudev-zero before sdlib -- so sdlib's real library
  # silently overwrote the shim. Two packages owning one soname is a packaging error
  # whichever file happens to win, and it went unseen for every phase in between.
  #
  # Which owner to keep was settled by measurement. Everything needing libudev is:
  #     /usr/bin/libinput  /usr/bin/lsblk  /usr/bin/sway  /usr/bin/lsusb  /usr/bin/findmnt
  #     libinput.so.10     libpci.so.3
  # With the real library in place, five work: the session runs (sway), input works
  # (libinput -- which is why the Phase 15 input regression is green), lsblk and findmnt
  # are fine. ONE fails, and not on the soname: lsusb, deeper, on the hardware database.
  #     unable to initialize usb spec
  #     Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109
  #
  # So the shim was not solving a problem that existed -- it was a placeholder for a
  # library that arrived later and works. Keeping it had exactly one remaining effect,
  # the collision. sdlib is the single owner; libinput, sway and usbutils declare it.
  # libudev-zero is gone: libinput and usbutils now declare sdlib, and mkunion.sh
  # refuses to build an image in which two packages own one soname.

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

# libinput (meson) — needs libevdev + sdlib's libudev; disable libwacom/mtdev/tests
meson_ libinput 1.32.0 libinput-1.32.0.tar.gz "libevdev,sdlib" libinput-1.32.0 \
    -Dlibwacom=false -Dmtdev=false -Dtests=false -Ddebug-gui=false -Ddocumentation=false

# seatd (meson) — libseat-logind=disabled (no elogind/systemd); no man pages (no scdoc)
# -Uunix: avoid 'unix' macro conflict with struct sockaddr_un variable
CFLAGS="${CFLAGS} -Uunix" meson_ seatd 0.9.3 seatd-0.9.3.tar.gz glibc seatd-0.9.3 \
    -Dlibseat-logind=disabled -Dman-pages=disabled -Dexamples=disabled

# libglvnd (meson) — srcdir mismatch: extracts to libglvnd-v1.7.0-<sha>
meson_ libglvnd 1.7.0 libglvnd-1.7.0.tar.gz glibc libglvnd-v1.7.0-faa23f21fc677af5792825dc30cb1ccef4bf33a6 \
    -Dx11=disabled

# cairo (meson) — Phase 12's text-less build. NOTE this is superseded in Phase 13 by
# the text-enabled rebuild further down, which now runs BEFORE pango. It is kept
# here only so a Phase-12-only build (no freetype) still produces a usable cairo.
if want cairo; then
case " ${CLAY_PKGS:-} " in
  "  ") ;;   # full run: the Phase 13 text-enabled cairo is built later instead
  *cairo*) meson_ cairo 1.18.6 cairo-1.18.6.tar.xz pixman cairo-1.18.6 \
                -Dfontconfig=disabled -Dfreetype=disabled -Dpng=disabled -Dglib=disabled \
                -Dxlib=disabled -Dxcb=disabled -Dtests=disabled -Dspectre=disabled \
                -Dquartz=disabled -Dtee=disabled -Ddwrite=disabled -Dlzo=disabled ;;
esac
fi

# --- Phase 13: text/font stack, then the first Wayland session -----------
# Order matters and is NOT alphabetical: this is a strict dependency chain.
#   freetype → fontconfig → glib → harfbuzz → fribidi → pango
#            → cairo (rebuilt with freetype+fontconfig) → wlroots → sway
# pango hard-requires glib, so glib is pulled forward from Phase 15 here.

# freetype (meson) — Phase 13 spike. The text stack starts here: every later
# text package (fontconfig, harfbuzz, pango, foot) links against freetype.
# bzip2/brotli/harfbuzz/png are off: we have zlib, and the rest are absent.
meson_ freetype 2.13.3 freetype-2.13.3.tar.xz glibc freetype-2.13.3 \
    -Dbzip2=disabled -Dharfbuzz=disabled -Dbrotli=disabled \
    -Dpng=disabled -Dzlib=enabled -Dmmap=enabled -Dtests=disabled

# gperf (autotools) — BUILD-TIME ONLY. fontconfig's meson needs the gperf binary
# to regenerate its config-language lexer; the subproject fallback would need git,
# which the chroot does not have. Installed into the rootfs but deliberately NOT
# packaged as a .clay: gperf is not needed at runtime.
if want gperf; then
echo "== pkg: gperf 3.1 (build-time tool, not packaged) =="
cd /build
unpack gperf-3.1.tar.gz
cd gperf-3.1
./configure --prefix=/usr > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install > install.log 2>&1
ldconfig 2>/dev/null || true
fi

# -Dtools=enabled, changed in Phase 16 Step 2 from `disabled`. That option is not
# cosmetic: it is the whole of fontconfig's user-facing command set --
#     meson.build:405   if not get_option('tools').disabled()
#                      subdir('fc-cache') subdir('fc-cat') subdir('fc-conflist')
#                      subdir('fc-list')  subdir('fc-match') subdir('fc-pattern') ...
# so with it off the image had the fontconfig LIBRARY, which is what pango and GTK
# link, and not one of its programs. That is why there was no fc-cache to build a
# cache with, no fc-list to see which fonts exist, and no fc-match to answer "what
# would this font name resolve to" -- the first question anyone asks about a font
# subsystem, and the reason this step could not verify its own font story from inside
# the guest. The tools need nothing that is not already here: fontconfig's own iconv
# is used (found_iconv == 0 with -Diconv=disabled, which is unrelated).
#
# -Dcache-build stays at its default of enabled. It is the post-install step that runs
# fc-cache, and like every other post-install hook here it is misdirected by a staging
# install -- which is why mkunion.sh now runs fc-cache itself. Left enabled so the
# build tree stays self-consistent even though the staged result is what the image
# actually uses.
# fontconfig (meson) — needs expat; no docs/tests (no xsltproc/gettext in chroot)
meson_ fontconfig 2.15.0 fontconfig-2.15.0.tar.xz "expat,freetype" fontconfig-2.15.0 \
    -Ddoc=disabled -Ddoc-txt=disabled -Ddoc-man=disabled -Ddoc-pdf=disabled \
    -Ddoc-html=disabled -Dnls=disabled -Dtests=disabled -Dtools=enabled \
    -Ddefault-hinting=full

# pcre2 (autotools) — glib hard-requires it for its regex engine.
# CLAY_LIVE=pcre2: auto() stages + packs but does not live-install by default,
# and glib needs libpcre2-8.pc in the rootfs to find pcre2 instead of trying to
# download the pcre2 wrap subproject (impossible in the hermetic chroot).
CLAY_LIVE=pcre2
auto pcre2 10.45 pcre2-10.45.tar.gz glibc
CLAY_LIVE=

# glib (meson) — pulled forward from Phase 15: pango hard-requires glib, and pango
# is required by sway's status bar. introspection OFF: gobject-introspection is a
# two-stage bootstrap we do not need for a headless session (defer to Phase 15).
# Option TYPES verified against glib-2.84.0/meson.options — several are features
# (take disabled/enabled/auto), others are booleans (take true/false). Passing the
# wrong form aborts configure with "value disabled is not boolean".
meson_ glib 2.84.0 glib-2.84.0.tar.xz "pcre2,libffi" glib-2.84.0 \
    -Dintrospection=disabled -Dtests=false -Ddocumentation=false \
    -Dman=false -Dman-pages=disabled -Dnls=disabled -Dselinux=disabled \
    -Dlibmount=enabled -Dlibelf=disabled -Dsysprof=disabled \
    -Dglib_debug=disabled -Dglib_assert=false -Dglib_checks=false \
    -Ddtrace=disabled -Dsystemtap=disabled -Dgtk_doc=false \
    -Dxattr=false -Dbsymbolic_functions=false -Dmultiarch=false

# harfbuzz (meson) — needs freetype + glib; no ICU/graphite/cairo (font shaping only)
meson_ harfbuzz 8.5.0 harfbuzz-8.5.0.tar.xz "freetype,glib" harfbuzz-8.5.0 \
    -Dglib=enabled -Dgobject=disabled -Dcairo=disabled -Dicu=disabled \
    -Dgraphite=disabled -Dfreetype=enabled -Dtests=disabled -Ddocs=disabled \
    -Dbenchmark=disabled -Dutilities=disabled -Dintrospection=disabled

# fribidi (meson) — standalone; the only BiDi renderer harfbuzz can use here.
# Option types are BOOLEAN here (docs/bin/tests/deprecated), not features.
meson_ fribidi 1.0.16 fribidi-1.0.16.tar.xz glibc fribidi-1.0.16 \
    -Ddocs=false -Dtests=false -Dbin=false -Ddeprecated=false

# libpng — required by cairo's PNG surface, which swaybar needs: with
# HAVE_GDK_PIXBUF unset, swaybar's image.c falls back to
# cairo_image_surface_create_from_png(). zlib is already present.
#
# libpng 1.6.50 dropped meson and builds with CMake, which CLAY does not have, but it
# still ships a PRE-GENERATED autotools ./configure in the release tarball — so the
# normal `auto` helper works. (Meson was never an option: 1.6.47+ are all CMake.)
# CLAY_LIVE=libpng: cairo needs libpng16.pc in the rootfs at configure time.
CLAY_LIVE=libpng
auto libpng 1.6.50 libpng-1.6.50.tar.xz zlib
CLAY_LIVE=

# cairo (REBUILD, text-enabled) — Phase 13. MUST come BEFORE pango: pango's meson
# enumerates cairo's font backends and hard-errors with "No Cairo font backends found"
# if cairo has no freetype/fontconfig backend. Building the Phase 12 text-less cairo
# here first (as this block originally did) makes pango unbuildable.
# This replaces the Phase 12 block in a full run — do NOT ship two cairo versions.
# -Dpng=enabled: swaybar loads its background image through cairo's PNG surface.
meson_ cairo 1.18.6 cairo-1.18.6.tar.xz "pixman,freetype,fontconfig,libpng,glib" cairo-1.18.6 \
    -Dfontconfig=enabled -Dfreetype=enabled -Dpng=enabled -Dglib=enabled \
    -Dxlib=disabled -Dxcb=disabled -Dtests=disabled -Dspectre=disabled \
    -Dquartz=disabled -Dtee=disabled -Ddwrite=disabled -Dlzo=disabled
# cairo's Meson build emits ONLY the enabled CAIRO_HAS_* macros into the generated
# cairo-features.h; disabled ones are left undefined instead of defined to 0, which
# is not the convention cairo's own autotools/CMake paths follow. sway compiles with
# -Werror=undef and cairo.h does `#if CAIRO_HAS_PNG_FUNCTIONS`, so the undefined
# macro is a hard error. Define any macro cairo.h tests but cairo-features.h omits
# as 0, so the header is self-consistent for -Werror=undef consumers.
if want cairo; then
f=/usr/include/cairo/cairo-features.h
for m in $(grep -oE 'CAIRO_HAS_[A-Z0-9_]+' /usr/include/cairo/cairo.h | sort -u); do
    grep -q "^#define $m " "$f" 2>/dev/null || printf '\n#define %s 0\n' "$m" >> "$f"
done
fi

# pango (meson) — the full text stack: glib + harfbuzz + fribidi + freetype +
# fontconfig + a text-enabled cairo. This is what finally lets pango (and therefore
# swaybar) draw text.
# Option types verified against pango-1.54.0/meson_options.txt: documentation and
# gtk_doc are BOOLEANS (true/false); introspection/sysprof/libthai/cairo/xft/freetype
# are FEATURES (disabled/enabled/auto). xft is DISABLED: it is the X11 font backend
# and CLAY has no X11 — pango's own meson.build guards it with
# "required: get_option('xft')", so disabled means pangoxft is simply not built.
meson_ pango 1.54.0 pango-1.54.0.tar.xz "glib,harfbuzz,fribidi,freetype,fontconfig,cairo" pango-1.54.0 \
    -Ddocumentation=false -Dgtk_doc=false -Dintrospection=disabled \
    -Dbuild-testsuite=false -Dbuild-examples=false -Dsysprof=disabled \
    -Dlibthai=disabled -Dcairo=enabled -Dxft=disabled -Dfreetype=enabled \
    -Dfontconfig=enabled

# dejavu-fonts — FONT DATA, not a library. freetype/fontconfig are only rasterisers;
# with no font file on disk foot renders tofu, which is routinely misdiagnosed as a
# foot bug. NOTE: the TTF binaries ship as a SEPARATE release asset
# (dejavu-fonts-ttf-2.37.tar.bz2); the plain dejavu-fonts-2.37 source tarball
# contains no .ttf files at all.
if want dejavufonts; then
echo "== pkg: dejavufonts 2.37 =="
cd /build
rm -rf dejavu-fonts-ttf-2.37 && tar --no-same-owner -xjf /sources/dejavu-fonts-ttf-2.37.tar.bz2
mkdir -p "$STAGE/dejavufonts/usr/share/fonts/truetype/dejavu"
cp -a dejavu-fonts-ttf-2.37/ttf/DejaVuSansMono*.ttf \
      "$STAGE/dejavufonts/usr/share/fonts/truetype/dejavu/"
cp -a dejavu-fonts-ttf-2.37/ttf/DejaVuSans.ttf \
      "$STAGE/dejavufonts/usr/share/fonts/truetype/dejavu/"
cp -a "$STAGE/dejavufonts/." /
ldconfig 2>/dev/null || true
printf "dejavufonts|2.37|glibc\n" >> "$BUILT"
fi

# hwdata (build-time DATA) — the PCI/USB hardware ID tables. wlroots' DRM backend
# hard-requires it (native: true, so build-time only — it is NOT a runtime dep).
# Fetches from the Debian source mirror: www.freedesktop.org sits behind an anti-bot
# wall (HTTP 418) and gitlab.freedesktop.org behind Anubis (returns an HTML login
# page instead of a tarball), so neither release URL is usable from this host.
if want hwdata; then
echo "== pkg: hwdata 0.411 (build-time data, not packaged) =="
cd /build
rm -rf vcrhonek-hwdata-2dbc359 && tar --no-same-owner -xf /sources/hwdata-0.411.tar.gz
d=$(ls -d vcrhonek-hwdata-* 2>/dev/null | head -1)
mkdir -p /usr/share/hwdata
# Copy EVERY .ids file, not a hand-picked list: wlroots wants pci.ids/usb.ids, and
# libdisplay-info additionally requires pnp.ids to exist (it hard-errors otherwise,
# even though it declares the dependency as required:false).
cp -a "$d"/*.ids /usr/share/hwdata/
# hwdata ships NO pkg-config file upstream (it is pure data), but both wlroots and
# libdisplay-info call dependency('hwdata') and then
# hwdata.get_variable(pkgconfig: 'pkgdatadir'). Provide that file ourselves — the
# standard way to make a data-only package discoverable. Without it meson reports
# 'Dependency "hwdata" not found (tried pkg-config)'.
mkdir -p /usr/lib64/pkgconfig
cat > /usr/lib64/pkgconfig/hwdata.pc <<'PCEOF'
prefix=/usr
exec_prefix=${prefix}
datadir=${prefix}/share
pkgdatadir=${datadir}/hwdata

Name: hwdata
Description: Hardware ID databases (PCI, USB, Plug and Play)
Version: 0.411
Cflags:
Libs:
PCEOF
fi

# libdisplay-info (meson) — EDID/display metadata parser; wlroots' DRM backend
# requires it. NOTE: 0.2.0 declares NO meson options (no meson_options.txt, no
# option() calls), so pass no -D flags at all — any of them aborts configure.
meson_ libdisplay-info 0.2.0 libdisplay-info-0.2.0.tar.gz glibc libdisplay-info-0.2.0

# wlroots (meson) — the compositor library. GLES2 via Mesa's swrast, DRM backend.
# X11/DRM/libinput extras off; no xwayland (Phase 18), no wayland-protocols extras.
# srcdir mismatch: extracts to wlroots-0.19.0
# Option types/choices verified against wlroots-0.19.0/meson.options:
#   renderers  choices: [auto, gles2, vulkan]        <- NO pixman in 0.19
#   backends   choices: [auto, drm, libinput, x11]    <- x11 excluded (no X11)
#   allocators choices: [auto, gbm, udmabuf]
# The pixman SOFTWARE renderer is always built as a fallback (not gated by the
# renderers option), and udmabuf needs CONFIG_DRM_UDMABUF, which our kernel does NOT
# have — so gbm + gles2 is the only viable pair, and swrast via Mesa EGL covers it.
# session MUST stay enabled: backend/meson.build hard-errors with "Session support is
# required for the DRM or libinput backends" otherwise. It needs libudev (we have
# sdlib's real libudev; the shim that used to satisfy this is gone) +
# libseat >= 0.2.0 (we have seatd 0.9.3).
# wlroots 0.19.0 predates libinput 1.32, which added LIBINPUT_SWITCH_KEYPAD_SLIDE.
# wlroots 0.19's switch handler has no `default:` case and builds with -Werror=switch,
# so the new enumerator is a hard error. The patch adds the case (mapping it to
# TABLET_MODE, which is what upstream later does).
# NOTE: meson_patch is a global consumed by meson_() and cleared by it, but only
# after meson_() is actually called. Setting it unconditionally here would leak into
# the NEXT meson_() call whenever wlroots is filtered out (e.g. CLAY_PKGS=json-c
# would try to apply the wlroots patch to json-c). Assign it only when wlroots runs.
if want wlroots; then
meson_patch=/sources/wlroots-libinput-switch.patch
fi
meson_ wlroots 0.19.0 wlroots-0.19.0.tar.gz \
    "libdrm,libinput,libxkbcommon,pixman,wayland,wayland-protocols,mesa,seatd,sdlib" \
    wlroots-0.19.0 \
    -Dexamples=false -Dsession=enabled -Dxcb-errors=disabled -Dlibliftoff=disabled \
    -Dcolor-management=disabled -Drenderers=gles2 -Dbackends=drm,libinput \
    -Dallocators=gbm

# json-c (meson) — sway's meson requires it. All json-c 0.19 options are BOOLEANS
# (verified against json-c-0.19/meson_options.txt); there are no tests/docs options.
#
# json-c 0.19's MESON build installs no pkg-config file: it ships json-c.pc.in for
# the autotools/CMake paths and satisfies consumers via meson.override_dependency(),
# which only helps subprojects. An external meson consumer (sway) calling
# dependency('json-c') therefore fails with "not found (tried pkg-config)".
# Generate the .pc from upstream's own template so sway can find it.
meson_ json-c 0.19 json-c-0.19.tar.gz glibc json-c-0.19
if want json-c; then
# json-c 0.19's meson install_headers() list is INCOMPLETE: it omits json_patch.h and
# json_pointer.h (both #included by the installed json.h), plus the *_compat.h
# portability headers. A consumer such as sway therefore dies with
#   /usr/include/json.h:29:10: fatal error: json_patch.h: No such file or directory
# Install the full public header set from the source tree to close the gap.
for h in json_patch.h json_pointer.h json_object_private.h json_pointer_private.h \
         math_compat.h random_seed.h snprintf_compat.h strdup_compat.h \
         strerror_override.h vasprintf_compat.h; do
    [ -f "/build/json-c-0.19/$h" ] && cp -a "/build/json-c-0.19/$h" /usr/include/
done
mkdir -p /usr/lib64/pkgconfig
cat > /usr/lib64/pkgconfig/json-c.pc <<'PCEOF'
prefix=/usr
exec_prefix=${prefix}
libdir=${prefix}/lib64
includedir=${prefix}/include

Name: json-c
Description: A JSON implementation in C
Version: 0.19
Requires:
Libs: -L${libdir} -ljson-c
Cflags: -I${includedir} -I${includedir}/json-c
PCEOF
fi

# sway (meson) — i3-compatible Wayland compositor. Needs pango for swaybar.
# srcdir mismatch: the GitHub archive extracts to sway-1.11
# Option types verified against sway-1.11/meson_options.txt: swaybar, default-wallpaper
# and bash-completions are BOOLEANS; tray and man-pages are FEATURES. swaybar stays ON —
# it is sway's built-in status bar and needs pango, which is the entire point of
# rebuilding cairo with text support.
# sway 1.11 also predates libinput 1.32, which added LIBINPUT_CONFIG_SCROLL_CIRCULAR.
# Its ipc-json.c switch has no `default:` and builds with -Werror=switch. The patch
# reports the new scroll method instead of failing the build.
# xkeyboard-config — XKB keymap/symbol data. Data only, no libraries, but sway
# cannot start without it: xkbcommon compiles a keymap at startup and fails with
# "Failed to add any default include path" / "Failed to compile keysym translation
# XKB keymap" when the rules are absent. Nothing in the build graph points at it
# (it has no headers and no .pc consumers), so it has to be listed explicitly or
# the session dies at the first keymap lookup.
#
# -Dcompat-rules=true is upstream's default and is kept: sway's keymap falls back
# through the compat rules for layouts that only exist in the X11 ruleset.
# -Dnls=false: the .mo catalogues are gettext runtime data that nothing in CLAY
# reads, and they triple the file count for no benefit.
# -Dxorg-rules-symlinks / -Dnon-latin-layouts-list stay off (upstream defaults):
#   the first duplicates the rules tree under an "xorg" name, the second needs
#   xkbcli + PyYAML to generate a CSV that only distro installers consume.
meson_ xkeyboard-config 2.48 xkeyboard-config-2.48.tar.xz glibc xkeyboard-config-2.48 \
    -Dcompat-rules=true -Dxorg-rules-symlinks=false -Dnls=false \
    -Dnon-latin-layouts-list=false

if want sway; then
meson_patch=/sources/sway-libinput-scroll.patch
fi
PKG_CONFIG=etc/sway/config
meson_ sway 1.11 sway-1.11.tar.gz "wlroots,pango,libxkbcommon,seatd,xkeyboard-config" sway-1.11 \
    -Dman-pages=disabled -Dtray=disabled -Dswaybar=true -Ddefault-wallpaper=false \
    -Dbash-completions=false

# swaybg — the wallpaper setter. Separate upstream repo (swaywm/swaybg), NOT part
# of the sway release tarball, so it needs its own pin. It is not optional: a
# sway config containing `output <name> bg <colour|image>` makes sway spawn
# swaybg at startup, and if the binary is missing sway logs
# "failed to execute 'swaybg'" and tears the session down.
#
# Separate package rather than part of sway because it is independently
# released and independently versioned.
#   -Dgdk-pixbuf=disabled: gdk-pixbuf is `auto`, and CLAY does not build it, so
#     this only makes the omission explicit. Consequence: swaybg can paint solid
#     colours but cannot load image files (no JPEG/PNG wallpaper) until Phase 14
#     brings in a gdk-pixbuf or the image loaders.
#   -Dman-pages=disabled: needs scdoc and only produces documentation.
meson_ swaybg 1.2.2 swaybg-1.2.2.tar.xz "wlroots,cairo,wayland,wayland-protocols" swaybg-1.2.2 \
    -Dgdk-pixbuf=disabled -Dman-pages=disabled

# --- foot's build dependencies ---------------------------------------------
# tllist — linked unconditionally by foot; meson, no options.
meson_ tllist 1.1.0 tllist-1.1.0.tar.gz glibc tllist-1.1.0

# scdoc — builds foot's man pages. Plain GNU Makefile, not meson. Only needed when
# foot's 'docs' option is enabled, so it is optional here; kept for completeness.
if want scdoc; then
echo "== pkg: scdoc 1.11.5 =="
cd /build
rm -rf scdoc-1.11.5 && tar --no-same-owner -xJf /sources/scdoc-1.11.5.tar.xz
cd scdoc-1.11.5
# scdoc is a plain GNU Makefile build. Two things it needs that the generic helpers
# do not provide: an explicit CC (its Makefile defaults to `cc`, which is not on the
# chroot PATH), and DESTDIR (NOT the SCDOC_DESTDIR I first assumed — its install
# target is `mkdir -p $(DESTDIR)$(BINDIR) …`).
make CC=gcc PREFIX=/usr >> build.log 2>&1
make CC=gcc PREFIX=/usr DESTDIR="$STAGE/scdoc" install >> build.log 2>&1
# scdoc.pc is generated from the template with $(PREFIX), so it lands under the
# stage correctly; make it discoverable for foot.
mkdir -p "$STAGE/scdoc/usr/lib64/pkgconfig"
cp -a scdoc.pc "$STAGE/scdoc/usr/lib64/pkgconfig/" 2>/dev/null || true
cp -a "$STAGE/scdoc/." /
ldconfig 2>/dev/null || true
printf "scdoc|1.11.5|glibc\n" >> "$BUILT"
fi

# libutf8proc: NOT built. It is CMake-only (no autotools/meson) and CLAY has no cmake,
# but foot declares it OPTIONAL: dependency('libutf8proc',
# required: get_option('grapheme-clustering')). Disabling grapheme-clustering drops the
# dependency; the cost is that foot falls back to code-point (not grapheme-cluster)
# selection. Documented in docs/GUI.md as a known Phase 13 limitation.

# fcft — a font/colour conversion library, linked unconditionally by foot, which
# requires version >= 3.3.1. foot ships it only as subprojects/fcft.wrap (a git
# wrap) that the hermetic chroot cannot download, so we build it ourselves.
# Options verified against fcft-3.3.3/meson_options.txt: svg-backend is a COMBO
# [none, nanosvg]; test-text-shaping and examples are BOOLEANS.
meson_ fcft 3.3.3 fcft-3.3.3.tar.xz glibc fcft-3.3.3 \
    -Dsvg-backend=none -Dsystem-nanosvg=disabled -Dtest-text-shaping=false \
    -Dexamples=false

# foot (meson) — Wayland terminal. NOTE: the Codeberg archive extracts to a bare
# "foot" directory, NOT foot-1.28.0 — verified against the tarball.
# Option types verified against foot/meson_options.txt: tests/themes/ime/fanalyzer are
# BOOLEANS; docs/terminfo/grapheme-clustering are FEATURES. foot has no "wayland-doc".
# deps: tllist + fcft are foot's own hard requirements; libutf8proc is avoided by
# disabling grapheme-clustering (see the note above on that package).
# -Dterminfo=disabled, not enabled: foot installs terminfo entries for its own terminal
# types, and ncurses already ships them. Measured: ncurses-6.5 contains
# usr/share/terminfo/f/{foot,foot+base,foot-direct} and foot-1.28.0 contains
# usr/share/terminfo/f/{foot,foot-direct} -- the same upstream descriptions, compiled by a
# different tic, so the bytes differ and mkunion's ownership gate correctly refuses the pair:
#
#     FAIL mkunion: path(s) claimed by more than one package:
#          ./usr/share/terminfo/f/foot-direct  <-  foot-1.28.0-x86_64, ncurses-6.5-x86_64
#
# ncurses is the terminfo owner in this tree -- it ships 2912 entries, foot ships two of them
# -- so foot is where the duplication is stopped. foot still runs: the terminfo database it
# needs is the one ncurses provides.
meson_ foot 1.28.0 foot-1.28.0.tar.gz \
    "wayland,libxkbcommon,freetype,fontconfig,tllist,fcft" foot \
    -Dtests=false -Ddocs=disabled -Dthemes=false -Dime=false \
    -Dterminfo=disabled -Dgrapheme-clustering=disabled -Dutmp-backend=none

# mako (notification daemon) — DEFERRED, not built.
#
# mako's meson hard-requires an sd-bus provider:
#     sdbus = dependency('libsystemd', 'libelogind', 'basu')
# and fails with "Dependency \"basu\" not found" when none is present. CLAY has no
# systemd and uses seatd (not elogind), so basu is the only viable provider — and
# basu's sole upstream is gitlab.freedesktop.org, which sits behind the Anubis
# anti-bot wall that also blocked hwdata (worked around via the Debian source pool)
# and bemenu. basu is NOT packaged in any reachable suite, so it cannot be pinned.
#
# Consequence: CLAY ships no notification daemon in Phase 13. sway/foot/pango/cairo
# are unaffected — mako is a leaf utility. To enable it later, pin basu and restore
# the meson_ block below; no other change is needed.
#
# meson_ mako 1.11.0 mako-1.11.0.tar.gz "wayland,pango" mako-1.11.0 \
#     -Dman-pages=disabled -Dicons=disabled -Dzsh-completions=false \
#     -Dbash-completions=false -Dfish-completions=false

# mesa (meson) — gallium virgl+swrast; no vulkan/glx; egl+gbm+wayland platform
# glibc 2.38+ provides native C11 <threads.h>; the patch teaches Mesa's
# meson.build to select it, avoiding the bundled once_flag/call_once conflict.
#
# Phase 15 Step 1: -Dllvm=enabled turns on llvmpipe. `gallium-drivers=swrast` needs
# no edit -- llvmpipe is one of the drivers the swrast target builds, so enabling
# LLVM is all it takes. Before this the only software GL driver present was
# softpipe, on which wlroots' GLES2 renderer segfaults at start-up (sway exits 139 a
# few seconds in, after creating wayland-1), which is why WLR_RENDERER was pinned
# to pixman.
#
# Both of these are FEATURE options -- type feature, so they take
# enabled/disabled/auto and REJECT true/false outright with
#     Value "true" (of type "string") for option "llvm" is not one of the choices
# Verified against this mesa's own meson_options.txt rather than assumed.
#
# -Dshared-llvm=enabled is stated explicitly instead of left at its auto default.
# It matters because meson.build computes `static: not _shared_llvm`, and a feature
# of auto is truthy, so the default resolves to linking LLVM SHARED. Being explicit
# removes the dependency on that reasoning continuing to hold.
#
# RTTI: mesa reads the builtin meson option cpp_rtti (default TRUE) and compares it
# against llvm-config --has-rtti, then hard-fails on a mismatch (meson.build:1757):
#     "LLVM was built without RTTI, so Mesa must also disable RTTI. Use an LLVM
#      built with LLVM_ENABLE_RTTI or add cpp_rtti=false."
# LLVM's own default is OFF, so the two defaults disagree and neither can link. The
# llvm build sets LLVM_ENABLE_RTTI=ON; verified afterwards, llvm-config --has-rtti
# reports YES. The alternative (-Dcpp-rtti=false) was rejected: mesa's C++ is
# compiled with RTTI by default, so a non-RTTI LLVM would be an ABI mismatch.
if want mesa; then
meson_patch=/sources/mesa-glibc238-threads.patch
meson_ mesa 23.3.6 mesa-23.3.6.tar.xz "libdrm,libglvnd,llvm,wayland,wayland-protocols" mesa-23.3.6 \
    -Dgallium-drivers=virgl,swrast \
    -Dvulkan-drivers= \
    -Dllvm=enabled \
    -Dshared-llvm=enabled \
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

# --- Phase 14: D-Bus (system + session bus, no systemd) -----------------------
# Order matters: every one of these is a build- or run-time prerequisite of the
# next, and the chroot is hermetic (no wrap downloads), so each has to be a real
# pinned package.
#
# The bus itself is dbus-broker. It cannot start itself -- it is a pure message
# bus with no ability to create a socket -- and the shipped dbus-broker-launch
# needs systemd for two things we replace:
#   * sd_listen_fds() for socket activation  -> clay-busd (in-tree) emulates the
#     LISTEN_FDS/LISTEN_PID convention, so the upstream launcher runs unmodified.
#   * the journald log and a systemd Subscribe -> both made optional by
#     sources/dbus-broker-optional-journal.patch.
# See src/clay-busd/clay-busd.c for the full rationale.

# libcap -- systemd's meson.build has an unconditional `error()` when
# sys/capability.h is missing (meson.build:761), and there is no option to skip
# it. Plain hand-written Makefile, not autotools: it ships no ./configure.
if want libcap; then
echo "== pkg: libcap 2.78 =="
cd /build
unpack libcap-2.78.tar.xz
cd libcap-2.78
# GOLANG=no skips the Go tools; PAM_CAP=no skips the PAM module (CLAY has no PAM).
# SHARED=yes is what puts capability syscalls in libcap instead of the kernel.
make prefix=/usr lib=lib64 INCLUDE=/usr/include GOLANG=no PAM_CAP=no SHARED=yes -j "$jobs" \
    > make.log 2>&1
make prefix=/usr lib=lib64 INCLUDE=/usr/include GOLANG=no PAM_CAP=no SHARED=yes \
    install DESTDIR="$STAGE/libcap" > install.log 2>&1
[ -e "$STAGE/libcap/usr/lib64/libcap.so" ] \
    || { echo "FAIL: libcap shared library missing" >&2; exit 1; }
[ -e "$STAGE/libcap/usr/include/sys/capability.h" ] \
    || { echo "FAIL: libcap headers missing (systemd requires them)" >&2; exit 1; }
cp -a "$STAGE/libcap/." /
ldconfig 2>/dev/null || true
printf "libcap|2.78|glibc\n" >> "$BUILT"
fi

# The bus1 "c-util" chain. dbus-broker declares all seven as meson wrap-git
# subprojects, which cannot work here (meson would try to download them and the
# chroot has no network), so they are real packages. They are tiny header-heavy
# C libraries and the build order is a DAG: cstdaux and cutf8 are leaves.
if want cstdaux; then
meson_ cstdaux 1.6.0 cutil-c-stdaux-v1.6.0.tar.gz glibc c-stdaux-1.6.0 \
    -Dversion-scripts=auto
fi
if want cutf8; then
meson_ cutf8 1.1.0 cutil-c-utf8-v1.1.0.tar.gz "glibc,cstdaux" c-utf8-1.1.0
fi
if want clist; then
meson_ clist 3.1.0 cutil-c-list-v3.1.0.tar.gz "glibc,cstdaux,cutf8" c-list-3.1.0
fi
if want crbtree; then
meson_ crbtree 3.2.0 cutil-c-rbtree-v3.2.0.tar.gz "glibc,cstdaux" c-rbtree-3.2.0 \
    -Dptrace=false
fi
if want cshquote; then
meson_ cshquote 1.1.0 cutil-c-shquote-v1.1.0.tar.gz "glibc,cstdaux" c-shquote-1.1.0 \
    -Dreference-test=false
fi
if want cini; then
meson_ cini 1.1.0 cutil-c-ini-v1.1.0.tar.gz "glibc,cstdaux,cutf8,clist,crbtree" c-ini-1.1.0
fi
if want cdvar; then
meson_ cdvar 1.2.0 cutil-c-dvar-v1.2.0.tar.gz "glibc,cstdaux,cutf8" c-dvar-1.2.0
fi

# jinja2 -- a BUILD-ONLY dependency of systemd (it renders units/sysusers/sysctl
# data files). Pure Python, and its own dependency MarkupSafe 3.0.3 is already a
# Phase 13 package. It is a real package rather than a patch that skips it,
# because patching a 16 MB upstream build to omit a dependency is a worse trade
# than building one small pure-Python package.
if want jinja2; then
echo "== pkg: jinja2 3.1.6 (pure Python) =="
cd /build
unpack jinja2-3.1.6.tar.gz
cd jinja2-3.1.6
mkdir -p "$STAGE/jinja2/usr/lib/python3.12/site-packages"
# Same shape as the other pure-Python packages (mako, packaging, pyyaml): copy
# the importable package, not the sdist's build system.
cp -a src/jinja2 "$STAGE/jinja2/usr/lib/python3.12/site-packages/"
cp -a "$STAGE/jinja2/." /
printf "jinja2|3.1.6|python,markupsafe\n" >> "$BUILT"
fi

# sdlib -- the two client libraries CLAY takes out of systemd: libsystemd (which
# is sd-bus, and which both dbus-broker-launch and libpipewire link) and libudev
# (which PipeWire's ALSA backend needs for card enumeration -- see below).
#
# Only the LIBRARIES are packaged: the .so files, their headers, and the .pc
# files (libsystemd.pc, libudev.pc, plus systemd.pc because dbus-broker's meson
# reads systemuidmax from it). systemd's ~200 binaries, units, sysusers and
# tmpfiles are all discarded -- we want client libraries, not an init system.
if want sdlib; then
echo "== pkg: sdlib 257.13 (libsystemd + libudev from systemd) =="
cd /build
unpack systemd-257.13.tar.gz
cd systemd-257.13
# kernel-install and analyze are the only two options that default to true.
meson setup build --prefix=/usr --libdir=/usr/lib64 \
    -Dkernel-install=false -Danalyze=false > configure.log 2>&1
ninja -C build -j "$jobs" > make.log 2>&1
# Install into a scratch root first, then keep ONLY the library surface.
_scratch=/build/sd-scratch
rm -rf "$_scratch"
DESTDIR="$_scratch" ninja -C build install > install.log 2>&1
mkdir -p "$STAGE/sdlib/usr/lib64/pkgconfig" "$STAGE/sdlib/usr/include"
cp -a "$_scratch"/usr/lib64/libsystemd.so* "$STAGE/sdlib/usr/lib64/"
cp -a "$_scratch"/usr/lib64/pkgconfig/libsystemd.pc "$STAGE/sdlib/usr/lib64/pkgconfig/"
cp -a "$_scratch"/usr/include/systemd "$STAGE/sdlib/usr/include/"
# libudev rides along from the same source tree and same build. It is NOT
# optional decoration: PipeWire's ALSA backend only compiles spa/plugins/alsa/
# alsa-udev.c -- the sole source of the `api.alsa.enum.udev` handle -- when
# libudev is found, and WirePlumber's monitors/alsa.lua hardcodes that handle
# with no fallback. Without it the session manager logs "PipeWire's ALSA SPA
# plugin is missing or broken" and sound cards are never enumerated.
#
# CLAY has no udevd, and does not need one: alsa-udev.c uses only libudev's
# sysfs enumeration API (udev_enumerate_*, udev_device_new_from_syspath,
# udev_device_get_property_value), all of which work with no running daemon.
# The netlink udev_monitor_* calls are hotplug-only and simply never fire.
cp -a "$_scratch"/usr/lib64/libudev.so* "$STAGE/sdlib/usr/lib64/"
cp -a "$_scratch"/usr/lib64/pkgconfig/libudev.pc "$STAGE/sdlib/usr/lib64/pkgconfig/"
cp -a "$_scratch"/usr/include/libudev.h "$STAGE/sdlib/usr/include/"
# systemd.pc is generated by src/core and installed under the 'devel' tag, so it
# is not in the scratch tree; take it from the build dir. dbus-broker reads
# `systemuidmax` from it (its meson errors out without the dependency).
cp -a build/src/core/systemd.pc "$STAGE/sdlib/usr/lib64/pkgconfig/"
[ -e "$STAGE/sdlib/usr/lib64/libsystemd.so.0" ] \
    || { echo "FAIL: libsystemd.so not produced" >&2; exit 1; }
[ -e "$STAGE/sdlib/usr/include/systemd/sd-bus.h" ] \
    || { echo "FAIL: sd-bus.h not installed" >&2; exit 1; }
[ -e "$STAGE/sdlib/usr/lib64/libudev.so.1" ] \
    || { echo "FAIL: libudev.so not produced (PipeWire's ALSA enumeration needs it)" >&2; exit 1; }
[ -e "$STAGE/sdlib/usr/lib64/pkgconfig/libudev.pc" ] \
    || { echo "FAIL: libudev.pc not installed" >&2; exit 1; }

    # --- the udev hardware database, from systemd's OWN source tree -----------------
    # libudev opens the hwdb whenever a consumer enumerates devices, and without it:
    #     lsusb:    unable to initialize usb spec
    #     libudev:  Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109
    # The 34 .hwdb text files are right here in the tree already unpacked for this
    # package (systemd-257.13/hwdb.d/, installed by meson.build:2786 subdir('hwdb.d')),
    # so they cost nothing to take and they are the authoritative content rather than a
    # generated approximation.
    #
    # hwdb.bin itself is NOT built here. It is the same class of whole-image index as
    # ld.so.cache, gschemas.compiled, icon-theme.cache and fontconfig's cache: the format
    # belongs to the exact binary that will read it, so it must be compiled by the IMAGE's
    # own udevadm against the STAGED tree. `udevadm hwdb --update --usr` does precisely
    # that and mkunion.sh runs it; compiling it here would bake in a database produced by
    # whatever udevadm happened to be in the build chroot.
    #
    # Verified before being relied on: 34 .hwdb files -> hwdb.bin, 11477601 bytes.
    mkdir -p "$STAGE/sdlib/usr/lib/udev/hwdb.d"
    n_hwdb=0
    for f in hwdb.d/*.hwdb; do
        [ -f "$f" ] || continue
        cp -f "$f" "$STAGE/sdlib/usr/lib/udev/hwdb.d/"
        n_hwdb=$((n_hwdb + 1))
    done
    [ "$n_hwdb" -ge 30 ] \
        || { echo "FAIL: only $n_hwdb .hwdb files in systemd's source (need >= 30)" >&2
             echo "      without them libudev has no database and lsusb aborts" >&2; exit 1; }
    echo "   $n_hwdb .hwdb files staged (hwdb.bin is compiled by mkunion.sh)"
cp -a "$STAGE/sdlib/." /
ldconfig 2>/dev/null || true
printf "sdlib|257.13|glibc,libcap,libxcrypt\n" >> "$BUILT"
fi

# udev -- systemd's device manager, and the reason CLAY can see sound hardware at
# all. Not optional, and not a "nice to have later":
#
# PipeWire's ALSA backend enumerates cards through libudev (spa/plugins/alsa/
# alsa-udev.c, gated on libudev, providing the `api.alsa.enum.udev` handle that
# WirePlumber's monitors/alsa.lua hardcodes), and that code begins with
#
#     if (udev_device_get_property_value(udev_device, "SOUND_INITIALIZED") == NULL)
#             return;
#
# SOUND_INITIALIZED is written by udevd's rules and by nothing else. Without a
# running udevd every sound device is skipped, so a perfectly good ALSA card
# (HDA Intel, with working playback and capture) is invisible to PipeWire and
# the session manager creates no hardware nodes at all. The kernel codec drivers,
# alsa-lib, PipeWire and WirePlumber can all be present and correct and it still
# will not work.
#
# udevd is a mode of udevadm (argv[0] dispatch), which is why the install below
# is a symlink plus the one real binary.
#
# Built from the same systemd source and the same scratch tree as sdlib; the
# build is cached so the second block does not pay for it again.
if want udev; then
echo "== pkg: udev (systemd-udevd from systemd 257.13) =="
cd /build
_sd_scratch=/build/sd-scratch
if [ ! -x "$_sd_scratch/usr/bin/udevadm" ]; then
    rm -rf linux-6.12.110-udevsd
    unpack systemd-257.13.tar.gz
    cd systemd-257.13
    meson setup build --prefix=/usr --libdir=/usr/lib64 \
        -Dkernel-install=false -Danalyze=false > configure.log 2>&1
    ninja -C build -j "$jobs" > make.log 2>&1
    rm -rf "$_sd_scratch"
    DESTDIR="$_sd_scratch" ninja -C build install > install.log 2>&1
    cd /build
fi
rm -rf "$STAGE/udev"
mkdir -p "$STAGE/udev/usr/lib/systemd" "$STAGE/udev/usr/lib/udev/rules.d" \
         "$STAGE/udev/usr/lib64/systemd" "$STAGE/udev/usr/bin" "$STAGE/udev/etc/udev"
cp -a "$_sd_scratch"/usr/bin/udevadm "$STAGE/udev/usr/bin/"
# udevd IS udevadm; the symlink is what selects daemon mode.
ln -sf /usr/bin/udevadm "$STAGE/udev/usr/lib/systemd/systemd-udevd"
# udevadm links systemd's INTERNAL shared library, which lives in a private
# directory and is not part of the libsystemd.so ABI surface. Omitting it gives
# "error while loading shared libraries: libsystemd-shared-257.so", udevd never
# starts, and nothing anywhere reports an error -- the kernel is fine, ALSA shows
# a working card, and the audio stack simply quietly sees no hardware.
cp -a "$_sd_scratch"/usr/lib64/systemd/libsystemd-shared-*.so "$STAGE/udev/usr/lib64/systemd/"
cp -a "$_sd_scratch"/usr/lib/udev/rules.d/*.rules "$STAGE/udev/usr/lib/udev/rules.d/" 2>/dev/null
# Minimal config. The rules are stock; only the knobs are set.
cat > "$STAGE/udev/etc/udev/udev.conf" <<'UDEVEOF'
# CLAY udevd configuration.
#
# Deliberately minimal. The only reason CLAY runs udevd is that PipeWire's ALSA
# backend skips any sound device lacking the SOUND_INITIALIZED property, and
# that property is written by udevd's rules and by nothing else. Device nodes
# themselves come from devtmpfs; this is about the properties audio reads.
udevd_buffer_size = 1024
UDEVEOF
[ -x "$STAGE/udev/usr/bin/udevadm" ] \
    || { echo "FAIL: udevadm not produced" >&2; exit 1; }
[ -L "$STAGE/udev/usr/lib/systemd/systemd-udevd" ] \
    || { echo "FAIL: systemd-udevd symlink missing" >&2; exit 1; }
[ -f "$STAGE/udev/usr/lib/udev/rules.d/50-udev-default.rules" ] \
    || { echo "FAIL: udev rules missing" >&2; exit 1; }
cp -a "$STAGE/udev/." /
printf "udev|257.13|glibc,sdlib\n" >> "$BUILT"
fi

# --- Phase 14: audio ---------------------------------------------------------
# alsa-lib -> pipewire -> wireplumber, plus lua (see below). All four are built
# standalone and verified before entering this driver.

# lua -- WirePlumber's `system-lua` option defaults to false, which would
# subproject() the 5.5.0 wrap from lua.org plus a wrapdb patch. Lua is needed
# even though 0.5 no longer uses Lua for its own configuration: daemon=true
# requires modules=true, and modules builds module-lua-scripting unconditionally.
#
# Two things about this build are not optional and are easy to get wrong:
#   * -fPIC. module-lua-scripting is a SHARED object that links liblua.a; a
#     non-PIC archive fails with "relocation R_X86_64_PC32 against symbol
#     `lua_newstate' can not be used when making a shared object".
#   * -lm must be in Libs, not Libs.private. meson does not consult
#     Libs.private for a non-static dependency(), so hiding it there fails the
#     link with "undefined reference to `pow'".
# Lua ships no .pc file at all, so the driver writes the one WirePlumber's
# dependency('lua5.4') needs -- the same class of defect as hwdata.
if want lua; then
echo "== pkg: lua 5.4.9 (static, -fPIC) =="
cd /build
unpack lua-5.4.9.tar.gz
cd lua-5.4.9
make -C src a MYCFLAGS=-fPIC > lib.log 2>&1
make -C src linux MYCFLAGS=-fPIC > bins.log 2>&1
mkdir -p "$STAGE/lua/usr/include" "$STAGE/lua/usr/lib64/pkgconfig" "$STAGE/lua/usr/bin"
cp src/lua.h src/luaconf.h src/lualib.h src/lauxlib.h src/lua.hpp "$STAGE/lua/usr/include/"
cp src/liblua.a "$STAGE/lua/usr/lib64/"
cp src/lua src/luac "$STAGE/lua/usr/bin/"
cat > "$STAGE/lua/usr/lib64/pkgconfig/lua5.4.pc" <<'PCEOF'
prefix=/usr
exec_prefix=${prefix}
libdir=${exec_prefix}/lib64
includedir=${prefix}/include

Name: Lua
Description: A powerful, efficient, lightweight, embeddable scripting language
Version: 5.4.9
Libs: -L${libdir} -llua -lm
Libs.private: -lm
Cflags: -I${includedir}
PCEOF
# A non-PIC liblua.a would only fail much later, inside WirePlumber's link.
if readelf -r "$STAGE/lua/usr/lib64/liblua.a" 2>/dev/null | grep -q TEXTREL; then
    echo "FAIL: liblua.a is not position-independent" >&2; exit 1
fi
cp -a "$STAGE/lua/." /
ldconfig 2>/dev/null || true
printf "lua|5.4.9|glibc\n" >> "$BUILT"
fi

# alsa-lib -- gives PipeWire's ALSA backend its PCM plugin API. Autotools with
# a pre-generated ./configure. Every flag below was checked in `configure --help`
# first; the defaults are already right, and they are spelled out so a future
# upstream default change cannot silently alter the build.
if want alsalib; then
echo "== pkg: alsa-lib 1.2.16 =="
cd /build
unpack alsa-lib-1.2.16.tar.bz2
cd alsa-lib-1.2.16
./configure --prefix=/usr --libdir=/usr/lib64 \
    --enable-static=no \
    --disable-python \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$STAGE/alsalib" > install.log 2>&1
# alsa-lib >= 1.2 links its PCM plugins INTO libasound.so rather than shipping
# pcm_*.so modules (note _snd_pcm_adpcm_open@@ALSA_0.9 and the internal
# __snd_pcm_*_dlsym_pcm_001 symbols). So an empty plugin directory is correct --
# do not "fix" it by hunting for modules that no longer exist.
[ -e "$STAGE/alsalib/usr/lib64/libasound.so.2" ] \
    || { echo "FAIL: libasound missing" >&2; exit 1; }
[ -e "$STAGE/alsalib/usr/lib64/pkgconfig/alsa.pc" ] \
    || { echo "FAIL: alsa.pc missing" >&2; exit 1; }
[ -e "$STAGE/alsalib/usr/include/alsa/asoundlib.h" ] \
    || { echo "FAIL: ALSA headers missing" >&2; exit 1; }
cp -a "$STAGE/alsalib/." /
ldconfig 2>/dev/null || true
printf "alsalib|1.2.16|glibc\n" >> "$BUILT"
fi

# pipewire -- the audio server. It has 98 meson options and three defaults are
# actively wrong for CLAY, so every one of them is set explicitly:
#   -Dsession-managers=[]  MANDATORY. Defaults to ['wireplumber'], after which
#                          src/daemon/meson.build calls
#                          subproject('wireplumber', required: true), fetching
#                          subprojects/wireplumber.wrap at revision=master from
#                          gitlab.freedesktop.org. CLAY runs the two as separate
#                          processes over D-Bus, which is the actual session
#                          manager protocol; pipewire never links wireplumber.
#   -Dudev=enabled         see the libudev note on the sdlib block: the ALSA
#                          backend's only card-enumeration path is alsa-udev.c.
#   -Dpw-cat=enabled       Phase 15 Step 2. Was disabled from Phase 14 Step 2
#                          because libsndfile was CMake-only and CLAY had no
#                          cmake; cmake 3.31.8 exists now, so libsndfile is
#                          buildable and the block lifts. The gate is exactly
#                          src/tools/meson.build:40 --
#                              if get_option('pw-cat').allowed() and sndfile_dep.found()
#                          -- with sndfile_dep from meson.build:371
#                              dependency('sndfile', version : '>= 1.0.20', required : get_option('sndfile'))
#                          so BOTH options must be enabled, and it is
#                          libsndfile's sndfile.pc that satisfies it.
#   -Dpw-cat-ffmpeg=disabled  kept explicitly (it is the default). The ffmpeg
#                          path in pw-cat needs libavcodec+libavformat+libavutil
#                          (meson.build:350-353) and CLAY has none; this flag
#                          only concerns compressed-audio INPUT, so the plain
#                          WAV/AIFF playback pw-cat is wanted for is unaffected.
if want pipewire; then
meson_ pipewire 1.6.9 pipewire-1.6.9.tar.gz "glibc,sdlib,alsalib,sndfile" \
    pipewire-1.6.9-8fa27cabdc6c0c1350c69c026af5850ef0af1e26 \
    -Dsession-managers=[] \
    -Ddbus=enabled \
    -Dalsa=enabled -Dpipewire-alsa=enabled \
    -Dudev=enabled \
    -Dpw-cat=enabled -Dsndfile=enabled -Dpw-cat-ffmpeg=disabled \
    -Dtests=disabled -Dexamples=disabled -Dinstalled_tests=disabled \
    -Dlibcamera=disabled -Decho-cancel-webrtc=disabled \
    -Dvideoconvert=disabled -Dvideotestsrc=disabled \
    -Dpipewire-jack=disabled -Djack=disabled \
    -Dv4l2=disabled -Dpipewire-v4l2=disabled \
    -Dbluez5=disabled -Dgstreamer=disabled -Dx11=disabled -Dsdl2=disabled \
    -Dx11-xfixes=disabled -Dlv2=disabled -Dvulkan=disabled \
    -Dflatpak=disabled -Dlogind=disabled \
    -Dsystemd-user-service=disabled -Dsystemd-system-service=disabled \
    -Ddocs=disabled -Dman=disabled
fi

# wireplumber -- the session manager. -Dsystem-lua=true is mandatory (the default
# false subprojects Lua from lua.org); daemon/modules/tools already default to
# true but are set explicitly. elogind/systemd are disabled because CLAY has
# neither, and `systemd=auto` would enable itself -- libsystemd IS present --
# and emit unit files for a service manager that does not exist.
if want wireplumber; then
meson_ wireplumber 0.5.17 wireplumber-0.5.17.tar.gz \
    "glibc,lua,pipewire,sdlib" wireplumber-0.5.17-11e501181fb87dc8e72e55156d672109fbad2434 \
    -Dsystem-lua=true \
    -Dmodules=true -Ddaemon=true -Dtools=true \
    -Delogind=disabled -Dsystemd=disabled \
    -Dintrospection=disabled -Ddoc=disabled \
    -Dtests=false -Ddbus-tests=false
fi

# clay-privdrop -- drop root -> the session user WITH its supplementary groups.
# In-tree (like clay-init and clay-busd) because none of the available tools is
# correct: busybox su needs a controlling terminal, busybox chpst -u sets uid and
# gid but NOT groups, /usr/bin/setpriv is a busybox symlink whose applet has no
# --reuid or --init-groups at all, and util-linux's runuser is not installed.
# Supplementary groups are the whole point: the seatd socket is root:input 0770
# and connecting needs write permission on the inode, so without `input`
# membership the compositor gets no seat at all.
if want clay-privdrop; then
echo "== pkg: clay-privdrop 1.0 (in-tree source, no tarball) =="
rm -rf "$STAGE/clay-privdrop"
mkdir -p "$STAGE/clay-privdrop/usr/bin"
gcc -O2 -Wall -Wextra -o "$STAGE/clay-privdrop/usr/bin/clay-privdrop" \
    /src/clay-privdrop/clay-privdrop.c > clay-privdrop-build.log 2>&1 \
    || { echo "FAIL: clay-privdrop compile — see clay-privdrop-build.log" >&2; exit 1; }
[ -x "$STAGE/clay-privdrop/usr/bin/clay-privdrop" ] \
    || { echo "FAIL: clay-privdrop not executable" >&2; exit 1; }
cp -a "$STAGE/clay-privdrop/." /
printf "clay-privdrop|1.0|\n" >> "$BUILT"
fi

# --- Phase 14 Step 3: portals --------------------------------------------------
# Five of these seven packages are hard BUILD dependencies rather than
# dependencies of the feature, and three are not optional in any sense. See
# docs/versions.md for the per-package justification; the short version:
#   inih       dependency('inih') with no `required:` override
#   jsonglib   declared at meson.build:103 and referenced by NOTHING -- a dead
#              hard dependency upstream. Still must exist or configure fails.
#   fuse3      subdir('document-portal') is unconditional and links fuse3
#   gdkpixbuf  builds xdg-desktop-portal-validate-icon, which is install: true
#   bubblewrap find_program('bwrap', required: <linux is always true>)
# Option names, types and values below were read from each package's own
# meson_options.txt before the first build; do not guess them.

# inih r62 -- a single .c/.h INI parser, not in the Debian pool at all, hence
# the GitHub tag archive. Generates inih.pc, which is exactly the name
# xdg-desktop-portal-wlr asks for. Defaults are already right for a library-only
# build; -Dtests=false because the test binary links nothing CLAY needs.
meson_ inih r62 inih-r62.tar.gz "" inih-r62 -Dtests=false

# bubblewrap 0.12.0 -- needed only so xdg-desktop-portal's find_program() finds
# bwrap; used solely to record sandbox info in the icon validator. CLAY has no
# SELinux, so -Dselinux=disabled, and the completions/man are dead weight.
# NOTE the tag is "v0.12.0" upstream even though the version string is 0.12.0;
# the tarball in sources/ is the renamed v-prefixed tag archive.
meson_ bubblewrap 0.12.0 bubblewrap-0.12.0.tar.gz "" bubblewrap-0.12.0 \
    -Dselinux=disabled -Dman=disabled -Dtests=false \
    -Dbash_completion=disabled -Dzsh_completion=disabled

# fuse3 3.17.2 -- libfuse3 proper, for the Document portal's FUSE mount.
# `utils` builds fusermount3, which the mount needs at RUNTIME, so it stays on.
# useroot=true is what installs fusermount3 setuid root; without it an
# unprivileged Document portal cannot mount anything. No subprojects/ directory
# in 3.17.2, so nothing is downloaded (ll-headers and libmyxml are vendored).
# meson_patch drops upstream's static /dev/fuse device node, which cannot be
# mknod-ed inside a user namespace and is redundant under devtmpfs anyway.
if want fuse3; then
meson_patch=/sources/fuse3-no-static-dev-fuse.patch
fi
meson_ fuse3 3.17.2 fuse-3.17.2.tar.gz "" libfuse-fuse-3.17.2 \
    -Dexamples=false -Dtests=false -Duseroot=true -Ddisable-mtab=false

# gdkpixbuf 2.44.8 -- for the portal's validate-icon helper.
# -Dgio_sniffing=false is the load-bearing one: with it on, meson requires
# dependency('shared-mime-info') (i.e. a whole extra package for
# update-mime-database) purely to populate the MIME cache. libpng we already
# have from Phase 14 audio, so the PNG loader is worth enabling; jpeg/tiff/gif
# are not built and are therefore disabled rather than left to `auto`.
# `glycin` is 2.44's new sandboxed image loader and is disabled: it wants
# glycin-2 plus a flatpak/snap sandbox that CLAY has no use for.
meson_ gdkpixbuf 2.44.8 gdk-pixbuf-2.44.8.tar.xz "glib" gdk-pixbuf-2.44.8 \
    -Dpng=enabled -Djpeg=disabled -Dtiff=disabled -Dgif=disabled \
    -Dglycin=disabled -Dandroid=disabled -Dothers=disabled \
    -Dthumbnailer=disabled -Dgio_sniffing=false -Dintrospection=disabled \
    -Ddocumentation=false -Dgtk_doc=false -Dman=false -Dtests=false \
    -Dinstalled_tests=false -Drelocatable=false -Dnative_windows_loaders=false

# jsonglib 1.10.8 -- required by xdg-desktop-portal and used by it not at all.
# NOTE the value vocabulary: introspection/documentation/gtk_doc/nls are FEATURE
# options here, so they take enabled|disabled|auto and reject "false" outright
# with 'Value "false" (of type "string") for option "documentation" is not one of
# the choices'. man/tests/installed_tests are plain booleans and do take false.
# The two look identical in meson_options.txt next to each other, which is why
# this is worth stating: check the TYPE per option, not the convention.
meson_ jsonglib 1.10.8 json-glib-1.10.8.tar.xz "glib" json-glib-1.10.8 \
    -Dintrospection=disabled -Ddocumentation=disabled -Dgtk_doc=disabled \
    -Dman=false -Dtests=false -Dinstalled_tests=false -Dnls=disabled

# xdgportal 1.16.0 -- the frontend. Owns org.freedesktop.portal.Desktop, the only
# name a client ever talks to.
#   -Dpipewire=enabled  ScreenCast/Screenshot stream into the session's
#                       PipeWire, which Phase 14 audio provides. `auto` would
#                       find it, but the dependency is load-bearing and should
#                       not depend on probe order.
#   -Dsystemd=disabled  no systemd, and CLAY's sdlib ships no user units.
#   -Dlibportal=disabled and -Dgeoclue=disabled: neither package exists here and
#                       both are pure additions with no consumer in CLAY.
#   -Dflatpak=disabled comes from the meson_patch below, not from upstream: 1.16.0
#                       has no such option and hard-requires flatpak on Linux.
#   dbus-service-dir: the .service activation file. dbus-broker honours it, so
#                       D-Bus activation works even though we also start the
#                       daemon explicitly from clay-session-user.
if want xdgportal; then
meson_patch=/sources/xdgportal-flatpak-optional.patch
fi
meson_ xdgportal 1.16.0 xdg-desktop-portal-1.16.0.tar.xz \
    "glib,fuse3,gdkpixbuf,jsonglib,pipewire" xdg-desktop-portal-1.16.0 \
    -Dflatpak=disabled -Dlibportal=disabled -Dgeoclue=disabled \
    -Dpipewire=enabled -Dsystemd=disabled -Ddocbook-docs=disabled \
    -Dinstalled-tests=false -Ddbus-service-dir=/usr/share/dbus-1/services

# xdgportalwlr 0.8.4 -- the Wayland backend (ScreenCast, Screenshot, OpenURI).
#   -Dsd-bus-provider=libsystemd  The `auto` default probes libsystemd,
#       libelogind, basu in order and would land on libsystemd by elimination.
#       Stating it makes the choice explicit; CLAY has no elogind and does not
#       want basu (sole upstream is Anubis-walled).
#   -Dman-pages=disabled drops the scdoc dependency, which is
#       `dependency('scdoc', required: get_option('man-pages'))`.
#   gbm and libdrm come from Mesa and libdrm; libpipewire-0.3 >= 0.3.62 from
#   Phase 14 audio. NO wlroots dependency: this is a Wayland *client* and only
#   the client half of the screencopy protocol is compiled in.
meson_ xdgportalwlr 0.8.4 xdg-desktop-portal-wlr-0.8.4.tar.xz \
    "inih,libdrm,mesa,pipewire,wayland,wayland-protocols,sdlib" \
    xdg-desktop-portal-wlr-0.8.4 \
    -Dsd-bus-provider=libsystemd -Dsystemd=disabled -Dman-pages=disabled

# --- Phase 15 Step 2: GTK3, the gtk portal backend, and pw-cat -----------------
# Order matters and it is a real dependency chain, not a preference:
#   cairo (rebuild)  ->  gtk3        because GTK3 requires cairo-gobject
#   graphene         ->  gtk3        the only package GTK3 actually adds
#   sndfile          ->  pipewire    pw-cat's gate is sndfile_dep.found()
#   gtk3             ->  xdpportalgtk
#   wlr portal (Phase 14) + xdpportalgtk -> portal.Screenshot becomes available
#
# The last line is the point of the whole step. xdg-desktop-portal exports
# portal.Screenshot only if it finds BOTH an impl.portal.Access and an
# impl.portal.Screenshot backend (src/xdg-desktop-portal.c:281-289):
#     implementation  = find_portal_implementation ("org.freedesktop.impl.portal.Access");
#     implementation2 = find_portal_implementation ("org.freedesktop.impl.portal.Screenshot");
#     if (implementation != NULL && implementation2 != NULL)
#         export_portal_implementation (connection, screenshot_create (...));
# wlr.portal provides Screenshot but NOT Access, and no CLAY backend did, so the
# interface was never exported at all. xdg-desktop-portal-gtk provides exactly the
# missing half -- its data/gtk.portal.in lists
# org.freedesktop.impl.portal.Access -- and that is why this package, and not some
# other portal, is the one to add.

# gettext 0.23.1 (autotools) -- for msgfmt, required by xdg-desktop-portal-gtk.
# i18n.merge_file(type: 'desktop') resolves to msgfmt at CONFIGURE time and meson
# offers no way to skip it, so without this xdg-desktop-portal-gtk aborts with
#   data/meson.build:82:5: ERROR: Program 'msgfmt' not found or not executable
# The alternative -- patching the translation merge out of every GNOME package
# that wants one -- loses i18n and needs maintaining. msgfmt is also the most
# commonly absent build tool in a from-scratch distro, so this unblocks the class
# of problem and not just this instance.
#
# The language/tool switches are the standard minimisation for a distro that is
# English-only: no Java, C# or Emacs runtimes, and --disable-nls stops gettext
# internationalising ITSELF, which would otherwise want /usr/share/locale to exist
# before anything else can run. iconv is not a dependency: on glibc it is in libc.
# The tarball ships a pre-generated configure, so no autotools are required.
if want gettext; then
echo "== pkg: gettext 0.23.1 =="
gstage=$STAGE/gettext
rm -rf "$gstage"
cd /build
unpack gettext-0.23.1.tar.xz
cd gettext-0.23.1 && rm -rf build && mkdir build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 \
    --disable-java --disable-csharp --without-emacs --disable-nls \
    --disable-silent-rules > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$gstage" > install.log 2>&1
cp -a "$gstage/." /
ldconfig 2>/dev/null || true
printf "gettext|0.23.1|glibc\n" >> "$BUILT"
fi

# --- Phase 15 Step 3: GCC's bignum libraries, and the icon theme ----------------
#
# The image shipped a gcc whose compiler proper could not start. `cc1` was missing
# THREE libraries, not one, read from the binary's own DT_NEEDED:
#     libgmp.so.10   MISSING      libmpc.so.3   MISSING      libmpfr.so.6   MISSING
# and the only symptom was
#     cc1: error while loading shared libraries: libmpc.so.3: cannot open shared
#     object file: No such file or directory
# because libmpc is alphabetically first among the three that the loader names in
# its error -- which is exactly why "package mpc" looks like the whole answer and is
# not. mpc is built ON gmp and mpfr; installing it alone still leaves cc1 unable to
# load, and would leave libmpc.so.3 itself failing on its own dependencies.
#
# Three build systems in one chain, and the chroot has NO autotools -- autoconf,
# automake, autoreconf and libtoolize are all absent -- so a tarball without a
# pre-generated `configure` is unbuildable. Which is why the three blocks below are
# deliberately not uniform.

# gmp 6.3.0 (autotools, IN-TREE) -- cannot use auto(): GMP requires the build
# directory to be the source directory. That is not a stylistic choice, it is a
# documented limitation of GMP's build system, and it is the one package here that
# has to be written out longhand.
#   --enable-cxx=no   the C++ bindings are libgmpxx/libmpcxx; the kernel of GMP is
#                     plain C and cc1 only needs libgmp. This is the largest single
#                     build-time saving in the chain and costs nothing here.
#   --disable-static  GMP builds a static libgmp.a for internal use; there is no
#                     reason for CLAY to ship it.
#   --disable-assembly would shrink the tarball's build but would cost real
#   multi-precision performance for the one thing this library is for, so assembly
#   stays on (it is auto-detected, including the 6x64 asm).
# --enable-fat is off, so libgmp.so only carries the generic mpn_* and a thin
# dispatch layer.
if want gmp; then
echo "== pkg: gmp 6.3.0 =="
gstage=$STAGE/gmp
rm -rf "$gstage"
cd /build
unpack gmp-6.3.0.tar.xz
cd gmp-6.3.0 && rm -rf build
# In-tree: GMP does not support a separate build directory.
./configure --prefix=/usr --libdir=/usr/lib64 \
    --enable-cxx=no --disable-static --enable-fat=no > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$gstage" > install.log 2>&1
cp -a "$gstage/." /
ldconfig 2>/dev/null || true
printf "gmp|6.3.0|glibc\n" >> "$BUILT"
fi

# mpfr 4.2.2 (autotools) -- VPATH-capable, so the driver's out-of-tree auto() fits.
#   --disable-static  nothing links libmpfr.a in CLAY; the .so is what cc1 needs.
#   --with-gmp         left unforced on purpose. mpfr searches for GMP in the
#                      default library path, and gmp is live-installed into the
#                      chroot root by the block above, so naming an explicit path
#                      would only hard-code something that is already correct.
#   --enable-quad / --with-mini-gmp stay off: both are 128-bit entry points that
#                      nothing in a C compiler uses.
# CLAY_LIVE IS required for mpfr, and the reason is not about mpfr's own configure --
# it is about cc1. See the mpc block below for the full account; mpfr and mpc are the
# two libraries GCC's compiler proper dlopen()s, so if they are staged but not
# live-installed then the chroot's own cc1 cannot start, and nothing that follows can
# be built. The chroot is supposed to be a faithful prefix of the image; without this
# it silently is not.
CLAY_LIVE=mpfr
# mpfr-4.2.2.tar.xz, not .tar.gz: that is the filename the pin declares (versions.md row
# `mpfr | 4.2.2 | mpfr-4.2.2.tar.xz`) and the only one fetch-sources.sh ever fetched. The
# .gz here was a typo that no run had hit before, because nothing had built mpfr since this
# block was added; unpack()'s fail-closed hash guard caught it ("refusing to consume an
# unidentified source") rather than a tar error 40 lines later.
auto mpfr 4.2.2 mpfr-4.2.2.tar.xz gmp \
    --disable-static
CLAY_LIVE=

# mpc 1.3.1 (autotools) -- NOT the current 0.35, deliberately.
# mpc 0.35 moved to Meson and its meson.build:78 requests libmpdclient
# unconditionally, with a wrap fallback and no option to disable it:
#     ERROR: Subproject libmpdclient is buildable: NO
#     meson.build:78:19: ERROR: Git program not found, cannot download libmpdclient.wrap via git.
# That is a Music Player Daemon client library, being dragged unconditionally into
# a C compiler's bignum layer. There is no flag to turn it off, and no git in the
# chroot to fetch the wrap. Rather than patch the package or adopt that dependency,
# take the version that builds cleanly -- the same call that chose cmake 3.31.8 over
# 4.x. mpc 1.3.1 is autotools with a pre-generated configure, mentions
# libmpdclient nowhere, and its -version-info 6:1:3 still yields libmpc.so.3, the
# soname cc1 already records.
#   --disable-static  the .so is what cc1 needs; libmpc.a has no user in CLAY.
#   --with-gmp / --with-mpfr  left unforced: both are live-installed in the chroot
#   root by the two blocks above and are found on the default library path, and
#   naming explicit paths would hard-code something already correct.
# mpc is a GNU package and is not in Debian's pool (which only has the Meson-era
# 0.33-0.35), so the pin points at ftp.gnu.org/gnu/mpc.
# CLAY_LIVE is required here for the same reason, and the reason is worth stating in
# full because it is the whole reason this step existed.
#
# cc1 -- GCC's actual compiler, as opposed to the gcc driver -- links libgmp, libmpc
# and libmpfr, and the image shipped none of them. So the CHROOT had the same hole: if
# mpfr and mpc are merely staged and packed, the chroot's own cc1 cannot load and no
# package can be built at all. The chroot in fact had a hand-dropped mpc 1.4.1 in
# /usr/lib -- dated two phases before this step, and invisible, since /rootfs/ is
# git-ignored and verify-repo only guards two directories under it -- which had been
# quietly satisfying the loader and hiding the gap. That stray was removed; these two
# CLAY_LIVE settings are the real fix, because they make the chroot match the image
# instead of depending on a file nobody was tracking.
#
# mpc 1.3.1 installs no pkg-config file at all, so `pkg-config mpc` correctly reports
# nothing in the chroot. That is not a gap to paper over: a program using mpc links
# -lmpc, and mpc.h is on the default include path.
CLAY_LIVE=mpc
auto mpc 1.3.1 mpc-1.3.1.tar.gz gmp,mpfr \
    --disable-static
CLAY_LIVE=

# adwaita-icon-theme 51.0 (meson) -- CLAY's icon theme, and the first package that
# makes a GTK application look like anything at all; until now the image had icon
# directories with no theme in them.
# NO -D FLAGS: this tarball has no meson_options.txt at all, so there is nothing to
# set and anything passed would be rejected as an unknown option.
#
# The build finds GTK's cache tool itself and runs it as an install script:
#     find_program('gtk4-update-icon-cache', 'gtk-update-icon-cache', required: true)
#     meson.add_install_script(..., skip_if_destdir: true)
# which is the hard reason this package must come AFTER gtk3 -- gtk4's tool is tried
# first and CLAY has none, so gtk3's is the one that satisfies required:true.
#
# `skip_if_destdir: true` means the icon cache is NOT built during a staging
# install. That is upstream being deliberate rather than buggy, and it is a
# different mechanism from Step 2's gnome.post_install (which wrote to the wrong
# tree); the consequence is the same, so the cache is generated in mkunion.sh next to
# the GSettings schema compile. Left to the package it would mean every icon lookup
# scanning directories, which is exactly the slowness icon caches exist to avoid.
meson_ adwaita-icon-theme 51.0 adwaita-icon-theme-51.0.tar.xz "gtk3" adwaita-icon-theme-51.0

# hicolor-icon-theme 0.18 (meson) -- the icon stack's other half, and it is a
# separate package for a reason: it was split out of adwaita-icon-theme years ago.
# adwaita's index.theme says `Inherits=AdwaitaLegacy,hicolor`, so without this a
# lookup that walks out of Adwaita lands in an empty hicolor and GTK 3.24 says so:
#     Gtk-WARNING **: Could not find the icon 'emblem-ok'. The 'hicolor' theme
#     was not found either, perhaps you need to install it.
# That is only visible from a running GTK program; 4 of the 6 probe icons resolve
# either way, so nothing looks broken from the outside.
# Meson since 0.17, and like adwaita it has no meson_options.txt -- so no -D flags.
meson_ hicolor-icon-theme 0.18 hicolor-icon-theme-0.18.tar.xz glib hicolor-icon-theme-0.18

# --- flex and bison: the missing build tools behind a broken `ar` ------------------
#
# Both were already in the chroot, both were UNTRACKED, and that is the whole story
# of how the image ended up with a dead `ar` and `ranlib`.
#
# binutils' generated Makefile is explicit about the dependency:
#     529: LEXLIB = -lfl
#     815: ar_LDADD = $(BFDLIB) $(LIBIBERTY) $(LEXLIB) $(LIBINTL)
# `ar` parses archives with a flex scanner (arlex.l), so -lfl is real. The build
# satisfied it from a /usr/lib/libfl.so.2 that no package owned, so binutils built
# and packaged cleanly and produced a binary that needs a library the image does not
# have. ld.so still tries to load it even though `ar` imports no fl symbol at all
# (objdump -T shows only fflush, because flex's runtime was inlined), so ar and
# ranlib are dead in the image.
#
# This is the SAME class as gcc before Phase 15 Step 3 made it live-install: a build
# environment that is a strict superset of the image hides defects instead of causing
# them. flex and bison are also required by the autotools chain added above --
# automake invokes aclocal, which runs m4 over .m4 files, and autoreconf runs flex and
# bison over any .l/.y in the tree. A toolchain that can bootstrap one autotools
# package but not the next is not a toolchain.
#
# CLAY_LIVE on both, required: the next package that needs them runs autoreconf or
# aclocal in a later invocation.
CLAY_LIVE=flex
auto flex 2.6.4 flex-2.6.4.tar.gz "m4,bison" --disable-bootstrap
CLAY_LIVE=

# bison 3.8.2. No --enable-... flags: flex's --disable-bootstrap and bison's defaults
# are what the chroot already had working, and this block exists to make an
# already-working toolchain reproducible, not to change it.
#
# Asserted by NAME rather than by count, because the specific file that matters is
# libfl.so.2: it is what binutils' ar and ranlib record as NEEDED, and its absence is
# the defect that motivated this block. flex suffixes it libfl.so.2 exactly because it
# is a distinct SONAME from libfl.so.1, and getting the number wrong is a silent
# miss -- the build succeeds and ar is still broken.
CLAY_LIVE=bison
auto bison 3.8.2 bison-3.8.2.tar.xz m4
CLAY_LIVE=
# EVERY check here is gated on `want`, because these blocks are also built
# individually with CLAY_PKGS=<name> and an ungated assertion then fails on a build
# that was correct:
#     FATAL: bison built but its stage has no usr/bin/bison     <- CLAY_PKGS=flex
#     FATAL: flex built but its stage has no libfl.so.2         <- CLAY_PKGS=bison
# An assertion that can fail for a reason of its own is worse than no assertion,
# because it is indistinguishable from a finding.
#
# The libfl check looks in both libdirs rather than assuming one, and it never expands
# $name: that is not set at driver scope, so the first version of this asserted
# "$STAGE/$name/usr/lib64/libfl.so.2", which became "$STAGE//usr/lib64/..." and
# reported a missing file against a build that had produced it correctly. flex does
# install it to /usr/lib64 (its configure gets --libdir=/usr/lib64 from auto()).
if want flex; then
    for l in usr/lib64/libfl.so.2 usr/lib/libfl.so.2; do
        if [ -e "$STAGE/flex/$l" ]; then found_libfl=$l; break; fi
    done
    if [ -z "${found_libfl:-}" ]; then
        echo "FATAL: flex built but its stage has no libfl.so.2" >&2
        echo "       binutils' ar records NEEDED libfl.so.2, so without it ar and" >&2
        echo "       ranlib are dead binaries in the image." >&2
        find "$STAGE/flex" -name 'libfl*' >&2 2>/dev/null
        exit 1
    fi
    [ -x "$STAGE/flex/usr/bin/flex" ] || {
        echo "FATAL: flex built but its stage has no usr/bin/flex" >&2; exit 1; }
    echo "   flex ships the libfl that binutils' ar NEEDS: $found_libfl"
    found_libfl=
fi
if want bison; then
    [ -x "$STAGE/bison/usr/bin/bison" ] || {
        echo "FATAL: bison built but its stage has no usr/bin/bison" >&2
        find "$STAGE/bison" -name 'bison*' >&2 2>/dev/null; exit 1; }
    echo "   bison binary staged"
fi

# --- Phase 16 Step 2: autotools, htop, and the font cache -------------------------
#
# `foot`, `fontconfig`, `freetype` and `dejavufonts` are all ALREADY built, from
# Phase 2 and Phase 12. What was missing was a process monitor, and htop turned out
# to need something more fundamental first.

# autoconf 2.73 and automake 1.19 (autotools) -- because htop 3.5.3 ships
# configure.ac and autogen.sh and NO configure, and neither 3.4.1 nor 3.2.2 from
# the pool differs, because Debian's *.orig.tar.gz IS the upstream git tree.
# Upstream's own GitHub archive has no configure either, so there is no tarball of
# htop that builds without an autotools implementation.
#
# This is the same call as gettext's msgfmt in Phase 15 Step 2: a standard build
# tool whose absence blocks a CLASS of packages rather than one instance, so it is
# built once. autoconf and automake between them unblock htop plus a long tail of
# autotools tarballs that forget to ship a generated configure.
#
# m4 1.4.19, perl 5.44 and gawk 5.3.2 are already in the image, so neither needs
# anything fetched. libtool is NOT needed: htop uses AC_PROG_CC and AC_PROG_RANLIB
# and no libtool macros.
#
# CLAY_LIVE on BOTH, and it is required: htop's build in a later run runs
# `autoreconf`, which is a script autoconf/automake install. Without a live install
# the .pc files and the scripts are in $STAGE only and autoreconf is not found.
CLAY_LIVE=autoconf
auto autoconf 2.73 autoconf-2.73.tar.xz m4
CLAY_LIVE=
# No configure flags at all. The obvious one is wrong: `--add-missing` belongs to
# `autoreconf`, not to automake's own configure, and passing it gives
#     configure: error: unrecognized option: '--add-missing'
# which says nothing about which tool the option belongs to. htop's block below
# already runs `autoreconf -fi`, which is where the missing aux files come from.
CLAY_LIVE=automake
auto automake 1.19 automake-1.19.tar.xz "m4,perl,autoconf"
CLAY_LIVE=

# htop 3.5.3 (autotools, via autoreconf) -- the process monitor.
#
# autotools flags, from htop's own AC_ARG_* list (affinity ancient capabilities
# config curses debug delayacct hwloc openvz os-release pcp proc sensors static
# unicode unwind vserver werror):
#   --disable-capabilities  no libcap; CLAY has none and htop's setuid bits would
#                           be meaningless in a system with no capabilities
#   --disable-systemd       no sd_bus integration: CLAY has sdlib but no systemd
#                           manager to ask, and the D-Bus bits are not what a process
#                           monitor is for
#   --disable-hwloc         no libhwloc; /proc is the only topology source here
#   --disable-sensors       no libsensors, so no temperature or fan meters
#   --disable-werror        a TUI is not a place to turn warnings into failures
#   --disable-internal-affinity  no libaffinity; /proc/PID/status carries affinity
#   --disable-delayacct     no delayacct accounting
#   --enable-unicode        on, and this is the point of the ncursesw split: it
#                           selects the UTF-8 line-drawing set
#   --with-curses=ncursesw  stated explicitly rather than left to htop's search.
#                           htop would find it on its own, but naming it means a
#                           future change to ncursesw.pc cannot silently downgrade
#                           htop to the narrow library, which renders its whole
#                           interface as escapes.
# --enable-linuxproc / proc detection is NOT disabled: the Linux /proc backend is
# the entire reason htop exists, and the default is correct.
if want htop; then
echo "== pkg: htop 3.5.3 =="
hstage=$STAGE/htop
rm -rf "$hstage"
cd /build
unpack htop-3.5.3.tar.gz
cd htop-3.5.3 && rm -rf build
# No pre-generated configure, so it has to be generated. autoreconf -i installs
# the missing aux files (install-sh, missing, compile, depcomp) that Automake
# otherwise refuses to proceed without; without -i the failure is
#   automake: error: cannot open < install-sh: No such file or directory
# which reads as a broken automake rather than a missing helper.
autoreconf -fi > autoreconf.log 2>&1 || {
    echo "FATAL: autoreconf failed; see /build/htop-3.5.3/autoreconf.log" >&2
    tail -20 autoreconf.log >&2
    exit 1
}
[ -x ./configure ] || { echo "FATAL: autoreconf produced no configure" >&2; exit 1; }
mkdir -p build && cd build
../configure --prefix=/usr --libdir=/usr/lib64 \
    --with-curses=ncursesw \
    --disable-capabilities --disable-systemd --disable-hwloc --disable-sensors \
    --disable-werror --disable-internal-affinity --disable-delayacct \
    --enable-unicode > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$hstage" > install.log 2>&1
# Assert the binary AND that it got the WIDE curses. The check is on the BINARY's own
# NEEDED entries, not on a config.h macro, because the binary is what will fail at
# runtime and the macro is one rename away from being misleading: the first version of
# this looked for HAVE_WIDECHAR, which htop does not define -- its macro is
# HAVE_LIBNCURSESW -- so a build that had linked the wide library perfectly still
# warned.
# Reading DT_NEEDED also catches the inverse failure, which is the expensive one: a
# silent downgrade to libncurses links and runs, and only the box drawing breaks.
[ -x "$hstage/usr/bin/htop" ] || { echo "FATAL: htop install produced no /usr/bin/htop" >&2; exit 1; }
if objdump -p "$hstage/usr/bin/htop" 2>/dev/null | grep -q "NEEDED.*libncursesw\.so"; then
    echo "   htop links $(objdump -p "$hstage/usr/bin/htop" | grep -oE 'lib(ncursesw|tinfow)\.so\.6' | tr '\n' ' ')- wide curses confirmed from the binary"
else
    echo "FATAL: htop did not link libncursesw -- it has the narrow ncurses and its box" >&2
    echo "       drawing and meter characters will render as escapes." >&2
    objdump -p "$hstage/usr/bin/htop" 2>/dev/null | grep NEEDED >&2
    exit 1
fi
cp -a "$hstage/." /
ldconfig 2>/dev/null || true
printf "htop|3.5.3|glibc,ncursesw\n" >> "$BUILT"
fi
# --- Phase 16 Step 1: networking, utilities, and time ---------------------------
#
# CLAY already had a working network stack at the start of this step: iproute2, plus
# busybox's udhcpc driven by /etc/udhcpc/default.script from rc.boot. It worked. What
# it lacked was a real DHCP daemon, an inspection toolkit, an HTTP client, a clock
# that is actually synchronised, and -- the one that turned out to matter most -- a
# TLS trust store.
#
# Five build systems in this step, which is a lot, and each one was chosen from the
# package's own tree rather than assumed:
#   dhcpcd, curl, libusb, chrony  autotools with a pre-generated configure
#   usbutils                      meson
#   pciutils                      a hand-written Makefile ("just run make"), and it
#                                 also carries libpci in its own lib/ subdir

# cacerts (data only, no build) -- the trust store curl and OpenSSL both look for.
# CLAY had NO CA bundle at all before this: no /etc/ssl/certs, no
# /usr/share/ca-certificates, no ca-certificates.crt. A curl linked against the
# Phase 15 OpenSSL would have failed every TLS request with "unable to get local
# issuer certificate" unless the user reached for -k, which is a curl that looks
# present and does not work.
#
# The bundle is curl.se's, not Debian's ca-certificates package, because curl.se
# PUBLISHES A SHA256 FOR IT and it matches the download:
#     a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505  cacert.pem
# So its provenance is verifiable exactly like every other pin in versions.md, and it
# is maintained by the curl project rather than repacked.
#
# It cannot come from the curl source tree: curl has not shipped a cacert.pem since
# 2019 and its INSTALL documentation tells you to fetch one.
#
# Installed to /etc/ssl/certs/ca-certificates.crt, which is the path OpenSSL's
# openssl.cnf and curl both probe by default, so nothing needs --cacert or
# CURL_CA_BUNDLE set for it to work. ca-certificates' own layout of
# /usr/share/ca-certificates/<org>/<name>.crt plus a regenerating
# update-ca-certificates is deliberately NOT reproduced: that needs perl and a
# regeneration hook, and buys nothing when the bundle is a single verified file.
if want cacerts; then
echo "== pkg: cacerts rolling (curl.se CA bundle) =="
cstage=$STAGE/cacerts
rm -rf "$cstage"
mkdir -p "$cstage/etc/ssl/certs"
# The sha256 is NOT re-checked here. fetch-sources.sh is the single place a pin is
# verified, and it has already compared this file against the version recorded in
# docs/versions.md before the driver ever runs. Doing it a second time would need
# versions.md inside the chroot -- it lives at the project root, which is not bound --
# and would mean two sources of truth for the same hash. What is checked here is the
# thing a hash cannot: that the file parses as a bundle with a plausible number of
# certificates, because a structurally valid file full of zero certs would install
# cleanly and trust nothing.
install -m 0644 /sources/cacert.pem "$cstage/etc/ssl/certs/ca-certificates.crt"
n=$(grep -c 'BEGIN CERTIFICATE' "$cstage/etc/ssl/certs/ca-certificates.crt")
echo "   installed $n root certificates"
[ "$n" -ge 100 ] || { echo "FAIL: only $n certificates in the trust store" >&2; exit 1; }
cp -a "$cstage/." /
printf "cacerts|rolling|glibc\n" >> "$BUILT"
fi

# firmware 20260916 -- curated wireless blobs for the drivers Phase B1 enabled.
#
# This is the only package whose source is NOT an upstream tarball. scripts/fetch-firmware.sh
# generates the subset from linux-firmware tag 20260916 (commit ab23307c, a first-party
# kernel.org tag that the script re-verifies) and docs/versions.md pins the sha256 of the
# result. The upstream tree is ~500 MB compressed and ~2 GB installed -- larger than CLAY's
# entire package set -- so shipping all of it is not an option, and shipping a hand-picked
# .clay with no generator is worse, because nobody could reproduce it.
#
# A radio with no blob and a radio with no driver produce the SAME symptom: the interface
# never appears. That ambiguity is what this package exists to remove, so the checks below
# are not "did the tar extract" -- fetch-sources.sh already proved that with the hash. They
# ask whether the specific filenames the ENABLED DRIVERS request are actually present, and
# those names were read out of the driver sources rather than guessed from chip names.
if want firmware; then
echo "== pkg: firmware 20260916 (curated wireless subset) =="
fw_ver=20260916
fw_tar=linux-firmware-${fw_ver}-subset.tar.xz
fstage=$STAGE/firmware
rm -rf "$fstage"
mkdir -p "$fstage"
tar --no-same-owner -xf "/sources/$fw_tar" -C "$fstage"
fwroot=$fstage/usr/lib/firmware

# usr/lib, NOT lib. On the image /lib is a symlink to usr/lib, and a package owning a
# ./lib/... path would replace that symlink with a real directory when tar extracted it,
# removing a search path the dynamic loader depends on. mkunion.sh rejects such a package
# outright; this states the same constraint where the path is chosen. clay-install creates the
# relative /lib/firmware symlink on an installed root, where /lib is a real directory.
[ -d "$fwroot" ] || { echo "FAIL: no usr/lib/firmware in $fw_tar" >&2; exit 1; }

echo "   $(find "$fwroot" -type f | wc -l) files, $(du -sh "$fwroot" | cut -f1) installed"

# Per-family spot checks, each one a name the driver actually requests. Getting these wrong
# is not a harmless test bug: the first draft of this list asserted firmware-5.bin under
# ath11k/IPQ8074/hw1.0 and rtw8852be_1.bin under rtw89/, and both are wrong in ways that
# would have hidden a real omission -- ath11k names its blobs q6_fw.bNN / m3_fw.bNN under the
# chip's own hwN.0 directory, and rtw89 uses <chip>_fw.bin. A check that asserts names no
# driver requests can only ever fail on names no driver requests. The rtw88 list was wrong the
# same way: it asserted rtw8821ce_fw.bin and rtw8822be_fw.bin, but the driver asks for
# rtw8821c_fw.bin and rtw8822b_fw.bin -- one blob per chip FAMILY, covering the CE/CS/CU and
# BE/BS/BU variants respectively. Asserting the variant names would have failed a package
# that in fact worked perfectly. rtw89 likewise has no rtw8852be_fw.bin: the E variants load
# the plain family blob rtw8852b_fw.bin, and the -1/-2 suffixed files are revisions of that
# same blob rather than separate chips.
fwmiss=""
for f in iwlwifi-100-5.ucode iwlwifi-3168-29.ucode iwlwifi-8265-36.ucode \
         iwlwifi-ty-a0-gf-a0.pnvm \
         mediatek/mt7615_cr4.bin mediatek/mt7615_n9.bin mediatek/mt7915_wa.bin \
         mediatek/mt7921e.bin \
         ath10k/QCA9377/hw1.0/firmware-5.bin ath10k/QCA9377/hw1.0/board-2.bin \
         ath10k/QCA6174/hw3.0/firmware-6.bin ath10k/QCA6174/hw2.1/board-2.bin \
         ath11k/IPQ8074/hw2.0/q6_fw.b04 ath11k/IPQ8074/hw2.0/m3_fw.b00 \
         ath11k/IPQ8074/hw2.0/board-2.bin ath11k/QCN9074/hw1.0/amss.bin \
         ath11k/QCN9074/hw1.0/board-2.bin \
         rtw88/rtw8703b_fw.bin rtw88/rtw8723d_fw.bin rtw88/rtw8821c_fw.bin \
         rtw88/rtw8822b_fw.bin rtw88/rtw8822c_fw.bin rtw88/rtw8822c_wow_fw.bin \
         rtw89/rtw8852b_fw.bin rtw89/rtw8852bt_fw.bin rtw89/rtw8852c_fw.bin; do

    [ -f "$fwroot/$f" ] || fwmiss="$fwmiss $f"
done

# mt7921 is EXPECTED to be absent and this build must not fail because of it, because the
# absence is upstream's rather than ours: linux-firmware contains no file matching 7921
# anywhere in the tree at this tag, while MT7921E -- one of the commonest laptop chips -- is a
# driver we build in. Failing here would be failing on a fact about MediaTek's licensing.
# It is reported loudly instead, and the kernel reports it again at boot through the
# CLAY-FW-MISSING probe in rc.boot. Shipping a driver that can never work silently is the
# outcome to avoid; so is pretending a missing blob is a build error we can fix.
for f in $fwmiss; do
    case "$f" in
      mediatek/mt7921e.bin)
        echo "   NOTE  $f absent: linux-firmware has no 7921 blob at this tag."
        echo "         MT7921E is built into the kernel but cannot load firmware."
        echo "         This is an upstream licensing gap, not a packaging one." ;;
      *) echo "FAIL  missing firmware blob: $f" >&2; exit 1 ;;
    esac
done

# regulatory.db is NOT in linux-firmware. It lives in the kernel's separate wireless-regdb
# tree, so a firmware package built only from linux-firmware is structurally incapable of
# providing it -- which is exactly how it was found: CLAY's own boot log printed
#   platform regulatory.0: Direct firmware load for regulatory.db failed
# and nothing else in the build would ever have mentioned it. Without it cfg80211 falls back
# to a restrictive built-in regulatory domain, which changes which channels a radio may use,
# so this is a correctness gap and not a cosmetic one.
# Extracted OUTSIDE $fstage on purpose. The first attempt unpacked it into $fstage/regdb,
# and the `cp -a "$fstage/."` that follows then shipped the entire wireless-regdb source
# tree to the image root as /regdb/ -- Makefile, db.txt, the python tools, the signing keys.
# Both blobs are wanted; the tree they came out of is not, and putting the scratch space
# inside the staged tree is what made that invisible until the .clay was listed.
regdb_ver=2026.09.03
rscratch=$STAGE/.regdb-scratch
rm -rf "$rscratch"
mkdir -p "$rscratch"
tar --no-same-owner -xf "/sources/wireless-regdb-${regdb_ver}.tar.xz" -C "$rscratch"
rdb=$(find "$rscratch" -name regulatory.db | head -1)
rbin=$(find "$rscratch" -name regulatory.bin | head -1)
[ -n "$rdb" ] || { echo "FAIL: no regulatory.db in wireless-regdb-$regdb_ver" >&2; exit 1; }
install -m 0644 "$rdb" "$fwroot/regulatory.db"
[ -n "$rbin" ] && install -m 0644 "$rbin" "$fwroot/regulatory.bin"
echo "   regulatory.db $(stat -c %s "$fwroot/regulatory.db") bytes from wireless-regdb $regdb_ver"
rm -rf "$rscratch"

# LICENSES/ must ship: linux-firmware is licensed per directory, and redistributing a subset
# without the licence text is not redistributing it properly.
nlic=$(find "$fwroot/LICENSES" -type f 2>/dev/null | wc -l)
[ "$nlic" -gt 50 ] || { echo "FAIL: only $nlic licence files, expected >50" >&2; exit 1; }
echo "   $nlic licence files included"

cp -a "$fstage/." /
printf "firmware|%s|glibc\n" "$fw_ver" >> "$BUILT"
fi

# dhcpcd 10.5.2 (autotools) -- the system DHCP client, replacing busybox udhcpc.
#
# udhcpc works and CLAY has used it since Phase 12, so this is a replacement rather
# than a gap fill, and the reason is what udhcpc is: a busybox applet behind a
# symlink, with no lease persistence, no pidfile, no control socket and no hooks.
# dhcpcd is a real client daemon. It also gives a second route to clock sync through
# its own --enable-ntp.
#   --runstatedir / --dbdir   state (pidfile, leases) outside /var, which suits a
#                             read-mostly root and matches where the session keeps
#                             its own runtime state
#   --disable-privsep         NOT the safer choice, and the reason is a real gap worth
#                             naming: dhcpcd's privilege separation drops the hook
#                             script to an unprivileged user, and CLAY's /etc/passwd
#                             contains only root and clay. There is no nobody, no
#                             _dhcpcd, no system accounts at all, so configure reports
#                             "No suitable user found for Priviledge Separation!" and
#                             stops. Adding system accounts is a change to
#                             init-etc.sh and to site policy, not to this step.
#                             Privsep is also not what CLAY does anyway: seatd,
#                             pipewire and sway all run as root here and drop through
#                             clay-privdrop, so a root hook script is CLAY's own
#                             model rather than an exception to it. A distro that
#                             cannot run dhcpcd privsep should gain a `nobody`
#                             account, and that is the follow-up this names.
# IPv6 is left enabled: dhcpcd's IPv6 support is the reason to prefer it over udhcpc
# in the first place, and it is inert on an interface with no IPv6 RA.
# IN-TREE, so not auto(). dhcpcd ships a literal `Makefile` (not Makefile.in) in its
# source directory and its configure writes config.mk and config.h next to it, so the
# build has to happen where the source is. Out-of-tree the configure succeeds and
# prints a full variable summary, which makes it look fine, and then make says:
#     make: *** No targets specified and no makefile found.  Stop.
if want dhcpcd; then
echo "== pkg: dhcpcd 10.5.2 =="
dstage=$STAGE/dhcpcd
rm -rf "$dstage"
cd /build
unpack dhcpcd-10.5.2.tar.xz
cd dhcpcd-10.5.2 && rm -rf build
./configure --prefix=/usr --libdir=/usr/lib64 \
    --runstatedir=/run --dbdir=/var/lib/dhcpcd \
    --sysconfdir=/etc --disable-privsep > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$dstage" > install.log 2>&1
# The pidfile lives under --runstatedir, which has to exist at run time. dhcpcd
# creates its own directory for the lease file, but the runstatedir parent is /run and
# that is a tmpfs mounted by clay-init, so nothing needs to be created at build time --
# asserted here only so a missing dhcpcd binary is not what the boot finds instead.
[ -x "$dstage/usr/sbin/dhcpcd" ] || { echo "FATAL: dhcpcd install produced no /usr/sbin/dhcpcd" >&2; exit 1; }
# Make the EXISTING REGULAR FILE destinations writable before the live install.
#
# The hooks are installed mode 0555 and 0444. On the Sep 29 build nothing overwrote them, so
# they were never a problem; this is the first in-place rebuild of this package, and it dies:
#
#     cp: cannot create regular file '/./usr/libexec/dhcpcd-run-hooks': Permission denied
#     cp: cannot create regular file '/./usr/libexec/dhcpcd-hooks/01-test': Permission denied
#
# uid 0 inside the bwrap user namespace has no CAP_DAC_OVERRIDE, so it cannot write a file it
# does not own the mode of. Only REGULAR FILES are touched, by `chmod u+w` rather than by
# unlinking: rm/cp --remove-destination would follow this tree's merged-usr symlinks
# (/bin -> usr/bin, /lib, /lib64, /sbin) and can replace one of those symlinks with a real
# directory when a stage carries ./bin/ or ./lib/ -- which broke the CLAY boot before and was
# reverted in aa9b8aa. Symlinks and directories are not modified at all.
( cd "$dstage" && find . -type f -print ) | while read -r _f; do
    [ -f "/$_f" ] && [ ! -L "/$_f" ] && chmod u+w "/$_f" 2>/dev/null || true
done
cp -a "$dstage/." /
ldconfig 2>/dev/null || true
printf "dhcpcd|10.5.2|glibc\n" >> "$BUILT"
fi

# libusb 1.0.30 (autotools) -- for usbutils. This is the libusb-1.0 source package,
# a different thing from the libusb-0.1 in the pool; picking the wrong one is an easy
# way to get a ten-year-old fork with a libusb-1.0 .pc name and nothing behind it.
#   --disable-udev  CLAY has a real libudev (sdlib), but libusb must not reach it:
#                   usbutils itself is what queries udev, and letting two libraries
#                   both subscribe to device events is one more moving part for no gain
# CLAY_LIVE is REQUIRED, and the failure without it is a confusing one: usbutils then
# reports `Dependency "libusb-1.0" not found` even though the libusb package plainly
# ships /usr/lib64/pkgconfig/libusb-1.0.pc. auto() stages and packs but does not
# live-install, so the .pc exists in $STAGE and not in the chroot root where
# pkg-config looks. Same trap as mpfr and mpc in Phase 15 Step 3, and the general
# rule is now stated twice: if package B consumes package A's .pc inside the same
# driver run, A must be live-installed.
CLAY_LIVE=libusb
auto libusb 1.0.30 libusb-1.0.30.tar.bz2 glibc \
    --disable-udev --disable-static
CLAY_LIVE=

# usbutils 019 (meson) -- lsusb, lsblk-adjacent device tools, lsusbfs-free inspection.
# NO -D FLAGS: this tarball has no meson_options.txt, so there is nothing to set and
# anything passed would be rejected as unknown.
# It requires libudev >= 196 and libusb-1.0 >= 1.0.22, and both halves are satisfied by
# real packages: sdlib's libudev reports 257, and libusb is 1.0.30.
#
# This package declared `libudev-zero` until Phase 16 Step 3, and that was the actual root
# cause of `lsusb` failing with "unable to initialize usb spec". usbutils enumerates
# through udev -- it is libusb that is built --disable-udev, deliberately, so that only one
# library subscribes to device events -- so lsusb opens a udev enumerate, and the REAL
# systemd libudev opens the hardware database while doing it. There was no database, so
# libudev hit
#     Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109
# and lsusb died. It was built against a stub that needed no database and ran against a
# real one that does. mkunion.sh now installs systemd's own hwdb.d/*.hwdb and compiles
# hwdb.bin from the image's own udevadm, so the database exists.
meson_ usbutils 019 usbutils-019.tar.xz "sdlib,libusb" usbutils-019

# pciutils 3.15.0 (hand-written Makefile) -- lspci, setpci, ls-caps, ls-vpd, ls-tree,
# and libpci itself, which lives in this same tarball's lib/ subdirectory. There is
# therefore no separate libpci package and no pool entry for one.
#
# Four build systems in one step, and this is the odd one out: no meson, no CMake, no
# autotools, no configure.ac. The README says "Just run make to compile the package".
#
#   LIBDIR=/usr/lib64  is REQUIRED. The Makefile derives LIBDIR as $(PREFIX)/lib
#   with no way to discover /usr/lib64, so without this the library and its symlinks
#   land in /usr/lib and the pkg-config and linker search paths that expect /usr/lib64
#   do not see them. The driver passes --libdir to every other helper; here it is a
#   make variable and has to be remembered separately.
#   SHARED=yes        build libpci.so rather than only the static archive, so programs
#                     that dlopen or link against it do not each carry a copy.
if want pciutils; then
echo "== pkg: pciutils 3.15.0 =="
pstage=$STAGE/pciutils
rm -rf "$pstage"
cd /build
unpack pciutils-3.15.0.tar.gz
cd pciutils-3.15.0 && rm -rf build
# CC=gcc is required, and it is not a nicety. The Makefile assigns the compiler in an
# ifdef/else and the else branch -- the native, non-cross case, which is the only case
# CLAY ever takes -- hardcodes:
#     ifdef CROSS_COMPILE
#     CC=$(CROSS_COMPILE)gcc
#     else
#     CC=cc
#     endif
# and CLAY ships no /usr/bin/cc, only /usr/bin/gcc. So the build dies at
#     make[1]: cc: No such file or directory
# which names a missing program and says nothing about CLAY's compiler naming policy.
# A command-line variable overrides any Makefile assignment, which is the only lever
# here since there is no configure step to pass one through.
make PREFIX=/usr LIBDIR=/usr/lib64 SHARED=yes OPTIMIZE="-O2 -pipe" CC=gcc \
     > make.log 2>&1
make PREFIX=/usr LIBDIR=/usr/lib64 SHARED=yes OPTIMIZE="-O2 -pipe" CC=gcc \
     DESTDIR="$pstage" install > install.log 2>&1
if [ ! -x "$pstage/usr/bin/lspci" ] && [ ! -x "$pstage/usr/sbin/lspci" ]; then
    echo "FAIL: pciutils install produced no lspci" >&2
    find "$pstage" -name 'lspci*' >&2
    exit 1
fi
cp -a "$pstage/." /
ldconfig 2>/dev/null || true
printf "pciutils|3.15.0|glibc,zlib\n" >> "$BUILT"
fi

# curl 8.22.0 (autotools) -- the HTTP client, on the OpenSSL that Phase 15 installed.
#
# Every optional transport is off, and each one is off because CLAY lacks it and its
# absence would be a configure failure rather than a silent feature loss:
#   --with-openssl          TLS, from Phase 15's openssl 3.5.7
#   --with-zlib             the only compression CLAY has
#   --without-nghttp2       no HTTP/2; also, HTTP/2 needs ALPN from the TLS library
#   --without-brotli        no brotli
#   --without-zstd          no zstd
#   --without-libidn2       no IDN2008
#   --without-libpsl        no Public Suffix List. This one is worth naming: without
#                           libpsl, curl cannot tell a public suffix from a bare
#                           hostname, which is a cookie and redirect correctness
#                           problem rather than a missing feature
#   --disable-ldap/ldaps    no LDAP, so no libldap dependency
#   --disable-manual        do not try to build the huge asciidoc manuals
# --without-ca-bundle is deliberately NOT passed: the cacerts package above installs
# the bundle at the path curl probes by default, and suppressing curl's own search
# would only add a way for it to miss it.
auto curl 8.22.0 curl-8.22.0.tar.xz "glibc,openssl,zlib" \
    --with-openssl --with-zlib \
    --without-nghttp2 --without-brotli --without-zstd --without-libidn2 \
    --without-libpsl --disable-ldap --disable-ldaps --disable-manual

# chrony 4.9 (autotools) -- the clock. CLAY had no time synchronisation at all, so
# the system clock is whatever the RTC said at boot; without this, certificates
# expiring and log ordering are both guesswork, which matters more now that there is
# a TLS stack that cares about validity dates.
#   --without-editline      chronyc's line editor; the non-interactive
#                           `chronyc -n`/command form is all the test harness needs
#   --without-seccomp       the chroot/bwrap sandbox makes seccomp setup a liability
#   --without-nss           no NSS crypto backend
#   --without-gnutls        the TLS backend is not needed for NTP itself
#   --without-tomcrypt      the authenticated-NTP crypto, for the same reason
#   --without-nettle        likewise
# IPv6 stays enabled: chrony can source from an IPv6 server, and it is inert here.
# IN-TREE, so not auto(). chrony's configure is not autoconf-generated -- it is
# hand-written, and it contains ZERO references to srcdir. It regenerates its own
# Makefiles with a bare:
#     for f in Makefile doc/Makefile test/unit/Makefile
#     do echo Creating $f; sed -e "s%@EXTRA_OBJS@%...%" ... $f.in > $f
# so it looks for Makefile.in in the CURRENT directory. Out-of-tree, Makefile.in is in
# the source tree and the configure dies at the very end, after reporting a perfectly
# good feature summary:
#     ../configure: line 1142: Makefile.in: No such file or directory
# Note this tarball does ship Makefile.in and has no configure.ac and no autogen.sh,
# so autoreconf is not the answer and is not available anyway.
if want chrony; then
echo "== pkg: chrony 4.9 =="
kstage=$STAGE/chrony
rm -rf "$kstage"
cd /build
unpack chrony-4.9.tar.gz
cd chrony-4.9 && rm -rf build
./configure --prefix=/usr --libdir=/usr/lib64 --sysconfdir=/etc \
    --without-editline --without-seccomp \
    --without-nss --without-gnutls --without-tomcrypt --without-nettle \
    > configure.log 2>&1
make -j "$jobs" > make.log 2>&1
make install DESTDIR="$kstage" > install.log 2>&1
# Assert both halves exist, at the paths chrony ACTUALLY uses -- which are not the same
# for each of them. The daemon goes to SBINDIR and the client to BINDIR:
#     /usr/sbin/chronyd
#     /usr/bin/chronyc
# so an assertion that looked for both under sbin would pass the build only if this
# loop were wrong about where it had just installed them. "chrony installed" without
# "chronyc installed" is a system that cannot be asked what time it thinks it is, which
# is the entire point of adding it.
for b in usr/sbin/chronyd usr/bin/chronyc; do
    [ -x "$kstage/$b" ] || { echo "FATAL: chrony install produced no /$b" >&2; exit 1; }
done
cp -a "$kstage/." /
ldconfig 2>/dev/null || true
printf "chrony|4.9|glibc\n" >> "$BUILT"
fi

# grim 1.5.0 (meson) -- the capture half of portal.Screenshot. Exported by the
# frontend and routed to xdg-desktop-portal-wlr, which implements Screenshot by
# running grim; without it the interface exists and every call fails.
#
# The tarball's top directory is grim-v1.5.0 (it keeps the v), so srcdir is passed
# explicitly -- unpack() derives its rm -rf target from the FILENAME and would
# clean grim-1.5.0, which never exists, leaving the real tree to accumulate stale
# build state between runs.
#
# No cairo and no wlroots-protocols: grim composites the captured buffer with
# pixman and encodes with libpng, and it vendors wlr-screencopy-unstable-v1.xml
# itself, so the only other protocols it wants come from the pinned
# wayland-protocols 1.49.
# -Djpeg=disabled is explicit because the option is a feature: there is no libjpeg
# in CLAY, and 'auto' would resolve the same way while leaving the outcome to a
# probe. PNG is what the wlr portal writes.
# -Dman-pages=disabled: also a feature, and there is no doc tool in CLAY.
meson_ grim 1.5.0 grim-1.5.0.tar.gz "libpng,pixman,wayland,wayland-protocols" grim-v1.5.0 \
    -Djpeg=disabled -Dman-pages=disabled \
    -Dfish-completions=false -Dbash-completions=false

# atk 2.36.0 (meson) -- a HARD dependency of gtk3, not an optional one. GTK
# 3.24.51 asks for atk >= 2.35.1 and declares it with a `fallback:` subproject and
# no `required:` override, so it is required:true; a missing atk makes meson try to
# download atk.wrap and fail with "Git program not found". Note the 2.x series:
# ATK went 1.x -> 2.x, so the current release is 2.36.0 even though Debian still
# names the source package atk1.0.
# introspection is a plain boolean defaulting TRUE and there is no
# gobject-introspection in CLAY, so it is off.
meson_ atk 2.36.0 atk-2.36.0.tar.xz "glib" atk-2.36.0 \
    -Dintrospection=false -Ddocs=false

# libepoxy 1.5.10 (meson) -- the other hard GTK3 dependency, for the same reason
# and with the same wrap-fallback failure mode. epoxy's only purpose is GL/GLES
# symbol dispatch, which CLAY has no use for -- but "no use for" is not "optional",
# so it is built. -Dx11=false matters: that option DEFAULTS TO TRUE, and CLAY has
# no X11 whatsoever.
# glx and egl are left at 'auto' rather than guessed: their underlying
# dependencies (gl, egl) are declared `required: false`, so 'auto' correctly
# resolves to "not found, disabled", and naming a value here would only risk
# asserting a vocabulary that then has to be checked.
meson_ libepoxy 1.5.10 libepoxy-1.5.10.tar.gz "glib" libepoxy-1.5.10 \
    -Dx11=false -Dtests=false -Ddocs=false

# graphene 1.10.8 (meson) -- GTK3's only new hard dependency (epoxy and atk are
# both required:false, so they are not needed). introspection is a FEATURE option
# and rejects "false"; there is no gobject-introspection in CLAY, so disabled.
meson_ graphene 1.10.8 graphene-1.10.8.tar.xz "glib" graphene-1.10.8 \
    -Dintrospection=disabled -Dtests=false -Dinstalled_tests=false -Dgtk_doc=false

# gtk3 3.24.51 (meson) -- the desktop toolkit. NOTE the filename is gtk-3.24.51
# (GNOME's own naming) even though the package is gtk3, because unpack() derives
# the source directory from the filename and meson_ is handed srcdir explicitly.
# The pool's 3.24.52 is a Debian repack; 3.24.51 is upstream's own tarball.
#
# -Dx11_backend=false is the important one: CLAY has no X11, and the X11 backend
# is enabled BY DEFAULT, so leaving it on is not a harmless extra -- it drags in
# xlib/xcb discovery and can fail configure outright. -Dwayland_backend=true is
# the default and is the whole reason for building this.
# -Dintrospection=false: boolean here (unlike graphene's feature), and there is no
# gobject-introspection in CLAY. demos/examples/tests default TRUE and pull in
# fixtures and extra deps, so all three are turned off explicitly.
# colord and xinerama are COMBO options and their vocabulary is yes/no/auto, NOT
# enabled/disabled: `colord` choices are ['yes','no','auto'] and `xinerama` is the
# same. Passing "disabled" aborts configure with
#   Value "disabled" (of type "string") for option "colord" is not one of the
#   choices. Possible choices are (a...
# which is worth stating because every other option in this project is either a
# boolean or a feature, so "disabled" is the reflexive guess and it is wrong here.
# Neither service exists in CLAY, so both are set to 'no' rather than left to a
# probe. print_backends is a plain string, a comma-separated list of
# cups,file,lpr,papi,test; only 'file' is meaningful without CUPS or lpr, so it is
# named explicitly instead of left at 'auto' and left to a discovery that would
# differ between build hosts.
meson_ gtk3 3.24.51 gtk-3.24.51.tar.xz \
    "cairo,gdkpixbuf,glib,graphene,harfbuzz,pango,pixman" gtk-3.24.51 \
    -Dwayland_backend=true -Dx11_backend=false -Dbroadway_backend=false \
    -Dintrospection=false -Ddemos=false -Dexamples=false -Dtests=false \
    -Dinstalled_tests=false -Dcolord=no -Dxinerama=no -Dprint_backends=file \
    -Dman=false -Dgtk_doc=false -Dprofiler=false -Dcloudproviders=false

# gsettings-desktop-schemas 51.0 (meson) -- DATA ONLY: XML schemas plus a
# glib-compile-schemas post-install step. It is here because the gtk portal's
# Settings interface needs it (src/meson.build:35, a bare dependency() with no
# required: override, so mandatory), and because org.gnome.desktop.interface is
# where an application reads the user's colour-scheme and accent-colour from --
# so it is a real desktop component rather than a build-time tax.
# introspection is the only option and it defaults true; there is no
# gobject-introspection in CLAY.
meson_ gsettingsdesktopschemas 51.0 gsettings-desktop-schemas-51.0.tar.xz \
    "glib" gsettings-desktop-schemas-51.0 \
    -Dintrospection=false

# xdpportalgtk 1.15.3 (meson) -- the backend that supplies impl.portal.Access, and
# with it FileChooser, Print, Notification, Inhibit, Account, Email,
# DynamicLauncher and the Screenshot proxy. All four feature options are left at
# their 'auto' default, which enables them since GTK3 is present; the ones that
# need a running service are gated at runtime, not build time.
#
# -Ddbus-service-dir matters: the frontend finds backends by scanning
# $datadir/xdg-desktop-portal/portals/*.portal, but the daemon is LAUNCHED through
# the D-Bus .service file, and dbus-broker only honours a directory that is
# configured. Without this the backend is installed, discoverable on paper, and
# never started.
# All four interface groups are `feature` options, so they take
# enabled/disabled/auto and REJECT true/false.
#   -Dwallpaper=disabled  the only one that needs gnome-desktop-3.0
#                         (src/meson.build:24). Setting a desktop wallpaper through
#                         a portal is not something an application needs, and
#                         carrying a whole GNOME library for it is not a trade
#                         worth making. Nothing else depends on this interface.
#   -Dsettings            left enabled: it needs gsettings-desktop-schemas and
#                         fontconfig, both of which CLAY now has, and it is what
#                         makes org.gnome.desktop.interface (colour scheme, accent
#                         colour) readable by applications.
#   -Dappchooser, -Dlockdown  left at auto: pure GTK, no extra dependency.
meson_ xdpportalgtk 1.15.3 xdg-desktop-portal-gtk-1.15.3.tar.xz \
    "gtk3,glib,gsettingsdesktopschemas" xdg-desktop-portal-gtk-1.15.3 \
    -Ddbus-service-dir=/usr/share/dbus-1/services \
    -Dwallpaper=disabled -Dsettings=enabled -Dappchooser=enabled -Dlockdown=enabled

# libsndfile 1.2.2 (cmake) -- the last piece CMake was needed for, and the reason
# pw-cat was disabled for a whole phase. Defaults verified against the package's own
# CMakeLists.txt, not assumed:
#   ENABLE_EXTERNAL_LIBS  ON  -> OFF   needs FLAC/Vorbis/Opus, none of which exist
#   ENABLE_MPEG           ON  -> OFF   needs lame/mpg123, neither exists
#   BUILD_SHARED_LIBS     OFF -> ON    a static-only libsndfile would still work but
#                                     a shared one is smaller in the image
#   BUILD_PROGRAMS        ON  -> OFF   sndfile-info and friends are not needed
#   BUILD_EXAMPLES        ON  -> OFF
#   ENABLE_CPACK          ON  -> OFF   packaging, not building
#   ENABLE_PACKAGE_CONFIG ON  -> keep  THIS produces sndfile.pc, which is the entire
#                                     reason this package exists here: pipewire's
#                                     dependency('sndfile', version:'>= 1.0.20')
#                                     resolves through pkg-config and nothing else
#   INSTALL_PKGCONFIG_MODULE ON -> keep  same reason
# ENABLE_EXPERIMENTAL and BUILD_REGTEST and ENABLE_BOW_DOCS are already OFF.
# The format set therefore covers only what cairo-level CLAY can produce (WAV,
# AIFF, AU, and the other built-ins) -- which is what pw-cat is wanted for.
cmake_ sndfile 1.2.2 libsndfile-1.2.2.tar.gz "glibc" libsndfile-1.2.2 \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_INSTALL_LIBDIR=/usr/lib64 \
    -DBUILD_SHARED_LIBS=ON \
    -DENABLE_EXTERNAL_LIBS=OFF -DENABLE_MPEG=OFF \
    -DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_REGTEST=OFF \
    -DENABLE_CPACK=OFF -DENABLE_BOW_DOCS=OFF \
    -DENABLE_PACKAGE_CONFIG=ON -DINSTALL_PKGCONFIG_MODULE=ON

# --- Phase 15 Step 1: cmake, then LLVM (for Mesa's llvmpipe) ------------------
# pixman (wlroots' pure-CPU renderer) has carried the session since Phase 13, but a
# GL application needs a real GL driver, and Mesa's only software GL driver without
# LLVM is softpipe -- which wlroots' GLES2 renderer segfaults on at start-up
# (verified in QEMU: sway exits 139 a few seconds in, after creating wayland-1).
# llvmpipe is the same rasteriser JIT-compiled through LLVM.
#
# WHY cmake IS HERE, rather than as a nicety: LLVM has no Meson build. There is no
# root meson.build in LLVM 15, 16, 17 or 18 -- the Meson build was removed upstream
# -- and Mesa resolves LLVM with method:'config-tool', i.e. it needs a working
# llvm-config, which the Meson build never produced. So the chain is fixed:
# cmake -> llvm -> mesa rebuild. This also unblocks the long-deferred CMake-only
# packages (libsndfile, hence pw-cat).
#
# cmake 3.31.8, not 4.x: CMake 4.0 dropped support for
# cmake_minimum_required(VERSION <3.5), which breaks a long tail of otherwise fine
# projects for no benefit here. 3.31 is the last 3.x and is what LLVM 17 targets
# (LLVM 17 declares cmake_minimum_required(VERSION 3.20.0)). The release tarball
# ships a pre-generated `configure`, so no autotools are required to build it.
# openssl 3.5.7 (3.5 LTS) -- here because cmake will not configure without it, not
# because Phase 15 asked for TLS. Since 3.19 cmake's Utilities/cmcurl does
# find_package(OpenSSL REQUIRED) and aborts with "Could not find OpenSSL ...
# or configure CMake with -DCMAKE_USE_OPENSSL=OFF". That flag is a workaround
# rather than a supported configuration, and it is unreachable from here anyway:
# bootstrap has no -D passthrough. cmake is NOT patched to drop its crypto
# backend. OpenSSL is wanted in its own right for Phase 15/16 regardless, and it
# builds from ./config + make, so it introduces no cycle back through cmake.
#
# `config` is a perl wrapper around Configure; both are equivalent. perl 5.44 and
# zlib 1.3.1 are both already in CLAY from earlier phases.
#
# build_sw, not the default `all`: `all` also builds the documentation, which needs
# pod2man and asciidoc that CLAY does not have. install_sw for the same reason.
# --libdir is RELATIVE to --prefix in OpenSSL's own convention; an absolute
# /usr/lib64 there produces a nested /usr/lib64/usr/lib64.
if want openssl; then
echo "== pkg: openssl 3.5.7 =="
ostage=$STAGE/openssl
rm -rf "$ostage"
cd /build
unpack openssl-3.5.7.tar.gz
cd openssl-3.5.7 && rm -rf _build
mkdir _build && cd _build
# Out-of-source: OpenSSL supports it by configuring from a subdirectory, and it
# keeps ~1 GB of object files out of the source tree, which matters when the whole
# /build tree has to be walked by later tooling.
../config --prefix=/usr --libdir=lib64 --openssldir=/etc/ssl \
    shared zlib -fPIC > config.log 2>&1
make -j "$jobs" build_sw > make.log 2>&1
make install_sw DESTDIR="$ostage" > install.log 2>&1
cp -a "$ostage/." /
ldconfig 2>/dev/null || true
printf "openssl|3.5.7|glibc,zlib\n" >> "$BUILT"
fi

if want cmake; then
echo "== pkg: cmake 3.31.8 =="
cstage=$STAGE/cmake
rm -rf "$cstage"
cd /build
unpack cmake-3.31.8.tar.gz
# `configure` is a three-line shim that execs `bootstrap`, and bootstrap accepts
# ONLY --prefix, --generator, --parallel, --bindir, --datadir, --mandir, --docdir
# and CC=/CXX=/CFLAGS=/CXXFLAGS=/LDFLAGD=. Its catch-all is `die "Unknown option"`,
# and everything after a bare `--` is silently DISCARDED, so there is no -D
# passthrough and no --libdir. Two dead ends are worth recording because both look
# like the obvious thing to try:
#     ../configure --libdir=/usr/lib64   ->  Unknown option: --libdir=/usr/lib64
#     ../configure -DCMAKE_INSTALL_LIBDIR=...  ->  Unknown option: -DCMAKE_INSTALL_LIBDIR=...
# Not a problem in practice: CMAKE_INSTALL_LIBDIR only decides where cmake's own
# static libraries land, and the only thing the rest of this build needs from cmake
# is the binary on PATH. LLVM is configured by the REAL cmake afterwards, where -D
# works normally.
#
# Run from a build/ subdirectory on purpose: bootstrap uses `pwd` as its binary
# directory, so invoking it from the source root would do an in-source build and
# scatter object files through the tree. Invoked from build/, cmake_source_dir is
# still the script's own directory and the build lands here.
cd cmake-3.31.8 && rm -rf build && mkdir build && cd build
../configure --prefix=/usr --generator=Ninja --parallel="$jobs" > configure.log 2>&1
# bootstrap does NOT install. It ends with "CMake has bootstrapped. Now run make."
# -- and with --generator=Ninja that means ninja, not make. Getting this wrong
# fails with "No targets specified and no makefile found".
ninja -j "$jobs" > make.log 2>&1
DESTDIR="$cstage" ninja install > install.log 2>&1
# Live install is MANDATORY here, not the opt-in auto() does: the very next package
# in this run is configured BY cmake, so staged-only would build LLVM with no cmake
# at all, and the failure would read as an LLVM problem.
cp -a "$cstage/." /
ldconfig 2>/dev/null || true
printf "cmake|3.31.8|glibc\n" >> "$BUILT"
fi

# llvm 17.0.6 -- Mesa 23.3.6's contemporary (both September 2023). The tarball is
# the whole llvm-project (122 MB, including clang and lldb) because there is no
# official llvm-only release any more; the srcdir is therefore pointed at llvm/
# specifically and LLVM_ENABLE_PROJECTS is left empty, so none of that extra
# source is compiled.
#
# The srcdir is llvm-project-17.0.6.src/llvm, NOT llvm-project-17.0.6.src, and that
# is not a detail: the llvm-project monorepo has no top-level CMakeLists.txt at
# all. Each subproject has its own (llvm/, clang/, lldb/, ...), so there is no
# single place to configure and you point cmake at the one you want. Pointing it
# at the archive root fails immediately -- the cmake_() guard catches that by
# checking for CMakeLists.txt before invoking cmake, which is cheaper and clearer
# than cmake's own "The source directory ... does not appear to contain
# CMakeLists.txt".
#
# The archive's top directory is llvm-project-17.0.6.src, which is exactly what
# unpack() derives from the filename, so no renaming is needed.
#
# -DLLVM_ENABLE_RTTI=ON is LOAD-BEARING and easy to miss. Mesa reads the builtin
# meson option cpp_rtti, which defaults to TRUE, and llvm-config --has-rtti, then
# hard-fails on a mismatch (meson.build:1757-1763):
#     "LLVM was built without RTTI, so Mesa must also disable RTTI. Use an LLVM
#      built with LLVM_ENABLE_RTTI or add cpp_rtti=false."
# LLVM's own default is OFF (HandleLLVMOptions.cmake:1071), so the two defaults
# disagree and a default-on build of each cannot link. RTTI is enabled on the LLVM
# side rather than disabled on Mesa's because Mesa's C++ is compiled with RTTI by
# default; a non-RTTI LLVM would be an ABI mismatch for it.
#
# -DLLVM_TARGETS_TO_BUILD=X86 is the single biggest build-time lever: llvmpipe JITs
# for the host, so no other backend is needed, and the X86 backend alone is a
# large fraction of LLVM's compile time.
#
# -DLLVM_BUILD_LLVM_DYLIB/-DLLVM_LINK_LLVM_DYLIB give one libLLVM.so rather than
# ~40 component .so files. Mesa links LLVM shared (its shared-llvm option defaults
# to auto, which is truthy, so dependency(..., static: false)), and this is both
# smaller on disk and much cheaper to link on a 3 GB build host.
#
# LLVM_BUILD_TOOLS stays ON and that is not an oversight -- it was OFF in an earlier
# version of this block, on the stated reasoning that "llvm-config IS the interface
# Mesa consumes" and therefore counts as a util rather than a tool. In LLVM 17 that
# is wrong: llvm-config lives in llvm/tools/llvm-config, and it is gated on
# LLVM_INCLUDE_TOOLS/LLVM_BUILD_TOOLS exactly like llc and opt. With tools off, the
# build succeeds, the dylib lands, and there is NO llvm-config binary anywhere --
# so the failure surfaces one package later, in Mesa, as
# "Dependency llvm not found", which points at Mesa rather than at this flag.
# Verified: 0 references to bin/llvm-config in the install manifest, and the
# executable was never built.
#
# LLVM installs its libraries to $prefix/lib, not $prefix/lib64, and that is fine
# here. It is not an accident of configuration: LLVM's llvm-shlib target bakes
# DESTINATION "${CMAKE_INSTALL_PREFIX}/lib" into its install rule and ignores
# CMAKE_INSTALL_LIBDIR entirely, which the cache records correctly as /usr/lib64
# and which is then overruled. Fighting it would mean patching LLVM for no gain,
# because CLAY's /etc/ld.so.conf lists both /usr/lib64 and /usr/lib, and the
# CLAY-built gcc searches /usr/lib as well. -lLLVM therefore resolves and
# libLLVM-17.so is found at runtime, both verified in the chroot.
#
# zlib, libxml2, terminfo and libedit are disabled rather than left to auto, so the
# build does not silently depend on whatever happens to be present.
#
# CMAKE_CXX_FLAGS force-includes are the GCC 15 fix, and they are not optional.
# libstdc++ 15 removed a batch of transitive includes that code had relied on for a
# decade, and LLVM 17 predates the change. The first casualty is
# llvm/ADT/SmallVector.h:109, which uses uint64_t/uint32_t while including
# <cstddef>, <cstdlib> and <cstring> but NOT <cstdint>. Reproduced in isolation:
#     #include <string>
#     uint64_t x;        ->  error: 'uint64_t' does not name a type
# Everything after that first error is cascade, which is why the raw log ends in a
# wall of nonsense about SmallVectorImpl "having no members" -- a class the log
# has just spent 40 lines failing to instantiate.
#
# A force-include is the right tool rather than patching LLVM: the breakage is
# spread over many headers, and every distro that moved to GCC 15 met it, so the
# fix belongs in the build flags and not in the source tree. cassert is
# deliberately NOT in the list -- it behaves differently depending on whether
# NDEBUG is defined at the point of inclusion, so force-including it early would be
# a subtle way to change assert behaviour in a Release build.
cmake_ llvm 17.0.6 llvm-project-17.0.6.src.tar.xz "glibc,gcc" \
    llvm-project-17.0.6.src/llvm \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS="-include cstdint -include cstddef -include cstring -include cstdlib -include climits -include cstdio" \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_INSTALL_LIBDIR=/usr/lib64 \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DLLVM_TARGETS_TO_BUILD=X86 \
    -DLLVM_ENABLE_RTTI=ON \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_BUILD_LLVM_DYLIB=ON \
    -DLLVM_LINK_LLVM_DYLIB=ON \
    -DLLVM_BUILD_TOOLS=OFF \
    -DLLVM_INSTALL_UTILS=ON \
    -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_ENABLE_BINDINGS=OFF \
    -DLLVM_ENABLE_OCAMLDOC=OFF \
    -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_ZLIB=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF

# --- end of Phase 14 audio ----------------------------------------------------

# dbus -- the client library (libdbus-1) plus the command line tools CLAY uses to
# verify a bus (dbus-send, dbus-monitor, dbus-uuidgen). The daemon is explicitly
# NOT built (-Dmessage_bus=false): dbus-broker replaces it, and shipping
# dbus-daemon next to a broker invites the wrong one being started.
if want dbus; then
meson_ dbus 1.16.2 dbus-1.16.2.tar.xz "glibc,expat" dbus-1.16.2 \
    -Dsystemd=disabled -Dselinux=disabled -Dapparmor=disabled -Dlibaudit=disabled \
    -Dx11_autolaunch=disabled -Dlaunchd=disabled \
    -Dxml_docs=disabled -Ddoxygen_docs=disabled -Dducktype_docs=disabled \
    -Dmessage_bus=false -Dtools=true \
    -Dmodular_tests=disabled -Dinstalled_tests=false -Dchecks=false \
    -Dintrusive_tests=false -Dstats=false \
    -Dtraditional_activation=false -Duser_session=false \
    -Dsystem_socket=/run/dbus/system_bus_socket \
    -Dsession_socket_dir=/run/user
fi

# dbus-broker -- the bus daemon plus its launcher. The launcher IS enabled here
# (it is the thing that knows how to read a .conf and build a policy); what CLAY
# replaces is systemd, not the launcher. The patch makes the journald log and
# the systemd unit-change Subscribe optional, because upstream treats both as
# fatal and CLAY has neither.
if want dbus-broker; then
meson_patch=/sources/dbus-broker-optional-journal.patch
meson_ dbus-broker 37 dbus-broker-37.tar.gz \
    "cstdaux,cutf8,clist,crbtree,cshquote,cini,cdvar,expat,sdlib" dbus-broker-37 \
    -Dapparmor=false -Daudit=false -Ddocs=false \
    -Dlauncher=true -Dreference-test=false -Dselinux=false -Dtests=false
fi

# clay-busd -- CLAY's socket-activation shim for dbus-broker-launch, in-tree like
# clay-init (it is our code, not a package). Links only libc: it creates the
# socket and execs the launcher.
if want clay-busd; then
echo "== pkg: clay-busd 1.0 (in-tree source, no tarball) =="
rm -rf "$STAGE/clay-busd"
mkdir -p "$STAGE/clay-busd/usr/bin"
gcc -O2 -Wall -Wextra -o "$STAGE/clay-busd/usr/bin/clay-busd" \
    /src/clay-busd/clay-busd.c > clay-busd-build.log 2>&1 \
    || { echo "FAIL: clay-busd compile — see clay-busd-build.log" >&2; exit 1; }
cp -a "$STAGE/clay-busd/." /
printf "clay-busd|1.0|\n" >> "$BUILT"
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
# built.list rows are "name|version|deps|config": the 4th field is the comma-separated list of
# paths the recipe declares as CONFIGURATION, which mkpkg.sh records in the manifest's
# `config:` section. It is optional, so a three-field row is still valid.
while IFS='|' read -r name ver deps cfg; do
    [ -n "$name" ] || continue
    bash "$project_root/scripts/mkpkg.sh" \
        "$native_dir/pkg-stage/$name" "$name" "$ver" "$deps" \
        "$pkg_dir/$name-$ver-x86_64.clay" "$cfg"
done < "$native_dir/pkg-stage/built.list"

echo "== dependency closure over the set =="
bash "$project_root/scripts/pkg-closure.sh" "$pkg_dir"
echo "PASS: packaging complete."
