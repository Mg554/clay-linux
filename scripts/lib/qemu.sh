#!/usr/bin/env bash
# scripts/lib/qemu.sh — resolve ONE qemu-system-x86_64 that can actually run this project's
# boot tests. Sourced, never executed (the exception is the self-run at the bottom, which exists
# so a non-shell caller can ask the same question and get the same answer).
#
# WHY THIS EXISTS
# ---------------
# Every boot in this project attaches `-netdev user,id=net0`. That backend is a COMPILE-TIME
# choice inside QEMU, not a runtime package: a host can have a perfectly good, current,
# KVM-capable qemu-system-x86_64 first on PATH whose `-netdev help` does not list `user`
# (QEMU 11 dropped slirp in favour of the passthru backend `passt`). The boot then dies during
# argument parsing, before a single line of guest output exists:
#
#     qemu-system-x86_64: -netdev user,id=net0: network backend 'user' is not compiled into
#     this binary
#
# and a gate that only asks "is there a qemu-system-x86_64?" reports the host as ready for a
# boot it cannot perform. `scripts/verify-uefi.sh` asserts CLAY-NET-OK, so on such a host it
# could not pass no matter how healthy the image is. Two choices were available: drop the NIC
# (which deletes the thing the gate measures) or pick a binary that has it. This is the second.
#
# CONTRACT
#   clay_resolve_qemu       prints the path of a qemu-system-x86_64 whose `-netdev help` lists
#                           `user`; exits non-zero, loudly, with every probe it ran, if none.
#   clay_resolve_qemu_any   the same, for the ONE call site that attaches no NIC at all: it
#                           still refuses a binary that cannot be run, because that is a broken
#                           QEMU rather than a QEMU without a network backend.
#
# SELECTION ORDER — this is the whole of the policy, and there is nothing else:
#   1. $QEMU, if set. An explicit override is honoured EXCLUSIVELY; no fallback past it. A
#      missing or unusable override is a configuration error and is reported as one, because
#      silently booting a different binary than the operator asked for is the same class of
#      mistake as writing to the wrong image.
#   2. the first qemu-system-x86_64 on PATH that has the backend (PATH order, not version),
#   3. /usr/bin/qemu-system-x86_64 — the distribution package, whatever PATH says.
# A candidate that fails the probe is reported and skipped. It is never quietly accepted, and
# a NIC is never silently dropped: if nothing qualifies, this fails instead.
#
# The chosen binary and its version are announced on STDERR, so every script's log records which
# QEMU produced the evidence. STDOUT carries only the path: callers capture it in a command
# substitution, and boot-disposable.sh already teaches that anything else on stdout becomes
# part of a path.
#
# shellcheck shell=bash

# _clay_qemu_probe BINARY — run `BINARY -netdev help`, keep the raw output in
# _CLAY_QEMU_PROBE. Returns 0 when it lists `user` (one backend per line), 1 when it does not,
# 2 when the binary could not be run at all.
_clay_qemu_probe() {
    _CLAY_QEMU_PROBE=
    _CLAY_QEMU_PROBE=$("$1" -netdev help 2>&1) || return 2
    printf '%s\n' "$_CLAY_QEMU_PROBE" | grep -qx 'user'
}

_clay_qemu_version() { "$1" --version 2>&1 | head -1; }

_clay_qemu_report_probe() {
    if [ -n "${_CLAY_QEMU_PROBE:-}" ]; then
        printf '%s\n' "$_CLAY_QEMU_PROBE" | sed 's/^/[qemu]     | /' >&2
    else
        printf '%s\n' '[qemu]     | (no output from -netdev help)' >&2
    fi
}

_clay_qemu_announce() { printf '[qemu] using %s -- %s\n' "$1" "$(_clay_qemu_version "$1")" >&2; }

# _clay_qemu_resolve NEEDS — NEEDS is "user" or "none"; the whole resolver, parameterised so
# the two entry points below cannot drift apart.
_clay_qemu_resolve() {
    local need=$1 cand rc
    local -a seen=()

    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        if printf '%s\n' "${seen[@]}" | grep -qxF -- "$cand"; then continue; fi
        seen+=("$cand")

        if [ "$need" = none ]; then
            # No backend is required; a binary that cannot answer `-netdev help` is still broken.
            if _clay_qemu_probe "$cand"; then rc=0; else rc=$?; fi
        elif _clay_qemu_probe "$cand"; then
            rc=0
        else
            rc=$?
        fi
        if [ "$need" = none ] && [ "$rc" -eq 1 ]; then
            rc=0     # answers `-netdev help`, just without `user` — fine for a caller with no NIC
        fi

        if [ "$rc" -eq 0 ]; then
            _clay_qemu_announce "$cand"
            printf '%s\n' "$cand"
            return 0
        fi

        if [ "$rc" -eq 2 ]; then
            printf '[qemu] REJECTED %s: the binary could not be run\n' "$cand" >&2
        else
            printf '[qemu] REJECTED %s: -netdev help does not list the user-mode backend\n' "$cand" >&2
        fi
        _clay_qemu_report_probe
    done < <(
        if [ -n "${QEMU:-}" ]; then
            printf '%s\n' "$QEMU"          # an override is the whole candidate list
        else
            type -a -p qemu-system-x86_64 2>/dev/null || true
            printf '%s\n' /usr/bin/qemu-system-x86_64
        fi
    )

    if [ -n "${QEMU:-}" ]; then
        printf '[qemu] ERROR: QEMU=%s was set, and an override is honoured exclusively -- no\n' "$QEMU" >&2
        printf '[qemu] ERROR: fallback past it was attempted. Unset QEMU to search this host instead.\n' >&2
    else
        printf '[qemu] ERROR: none of the qemu-system-x86_64 on this host has the `-netdev user`\n' >&2
        printf '[qemu] ERROR: backend that every boot script attaches. Dropping the NIC would delete\n' >&2
        printf '[qemu] ERROR: the assertion that measures it, so this fails instead. Install a QEMU\n' >&2
        printf '[qemu] ERROR: built with slirp (Debian: qemu-system-x86), or point QEMU=<path> at one.\n' >&2
    fi
    return 1
}

# Resolve a QEMU that can attach a user-mode NAT NIC. Prints its path on stdout.
clay_resolve_qemu() { _clay_qemu_resolve user; }

# Resolve a QEMU for a script that attaches no NIC. Prints its path on stdout.
clay_resolve_qemu_any() { _clay_qemu_resolve none; }

# Askable from Python too: `bash scripts/lib/qemu.sh` prints the path, or fails with the report.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    clay_resolve_qemu
    exit $?
fi