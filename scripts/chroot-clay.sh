#!/usr/bin/env bash
# Phase 2, milestone 3: enter the CLAY rootfs — a chroot-like environment via
# bubblewrap, unprivileged (root inside a user namespace). Decision 0003.
#
# Usage:
#   bash scripts/chroot-clay.sh --smoke      # self-check (exec + uid 0)
#   bash scripts/chroot-clay.sh [cmd [args]] # run cmd inside rootfs
#                                           # (default /bin/sh once bash exists)
#
# The rootfs is bound read-WRITE so package builds inside can install files;
# /tmp and /run are ephemeral tmpfs so the tree stays clean.
#
# Env extras:
#   CLAY_BWRAP_BINDS — extra bwrap args for build drivers, e.g.
#       CLAY_BWRAP_BINDS="--ro-bind $PWD/sources /sources --bind $PWD/build /build"
#     (word-split by design; only trusted callers set this)
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sysroot="$project_root/toolchain"
bwrap=$(command -v bwrap) || { echo 'ERROR: bwrap not found' >&2; exit 1; }
tgt="x86_64-clay-linux-gnu"

[[ -d "$rootfs/usr" ]] || { echo 'ERROR: run scripts/init-rootfs.sh first' >&2; exit 1; }

# --- self-check ---------------------------------------------------------------
if [[ "${1:-}" == --smoke ]]; then
    cat > "$rootfs/usr/bin/chroot-smoke.c" <<'EOF'
#include <stdio.h>
#include <unistd.h>
int main(void) {
    if (geteuid() != 0) { puts("CHROOT-NOTROOT"); return 1; }
    puts("CHROOT-OK");
    return 0;
}
EOF
    "$sysroot/bin/$tgt-gcc" "$rootfs/usr/bin/chroot-smoke.c" -o "$rootfs/usr/bin/chroot-smoke"
    rm -f "$rootfs/usr/bin/chroot-smoke.c"
    out=$("$bwrap" --unshare-user --uid 0 --gid 0 \
            --bind "$rootfs" / --proc /proc --dev /dev \
            --tmpfs /tmp --tmpfs /run --chdir / \
            /usr/bin/chroot-smoke 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
    printf '%s\n' "$out"
    [[ "$out" == CHROOT-OK ]] || { echo 'FAIL: chroot smoke mismatch' >&2; exit 1; }
    echo 'PASS: CLAY chroot environment usable (uid 0 inside, rootfs rw).'
    exit 0
fi

cmd="${1:-/bin/sh}"
shift 2>/dev/null || true

exec "$bwrap" \
    --unshare-user --uid 0 --gid 0 \
    --bind "$rootfs" / \
    --proc /proc --dev /dev \
    --tmpfs /tmp --tmpfs /run \
    ${CLAY_BWRAP_BINDS:-} \
    --chdir / \
    "$cmd" "$@"