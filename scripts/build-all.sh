#!/usr/bin/env bash
# build-all.sh — full from-zero build of CLAY, one command, in dependency
# order. This is the release gate: the v0.1.0 rehearsal runs it in a clean
# checkout and then verify-all.sh proves every phase's artifacts.
#
# Order (each step is itself self-verifying; rerunning any step is safe):
#   Phase 1 (cross, host):        binutils -> gmp/mpfr/mpc -> gcc-pass1 ->
#                                 kernel headers -> glibc -> gcc-pass2 -> hello
#   Phase 2 prep (cross->target): temp tools, target-bound binutils, the
#                                 chroot bootstrap gcc, rootfs settle+probe
#   Phase 2 self-hosting:         pass1 native (binutils/gcc),
#                                 pass2 native (python/libs/glibc/tools),
#                                 base packages
#   Phase 3-5:                    kernel+initramfs, packages, image, verify
#
# Usage:
#   bash scripts/build-all.sh            # everything
#   bash scripts/build-all.sh --steps    # print the ordered plan, run nothing
#   RESUME_FROM=12 bash scripts/build-all.sh  # skip steps 1..11 (artifacts
#                                             #  must already exist; steps
#                                             #  are not re-run)
# Log the run: bash scripts/build-all.sh 2>&1 | tee build-all.log
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
resume_from=${RESUME_FROM:-1}

steps=(
  "fetch-sources.sh"
  "build-binutils-pass1.sh"
  "build-gmp-mpfr-mpc.sh"
  "build-gcc-pass1.sh"
  "build-linux-headers.sh"
  "build-glibc.sh"
  "build-gcc-pass2.sh"
  "verify-hello.sh"
  "build-temp-tools.sh|all"        # 15 temp tools, cross, into the sysroot
  "build-binutils-pass2.sh"          # target-bound as/ld (runs in chroot)
  "build-gcc-pass2-native.sh"        # chroot bootstrap compiler
  "verify-chroot-tools.sh"           # settle rootfs from sysroot + in-chroot probe
  "chroot-pass1-native.sh"           # CLAY builds CLAY: native binutils/gcc
  "chroot-pass2-native.sh"           # native python/libs/glibc/15 tools/perl
  "chroot-base-packages.sh"          # util-linux e2fsprogs procps iproute2 vim
  "chroot-build-kernel.sh"           # bzImage + busybox initramfs
  "chroot-pkg-all.sh"                # 31 runtime packages -> packages/*.clay
  "mkunion.sh"                       # verified install -> build/phase2-native/clay.img
  "verify-all.sh"                    # every per-phase verifier + both QEMU boots
)

if [[ "${1:-}" == "--steps" ]]; then
    n=0
    for s in "${steps[@]}"; do
        if [[ "$s" == *"|"* ]]; then printf '%2d  %s %s\n' $(( ++n )) "${s%%|*}" "${s#*|}"; else printf '%2d  %s\n' $(( ++n )) "$s"; fi
    done
    exit 0
fi

echo "== build-all: ${#steps[@]} steps, resume_from=$resume_from (CLAY_JOBS=${CLAY_JOBS:-auto}) =="
for i in "${!steps[@]}"; do
    n=$(( i + 1 ))
    (( n >= resume_from )) || continue
    cmd=${steps[$i]}
    # steps may carry arguments ("build-temp-tools.sh all"); split script|args
    if [[ "$cmd" == *"|"* ]]; then
        script=${cmd%%|*}
        args=${cmd#*|}
    else
        script=$cmd
        args=""
    fi
    echo "==> step $n/$(( ${#steps[@]} )): $script $args"
    t0=$(date +%s)
    # shellcheck disable=SC2086  # args deliberately word-split (fixed flags only)
    bash "$project_root/scripts/$script" $args
    t1=$(date +%s)
    echo "==> step $n done ($(( t1 - t0 ))s)"
done
echo "ALL BUILD STEPS COMPLETE"