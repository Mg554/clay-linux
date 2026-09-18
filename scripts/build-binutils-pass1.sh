#!/usr/bin/env bash
# Build binutils pass 1: the cross assembler/linker for the CLAY target triplet.
#
# Produces the first half of the cross toolchain: a binutils that targets
# x86_64-clay-linux-gnu and runs on the host. Input tarballs must already be
# fetched and verified by scripts/fetch-sources.sh (see docs/versions.md).
#
# Run from any directory: bash scripts/build-binutils-pass1.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/binutils-pass1"
prefix="$project_root/toolchain"          # cross toolchain install prefix (gitignored)
tgt="x86_64-clay-linux-gnu"               # CLAY target triplet
src="$sources/binutils-2.46.1.tar.xz"     # pinned in docs/versions.md

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

if [[ ! -f "$src" ]]; then
    printf 'ERROR: %s missing — run scripts/fetch-sources.sh first\n' "$src" >&2
    exit 1
fi

rm -rf "$build_dir"
mkdir -p "$build_dir"
tar -xf "$src" -C "$build_dir"

cd "$build_dir"/binutils-2.46.1
mkdir -p build && cd build
../configure \
    --prefix="$prefix" \
    --target="$tgt" \
    --with-sysroot \
    --disable-nls \
    --disable-werror \
    --enable-default-hash-style=gnu
make -j"$jobs"
make install

# --- verification -----------------------------------------------------------
probe="$prefix/bin/$tgt-ld"
if [[ -x "$probe" ]] && "$probe" --version 2>/dev/null | grep -q 'GNU ld'; then
    printf 'PASS: cross binutils installed.\n'
    "$probe" --version
    exit 0
fi
printf 'FAIL: cross binutils verification failed (%s missing or wrong).\n' "$probe" >&2
exit 1