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
#   CLAY_NO_FCHMODAT2_COMPAT — set to 1 to skip the fchmodat2 compatibility shim
#     (see below). Default is to use it.
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"
sysroot="$project_root/toolchain"
bwrap=$(command -v bwrap) || { echo 'ERROR: bwrap not found' >&2; exit 1; }
tgt="x86_64-clay-linux-gnu"

# --- fchmodat2 compatibility, for the BUILD sandbox only --------------------------------
#
# CLAY's glibc is 2.44 and implements `fchmodat@@GLIBC_2.4` as one unconditional syscall
# of number 452 (fchmodat2) with no fallback. fchmodat2 was added in Linux 6.6; this host
# runs 6.1.0-52-amd64. So EVERY path-based mode change by a CLAY binary inside this
# sandbox fails with ENOSYS -- coreutils `chmod`, `install`, `tar` alike -- and the
# packaging driver dies at its first unguarded chmod with
#     chmod: changing permissions of '...': Function not implemented
# The full measurement is in scripts/fchmodat2-compat.c.
#
# scripts/fchmodat2-compat.c supplies exactly the fallback glibc omits and is preloaded
# into the sandbox. It changes nothing about what the build produces; it only lets the
# build finish on a kernel older than the one CLAY's own userspace assumes.
#
# Why it is built with the HOST compiler and not the cross toolchain: a binary linked
# against CLAY's glibc would import the same broken fchmodat. The host's is 2.36, which
# has neither syscall number, hence the explicit constants in the C file.
#
# If there is no usable host C compiler the build proceeds WITHOUT the shim -- i.e. it
# fails exactly as it does today, at the same place -- and says so loudly. Silently
# changing PATH or removing the failing chmod would be the wrong answer.
compat_extras=""
compat_note=""
case "${CLAY_BWRAP_BINDS:-}" in
    */build*|/build)
        if [ "${CLAY_NO_FCHMODAT2_COMPAT:-0}" != 1 ]; then
            shimdir="$project_root/build/.sandbox-lib"
            shimso="$shimdir/fchmodat2-compat.so"
            mkdir -p "$shimdir"
            hostcc=${CC:-}
            if [ -z "$hostcc" ] || ! command -v "$hostcc" >/dev/null 2>&1; then
                hostcc=$(command -v cc || command -v gcc || true)
            fi
            if [ -n "$hostcc" ] && "$hostcc" -shared -fPIC -O2 -Wall \
                    -o "$shimso.tmp.$$" "$project_root/scripts/fchmodat2-compat.c" 2>"$shimdir.err.$$"; then
                mv -f "$shimso.tmp.$$" "$shimso"
                rm -f "$shimdir.err.$$"
                compat_extras="--ro-bind $shimdir /build/.sandbox-lib --setenv LD_PRELOAD /build/.sandbox-lib/fchmodat2-compat.so"
            else
                rm -f "$shimso.tmp.$$" "$shimdir.err.$$"
                compat_note="WARNING: no fchmodat2 compatibility shim could be built ($hostcc)."
                compat_note="$compat_note On a host kernel older than 6.6 every chmod by a CLAY"
                compat_note="$compat_note binary in the sandbox fails with ENOSYS and the build"
                compat_note="$compat_note will fail at the first one. See scripts/fchmodat2-compat.c."
            fi
        fi
        ;;
esac
[ -z "$compat_note" ] || printf '%s\n' "$compat_note" >&2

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
    ${CLAY_BWRAP_BINDS:-} $compat_extras \
    --chdir / \
    "$cmd" "$@"