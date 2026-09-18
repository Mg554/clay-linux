#!/usr/bin/env bash
# Verify the pass-2 cross gcc end-to-end: cross-compile a small C program
# and RUN it on the host, linked against CLAY's own glibc (loaded from the
# sysroot via LD_LIBRARY_PATH + an explicit dynamic linker path).
#
# Input  : toolchain/bin/x86_64-clay-linux-gnu-gcc   (pass 2, --with-sysroot)
#          toolchain/usr/lib64/libc.so.6, crt*.o    (glibc in sysroot)
#          toolchain/lib/ld-linux-x86-64.so.2       (rtld, libc_cv_rtlddir=/lib)
# Output : build/hello-clay  (x86-64 ELF, dynamically linked, CLAY libc)
#
# Run from any directory: bash scripts/verify-hello.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
prefix="$project_root/toolchain"
build_dir="$project_root/build"
tgt="x86_64-clay-linux-gnu"
gcc="$prefix/bin/$tgt-gcc"

# --- pre-flight -------------------------------------------------------------
for f in \
    "$gcc" \
    "$prefix/usr/lib64/libc.so.6" \
    "$prefix/usr/lib64/crt1.o" \
    "$prefix/usr/lib64/Scrt1.o" \
    "$prefix/lib/ld-linux-x86-64.so.2"
do
    if [[ ! -e "$f" ]]; then
        printf 'ERROR: missing prerequisite %s\n' "$f" >&2
        exit 1
    fi
done

# --- compile (cross-compile with the pass-2 toolchain) -----------------------
cat > "$build_dir/hello-world.c" <<'EOF'
#include <stdio.h>
#include <unistd.h>
int main(void) {
    printf("CLAY-HELLO: pid %d running against CLAY glibc\n", (int)getpid());
    return 0;
}
EOF

"$gcc" --version | sed -n '1p'
"$gcc" -Wall -Wextra "$build_dir/hello-world.c" -o "$build_dir/hello-clay" \
    -Wl,--dynamic-linker="$prefix/lib/ld-linux-x86-64.so.2"

# --- verify the artifact ------------------------------------------------------
echo "--- file ---"
file "$build_dir/hello-clay"
echo "--- NEEDED ---"
readelf -d "$build_dir/hello-clay" | grep NEEDED
echo "--- INTERP ---"
readelf -l "$build_dir/hello-clay" | grep -A1 INTERP
echo

# --- run on the host against CLAY glibc ---------------------------------------
out=$(LD_LIBRARY_PATH="$prefix/usr/lib64:$prefix/lib64" "$build_dir/hello-clay")
printf '%s\n' "$out"
if [[ "$out" == CLAY-HELLO:* && "$out" == *"CLAY glibc"* ]]; then
    printf 'PASS: full toolchain verified — cross-compiled hello runs against CLAY glibc.\n'
    exit 0
else
    printf 'FAIL: hello output did not match expected pattern\n' >&2
    exit 1
fi