#!/usr/bin/env bash
# Install the Linux UAPI (user-API) headers for the glibc build.
#
# glibc must compile against the kernel's exported headers. This mirrors the
# LFS "linux-headers" step: `make mrproper` then `make headers`, which exports
# only the UAPI headers (no compilation against the kernel tree needed).
#
# Headers land in $PREFIX/include/linux etc. glibc will be pointed at them
# with --with-headers / CPPFLAGS.
#
# Run from any directory: bash scripts/build-linux-headers.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/linux-headers"
prefix="$project_root/toolchain"
src="$sources/linux-6.12.110.tar.xz"

if [[ ! -f "$src" ]]; then
    printf 'ERROR: %s missing — run scripts/fetch-sources.sh first\n' "$src" >&2
    exit 1
fi

rm -rf "$build_dir"
mkdir -p "$build_dir"
tar -xf "$src" -C "$build_dir"

cd "$build_dir"/linux-6.12.110
make mrproper
make headers
# Keep only installed headers (drop scripts/aux files that end up in usr/include).
find usr/include -type f ! -name '*.h' -delete
# Install into the SYSRoot ($PREFIX/usr/include), NOT $PREFIX/include — that
# directory is reserved for gcc's host-side deps (gmp/mpfr/mpc headers).
mkdir -p "$prefix/usr/include"
cp -rv usr/include/. "$prefix/usr/include"/

# --- verification -----------------------------------------------------------
for h in "$prefix/usr/include/linux/version.h" "$prefix/usr/include/asm/unistd_64.h" \
         "$prefix/usr/include/asm-generic/unistd.h"; do
    if [[ -f "$h" ]]; then
        printf 'OK  %s\n' "$h"
    else
        printf 'FAIL missing %s\n' "$h" >&2
        exit 1
    fi
done
printf 'PASS: Linux UAPI headers installed in %s/usr/include\n' "$prefix"
exit 0