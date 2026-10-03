#!/usr/bin/env bash
# Phase 2, milestone 5: cross-build the temporary tools with the Phase 1
# toolchain, install into the sysroot (toolchain/usr/), and verify each one
# by RUNNING it on the host through CLAY's own dynamic loader.
#
# On-host run trick (host arch == target arch):
#   $prefix/lib/ld-linux-x86-64.so.2 --library-path $prefix/usr/lib64:... <bin>
#   — invokes the binary via CLAY's rtld + libraries, so no host loader or
#     host libc gets mixed in.
#
# Usage:
#   bash scripts/build-temp-tools.sh [pkg ...]   # named packages
#   bash scripts/build-temp-tools.sh all         # every package (default)
#
# Each package is also exposed as scripts/build-<pkg>.sh with the same body.
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
prefix="$project_root/toolchain"
sources="$project_root/sources"
build_dir="$project_root/build/temp-tools"
tgt="x86_64-clay-linux-gnu"
host_build=$(gcc -dumpmachine)
jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

mkdir -p "$build_dir"
export PATH="$prefix/bin:$PATH"
# gnulib-in-autotools packages misparse _GL_ATTRIBUTE_NODISCARD under the
# GCC 15 C23 default ([[__nodiscard__]] in an invalid position -> build
# failure, seen in m4 1.4.19's lib/gl_oset.h). -std=gnu17 makes gnulib use
# the __attribute__ form. Same rationale as the GMP note in Phase 1
# (docs/toolchain-notes.md). Keep the build archive-flag-identical.
export CFLAGS="-std=gnu17 -O2"

# package|version|tarball|configure extra args
PKGS=(
  "m4|1.4.19|m4-1.4.19.tar.xz|--disable-nls"
  "ncurses|6.5|ncurses-6.5.tar.gz|--with-shared --without-normal --without-debug --without-ada --disable-stripping --without-progs --disable-widec"
  "bash|5.3|bash-5.3.tar.gz|--disable-nls --without-bash-malloc"
  "coreutils|9.7|coreutils-9.7.tar.xz|--enable-install-program=hostname"
  "diffutils|3.11|diffutils-3.11.tar.xz|"
  "file|5.46|file-5.46.tar.gz|"
  "findutils|4.10.0|findutils-4.10.0.tar.xz|--localstatedir=/var/lib/locate"
  "gawk|5.3.2|gawk-5.3.2.tar.xz|--without-mpfr"
  "grep|3.12|grep-3.12.tar.xz|"
  "gzip|1.14|gzip-1.14.tar.xz|"
  "make|4.4.1|make-4.4.1.tar.gz|--without-guile"
  "patch|2.7.6|patch-2.7.6.tar.xz|"
  "sed|4.9|sed-4.9.tar.xz|"
  "tar|1.35|tar-1.35.tar.xz|"
  "xz|5.6.4|xz-5.6.4.tar.xz|--disable-static"
  # libtool is here for iwd, an automake project using LT_PREREQ. Without libtoolize the
  # chroot has autoconf, automake and autoreconf but no libtool macros, and the failure is
  # thoroughly misleading: autoreconf reports "Libtool library used but LIBTOOL is
  # undefined", and the configure script shipped in the tarball then dies on a syntax error
  # at the expanded LT_PREREQ macro -- pointing at the generated script rather than at the
  # missing tool. No runtime code ships from this.
  "libtool|2.5.4|libtool-2.5.4.tar.xz|"
)

# Run a sysroot binary on the host through CLAY's own loader.
run_clay() { "$prefix/lib/ld-linux-x86-64.so.2" \
    --library-path "$prefix/usr/lib64:$prefix/usr/lib" "$@"; }

# Verify a package's installed binary on the host, on-host via CLAY's loader.
# rc is explicitly captured: the trailing info printf must not determine the
# function's exit status.
verify() {  # $1=pkg $2=ver
  local pkg="$1" ver="$2" out rc=0
  case "$pkg" in
    libtool)   out=$(run_clay "$prefix/usr/bin/libtoolize" --version 2>&1)
               [[ "$out" == *2.5.4* ]] || rc=1 ;;
    m4)        out=$(run_clay "$prefix/usr/bin/m4" --version 2>&1);              [[ "$out" == *"GNU M4) 1.4.19"* ]] || rc=1;;
    ncurses)   cat > "$build_dir/ncurses-smoke.c" <<'EOF'
#include <ncurses.h>
#include <stdio.h>
int main(void) { const char *v = curses_version(); if (!v) return 1; puts(v); return 0; }
EOF
               if "$prefix/bin/$tgt-gcc" "$build_dir/ncurses-smoke.c" \
                       -o "$build_dir/ncurses-smoke" -lncurses >/dev/null 2>&1; then
                   out=$(run_clay "$build_dir/ncurses-smoke" 2>&1) || out+=" (run failed)"
               else
                   out="smoke compile failed (-lncurses)"
                   rc=1
               fi
               [[ "$out" == *"ncurses 6.5"* ]] || rc=1;;
    bash)      out=$(run_clay "$prefix/usr/bin/bash" -c 'echo "BASH-ON-CLAY pid=$$"' 2>&1); [[ "$out" == "BASH-ON-CLAY"* ]] || rc=1;;
    coreutils) out=$(run_clay "$prefix/usr/bin/ls" --version 2>&1);              [[ "$out" == *"ls (GNU coreutils) 9.7"* ]] || rc=1;;
    diffutils) out=$(run_clay "$prefix/usr/bin/diff" --version 2>&1);            [[ "$out" == *"diff (GNU diffutils) 3.11"* ]] || rc=1;;
    file)      out=$(run_clay "$prefix/usr/bin/file" --version 2>&1);            [[ "$out" == *"file-5.46"* ]] || rc=1;;
    findutils) out=$(run_clay "$prefix/usr/bin/find" --version 2>&1);            [[ "$out" == *"find (GNU findutils) 4.10.0"* ]] || rc=1;;
    gawk)      out=$(run_clay "$prefix/usr/bin/gawk" --version 2>&1);            [[ "$out" == *"GNU Awk 5.3.2"* ]] || rc=1;;
    grep)      out=$(run_clay "$prefix/usr/bin/grep" --version 2>&1);            [[ "$out" == *"grep (GNU grep) 3.12"* ]] || rc=1;;
    gzip)      out=$(run_clay "$prefix/usr/bin/gzip" --version 2>&1);            [[ "$out" == *"gzip 1.14"* ]] || rc=1;;
    make)      out=$(run_clay "$prefix/usr/bin/make" --version 2>&1);            [[ "$out" == *"GNU Make 4.4.1"* ]] || rc=1;;
    patch)     out=$(run_clay "$prefix/usr/bin/patch" --version 2>&1);           [[ "$out" == *"GNU patch 2.7.6"* ]] || rc=1;;
    sed)       out=$(run_clay "$prefix/usr/bin/sed" --version 2>&1);             [[ "$out" == *"sed (GNU sed) 4.9"* ]] || rc=1;;
    tar)       out=$(run_clay "$prefix/usr/bin/tar" --version 2>&1);             [[ "$out" == *"tar (GNU tar) 1.35"* ]] || rc=1;;
    xz)        out=$(run_clay "$prefix/usr/bin/xz" --version 2>&1);              [[ "$out" == *"xz (XZ Utils) 5.6.4"* ]] || rc=1;;
    *) echo "ERROR: no verify defined for $pkg" >&2; rc=1;;
  esac
  printf '  verify: %s\n' "${out:-<no output>}" | head -1
  return "$rc"
}

build_one() {  # $1=pkg
  local spec pkg ver file extra
  for spec in "${PKGS[@]}"; do
    IFS='|' read -r pkg ver file extra <<< "$spec"
    [[ "$pkg" == "$1" ]] && break
    pkg=""
  done
  [[ -n "$pkg" ]] || { echo "ERROR: unknown package $1" >&2; exit 1; }

  local dir="$build_dir/$pkg-$ver"
  local marker="$dir/.clay-ok"
  if [[ -f "$marker" ]]; then
    printf 'SKIP %-10s already built+verified\n' "$pkg"
    return 0
  fi

  printf '=== building %s %s (cross, sysroot=%s) ===\n' "$pkg" "$ver" "$prefix"
  rm -rf "$dir"
  mkdir -p "$dir"
  tar -xf "$sources/$file" -C "$dir" --strip-components=1

  pushd "$dir" >/dev/null

  # Per-package build-environment needs.
  case "$pkg" in
    bash)
      # bash compiles host-side generator tools (mkbuiltins, mksyntax, …)
      # with its detected BUILD_CC (the host gcc). Host GCC 16 defaults to
      # C23 where bashansi.h's "typedef … bool" is a syntax error, so pin
      # the build compiler to gnu17. (See docs/toolchain-notes.md.)
      export CC_FOR_BUILD=gcc CFLAGS_FOR_BUILD="-std=gnu17 -O2" ;;
  esac

  # shellcheck disable=SC2086
  CC="$prefix/bin/$tgt-gcc" \
  ./configure --host="$tgt" --build="$host_build" --prefix=/usr \
      --libdir=/usr/lib64 $extra \
      > configure.log 2>&1 \
    || { echo "CONFIGURE FAILED ($pkg) — see $dir/configure.log" >&2; exit 1; }
  make -j"$jobs" > make.log 2>&1 \
    || { echo "MAKE FAILED ($pkg) — see $dir/make.log" >&2; exit 1; }
  make install DESTDIR="$prefix" > install.log 2>&1 \
    || { echo "INSTALL FAILED ($pkg) — see $dir/install.log" >&2; exit 1; }
  # bash's make install does not ship the /bin/sh-style link
  if [[ "$pkg" == bash ]]; then ln -sf bash "$prefix/usr/bin/sh"; fi
  unset CC_FOR_BUILD CFLAGS_FOR_BUILD 2>/dev/null || true
  popd >/dev/null

  verify "$pkg" "$ver" \
    || { echo "VERIFY FAILED ($pkg)" >&2; exit 1; }
  touch "$marker"
  printf 'PASS %-10s %s (cross-built, verified on host via CLAY loader)\n' "$pkg" "$ver"
}

requested=("${@:-all}")
if [[ "${requested[0]}" == "all" ]]; then
  for spec in "${PKGS[@]}"; do build_one "${spec%%|*}"; done
else
  for p in "${requested[@]}"; do build_one "$p"; done
fi
printf 'DONE: temp-tool cross builds for: %s\n' "${requested[*]}"
exit 0