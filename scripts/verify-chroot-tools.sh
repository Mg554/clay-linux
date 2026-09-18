#!/usr/bin/env bash
# Phase 2, milestone: temporary tools usable inside the CLAY chroot.
#
# Refreshes rootfs/ from the sysroot (picks up newly built temp tools),
# rebuilds /etc, then runs a REAL multi-tool pipeline inside the chroot
# (bash, make, gzip, grep, xz, awk, tar …, all CLAY binaries running under
# CLAY's own loader) and confirms ldconfig produced the loader cache.
#
# Run from any directory: bash scripts/verify-chroot-tools.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
rootfs="$project_root/rootfs"

bash "$project_root/scripts/init-rootfs.sh"
bash "$project_root/scripts/init-etc.sh"
bash "$project_root/scripts/chroot-clay.sh" --smoke
# First boot of a fresh rootfs: populate the loader cache (glibc ldconfig
# reads /etc/ld.so.conf; must run again after every rootfs refresh).
bash "$project_root/scripts/chroot-clay.sh" /sbin/ldconfig >/dev/null 2>&1 \
    || fail 'ldconfig inside chroot'

rc=0
fail() { printf 'FAIL %s\n' "$1" >&2; rc=1; }

out=$(bash "$project_root/scripts/chroot-clay.sh" /bin/sh -c '
    set -e
    export PATH="/usr/bin:/bin"
    echo "CHROOT-TOOLS-MARKER"
    make --version | head -1
    echo "hello-clay" | gzip | gzip -d
    printf "grep-me\nskip\n" | grep -c "grep-me"
    awk "BEGIN { print 40 + 2 }"
    cd /tmp && printf "tar-xz-data\n" > payload.txt \
        && tar -cf payload.tar payload.txt && xz payload.tar \
        && xz -d < payload.tar.xz | tar -xO payload.txt
    sed s/data/OK/ payload.txt
 2>&1' 2>&1) || true
printf '== inside-chroot tool run ==\n%s\n' "$out"

printf '%s\n' "$out" | grep -q 'CHROOT-TOOLS-MARKER' || fail 'chroot marker'
printf '%s\n' "$out" | grep -q 'GNU Make 4.4.1'      || fail 'make'
printf '%s\n' "$out" | grep -q 'hello-clay'          || fail 'gzip round-trip'
printf '%s\n' "$out" | grep -q '^1$'                 || fail 'grep -c'
printf '%s\n' "$out" | grep -q '^42$'                || fail 'awk'
printf '%s\n' "$out" | grep -q 'tar-xz-OK'           || fail 'tar+xz round-trip'

[[ -f "$rootfs/etc/ld.so.cache" ]] || fail 'ld.so.cache missing'

[[ "$rc" -eq 0 ]] || exit 1
printf 'PASS: temp tools usable inside CLAY chroot (%s bytes loader cache).\n' \
    "$(wc -c < "$rootfs/etc/ld.so.cache")"
exit 0