#!/usr/bin/env bash
# watchdog.sh — continuous progress monitor for long CLAY builds.
#
# The build driver (chroot-pkg-all.sh) can run for hours.  Rather than polling
# it by hand, run this alongside it:
#
#     bash scripts/chroot-pkg-all.sh > /tmp/build.out 2>&1 &
#     bash scripts/watchdog.sh /tmp/build.out            # follow that log
#
# It prints a one-line status on every change, so an idle log means "no
# progress" rather than "watchdog died".  It exits non-zero if the watched log
# shows a failure signature, so it can gate a pipeline.
#
# Usage: watchdog.sh <logfile> [interval-seconds]
set -uo pipefail

log=${1:?usage: watchdog.sh <logfile> [interval]}
interval=${2:-30}
rc=0

# Patterns that mean the build is in trouble, not merely verbose.
fail_re='^(FAIL|FATAL)|I/O error|Disk quota exceeded|cannot stat|Error is not recoverable|malformed patch|ninja: build stopped|make.*\*\*\*'

last_line=""
last_pkg=""

emit() {  # emit <kind> <message>
    printf '%s  %-5s %s\n' "$(date '+%H:%M:%S')" "$1" "$2"
}

while :; do
    if [ ! -f "$log" ]; then
        emit WAIT "log not created yet: $log"
        sleep "$interval"
        continue
    fi

    # A completion/failure verdict from the log is terminal.
    if grep -qE '^PASS: (packaging complete|dependency closure)' "$log" 2>/dev/null; then
        emit DONE "packaging complete + dependency closure PASS"
        exit 0
    fi
    if grep -qE "$fail_re" "$log" 2>/dev/null; then
        emit FAIL "failure signature in log — last line:"
        grep -nE "$fail_re" "$log" | tail -3
        exit 1
    fi
    if [ ! -d /proc/"$(pgrep -f 'bash scripts/chroot-pkg-all.sh' | head -1)" ] 2>/dev/null \
       && ! pgrep -f 'bash scripts/chroot-pkg-all.sh' >/dev/null 2>&1; then
        # Driver gone without a PASS verdict: report and stop.
        emit STOP "driver no longer running and no PASS verdict was logged"
        tail -3 "$log"
        exit 1
    fi

    # Progress: report the current package, or heartbeat if unchanged.
    cur=$(grep -oE '^== pkg: [a-z0-9._+-]+( [0-9][^ ]*)*' "$log" 2>/dev/null | tail -1)
    if [ -n "$cur" ] && [ "$cur" != "$last_pkg" ]; then
        n=$(grep -c '^== pkg:' "$log" 2>/dev/null)
        emit PKG "$cur  [$n started]"
        last_pkg=$cur
    else
        line=$(tail -1 "$log" 2>/dev/null)
        if [ "$line" != "$last_line" ]; then
            emit .. "${line:0:78}"
            last_line=$line
        fi
    fi
    sleep "$interval"
done
