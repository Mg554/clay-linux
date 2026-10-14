#!/bin/bash
# Resolve a protected release image to a DISPOSABLE writable copy, and prove the substitution.
#
# Why this exists
# ---------------
# Four separate call sites passed $native/clay.img straight to QEMU as a read-write virtio
# drive. The guest's writes therefore landed in the release artifact itself, which is exactly
# the failure mode scripts/verify-login.sh:40-47 documents ("one of the two ways the release
# artifact has been corrupted") and then guards against. Failing to guard one path is not a
# local mistake; it silently invalidates the artifact every subsequent gate measures.
#
# Contract
# --------
#   boot-disposable.sh <release-artifact> <label>  ->  prints the disposable path on stdout
#
# It exits non-zero -- refusing to launch -- if isolation cannot be established. It never
# modifies, truncates, or replaces the source image: the copy is made with cp --reflink so a
# CoW filesystem shares blocks rather than duplicating 4.9 GB, and the source stays open
# read-only for the duration of the copy.
#
# The proof is not "the paths differ". The guard is run against the argv that will actually
# be launched, so a symlink, a hardlink, or a bind mount that resolves to the artifact is
# caught by realpath AND inode, per scripts/boot-isolation-guard.py.
set -eu

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
guard="$root/scripts/boot-isolation-guard.py"

ART=${1:?usage: boot-disposable.sh <release-image> <label>}
LABEL=${2:?usage: boot-disposable.sh <release-image> <label>}

[ -f "$ART" ] || { echo "boot-disposable: no such image: $ART" >&2; exit 1; }

# A disposable belongs in scratch, never next to the artifact it is derived from: the same
# directory would make it a candidate for the next "which of these is the release?" mistake.
DISP="${CLAY_BOOT_SCRATCH:-$root/build/scratch}/$LABEL-boot.img"
mkdir -p "$(dirname "$DISP")"

# The copy is disposable by construction, so an existing one is overwritten without
# ceremony. What it must never be is the artifact itself, or a link to it.
if [ -e "$DISP" ]; then
    _a=$(realpath "$ART"); _d=$(realpath "$DISP")
    if [ "$_a" = "$_d" ] || [ "$(stat -c %i "$_a")" = "$(stat -c %i "$_d")" ]; then
        echo "boot-disposable: REFUSING: $DISP resolves to the release artifact" >&2
        exit 1
    fi
    rm -f "$DISP"
fi

cp --reflink=auto "$ART" "$DISP" 2>/dev/null || cp "$ART" "$DISP"

# Prove the substitution on the argv that will actually launch.
# stdout of this block is redirected to stderr as a UNIT. Redirecting individual print()
# calls is not enough: the caller captures stdout to obtain the boot path, so every byte
# the guard writes there becomes part of that path. That is the bug being fixed -- the
# banner landed in boot_img and was then handed to QEMU as a -drive file argument.
# The only thing this script emits on stdout is the `printf ... "$DISP"` below.
python3 - "$guard" "$ART" -drive "format=raw,file=$DISP,if=virtio" <<'PYGUARD' >&2
import sys, importlib.util
spec = importlib.util.spec_from_file_location("bg", sys.argv[1])
bg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bg)
g = bg.BootGuard(sys.argv[2], label="boot-disposable")
g.report()
for t, real in g.check_argv(sys.argv[3:]):
    print(f"[guard]   boot target {t} -> {real}", file=sys.stderr)
# A refusal inside the guard raises/exits non-zero; reaching here means the invariant held.
print("[guard]   invariant holds: RELEASE_ARTIFACT != BOOT_TARGET", file=sys.stderr)
PYGUARD

printf '%s\n' "$DISP"
