#!/usr/bin/env bash
# Build the bootstrap numeric libraries (GMP, MPFR, MPC) that GCC needs.
#
# Built natively (host arch) and STATIC into the CLAY toolchain prefix so the
# cross gcc builds can link them without runtime LD_LIBRARY_PATH games.
# This keeps the build independent of any host -devel packages.
#
# Order matters: gmp -> mpfr (needs gmp) -> mpc (needs gmp+mpfr).
# Input tarballs must be fetched/verified by scripts/fetch-sources.sh.
#
# Run from any directory: bash scripts/build-gmp-mpfr-mpc.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources="$project_root/sources"
build_dir="$project_root/build/gmp-mpfr-mpc"
prefix="$project_root/toolchain"

jobs=$(getconf _NPROCESSORS_ONLN); jobs=${jobs:-1}

# GCC 16 defaults to C23, where `void g(){}` means "no parameters". GMP 6.3.0's
# configure test uses an old-style `void g(){}` + 6-arg call, which C23 rejects
# with a hard error ("too many arguments"), so its "long long reliability test"
# fails and configure aborts. Building in GNU17 (last standard allowing the
# old-style form) fixes it. Applied to all three libs for consistency.
# -fPIC: static-only libs are linked into PIE executables by the default-pie
# compilers (cross gcc and the pass-2-native gcc both use --enable-default-pie);
# non-PIC .a members make gcc's configure gmp/mpfr/mpc link test fail with
# "relocation R_X86_64_32 ... can not be used when making a PIE object".
export CFLAGS="-std=gnu17 -O2 -fPIC"

# package_name:version:filename
packages=(
    "gmp:6.3.0:gmp-6.3.0.tar.xz"
    "mpfr:4.2.2:mpfr-4.2.2.tar.xz"
    "mpc:1.4.1:mpc-1.4.1.tar.xz"
)

rm -rf "$build_dir"
mkdir -p "$build_dir"

for entry in "${packages[@]}"; do
    name=${entry%%:*}
    rest=${entry#*:}
    ver=${rest%%:*}
    file=${rest#*:}
    src="$sources/$file"
    if [[ ! -f "$src" ]]; then
        printf 'ERROR: %s missing — run scripts/fetch-sources.sh first\n' "$src" >&2
        exit 1
    fi
    printf '== Building %s %s ==\n' "$name" "$ver"
    rm -rf "$build_dir/$name-$ver"
    mkdir -p "$build_dir/$name-$ver"
    tar -xf "$src" -C "$build_dir"
    cd "$build_dir/$name-$ver"
    mkdir -p build && cd build

    case "$name" in
        gmp)
            ../configure --prefix="$prefix" --disable-shared --enable-static ;;
        mpfr)
            ../configure --prefix="$prefix" --disable-shared --enable-static \
                --with-gmp="$prefix" ;;
        mpc)
            ../configure --prefix="$prefix" --disable-shared --enable-static \
                --with-gmp="$prefix" --with-mpfr="$prefix" ;;
    esac

    make -j"$jobs"
    make install
    printf '== %s %s installed ==\n' "$name" "$ver"
done

# --- verification -----------------------------------------------------------
ok=1
for lib in libgmp.a libmpfr.a libmpc.a; do
    if [[ -f "$prefix/lib/$lib" ]]; then
        printf 'OK  %s/%s\n' "$prefix/lib" "$lib"
    else
        printf 'FAIL missing %s/%s\n' "$prefix/lib" "$lib" >&2
        ok=0
    fi
done
[[ "$ok" -eq 1 ]] || exit 1
printf 'PASS: GMP/MPFR/MPC static libraries installed in %s\n' "$prefix/lib"
exit 0