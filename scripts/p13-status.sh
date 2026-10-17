#!/usr/bin/env bash
# p13-status.sh — 30-minute status snapshots of the running Phase 12/13 packaging run.
#
# Writes one block to build/p13-status.log every 30 min, so there is a durable
# timeline to consult instead of relying on ad-hoc check-ins. Exits when the
# driver finishes, after recording the final verdict.
set -uo pipefail
cd /mnt/WD/testproject || exit 1
# Rotate per run so the file always describes the CURRENT run; a stale
# FAIL from a previous run must never be mistaken for the live verdict.
LOG=build/p13-status.log
ROT=build/p13-status.$(date +%Y%m%d-%H%M).log
[ -f "$LOG" ] && mv "$LOG" "$ROT" 2>/dev/null
# Point this at the log of the run you want to watch:
#   BUILD_LOG=${TMPDIR:-/tmp}/p13-final.out bash scripts/p13-status.sh
BUILD_LOG=${BUILD_LOG:-${TMPDIR:-/tmp}/p13-final.out}

snapshot() {
    local n done_pkgs live
    # grep -c prints 0 AND exits 1 on no match, so `|| echo 0` makes a two-line string.
    n=$(grep -c '^== pkg:' "$BUILD_LOG" 2>/dev/null || true); n=${n:-0}
    done_pkgs=$(grep -c '^SIG  OK' "$BUILD_LOG" 2>/dev/null || true); done_pkgs=${done_pkgs:-0}
    live=$(ls packages/*.clay 2>/dev/null | wc -l)
    {
        echo "================ $(date '+%Y-%m-%d %H:%M:%S') ================"
        echo "  driver running : $(pgrep -cf chroot-pkg-all 2>/dev/null || true) proc(s)"
        echo "  packages built : $n"
        echo "  current        : $(grep -oE '^== pkg: [a-z0-9._+-]+' "$BUILD_LOG" 2>/dev/null | tail -1)"
        echo "  packed .clay   : $live"
        echo "  disk           : $(df -h /mnt/WD | tail -1 | awk '{print $3" used, "$4" free"}')"
        if [ ! -f "$BUILD_LOG" ]; then
            echo "  VERDICT        : (no build log wired up)"
        elif grep -qE '^PASS: (packaging complete|dependency closure)' "$BUILD_LOG" 2>/dev/null; then
            echo "  VERDICT        : PASS"
        elif grep -qE '^(FAIL|FATAL)|I/O error|Disk quota' "$BUILD_LOG" 2>/dev/null; then
            echo "  VERDICT        : FAIL -- $(grep -nE '^(FAIL|FATAL)' "$BUILD_LOG" | tail -1)"
        else
            echo "  VERDICT        : (in progress)"
        fi
        echo
    } >> "$LOG"
}

while pgrep -f 'bash scripts/chroot-pkg-all.sh' >/dev/null 2>&1; do
    snapshot
    sleep 1800
done
snapshot
echo "--- driver exited; final verdict recorded ---" >> "$LOG"
