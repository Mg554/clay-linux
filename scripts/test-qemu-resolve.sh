#!/usr/bin/env bash
# test-qemu-resolve.sh — host-side self-test for scripts/lib/qemu.sh.
#
# The resolver decides which QEMU boots the guest. A resolver that is wrong in the permissive
# direction is worse than no resolver at all: it would let a boot start with a binary that
# cannot attach `-netdev user`, and the gate that measures CLAY-NET-OK would fail with a
# message about the guest instead of about the host. So every branch is exercised here,
# including the ones that must FAIL, and the failure is watched happening rather than assumed.
#
# Nothing here needs a real QEMU for the policy cases: stand-ins print `-netdev help` output of
# a chosen shape. That is what makes the three contract cases reproducible on any host:
#   1. QEMU=/nonexistent                       -> must fail, and must NOT fall back to PATH
#   2. PATH's first qemu-system-x86_64 lacks `user` -> must skip it and pick the next one
#   3. QEMU=<a good binary>                    -> must be honoured even though PATH disagrees
# Plus two cases that need the real host (/usr/bin, and a no-slirp qemu first on PATH) and
# report NOT APPLICABLE when this host has nothing to show for them.
#
# Usage: bash scripts/test-qemu-resolve.sh
# Exit 0 iff every applicable case passed.
set -u
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
lib="$project_root/scripts/lib/qemu.sh"

pass=0; fail=0; na=0
ok()  { printf 'PASS  %-44s %s\n' "$1" "$2"; pass=$((pass+1)); }
no()  { printf 'FAIL  %-44s %s\n' "$1" "$2"; fail=$((fail+1)); }
skip(){ printf 'NA    %-44s %s\n' "$1" "$2"; na=$((na+1)); }

work=$(mktemp -d "${TMPDIR:-/tmp}/test-qemu-resolve.XXXXXX")
trap 'rm -rf "$work"' EXIT

# --- stand-ins ---------------------------------------------------------------------
# A stand-in answers exactly one question — what does `-netdev help` list — and prints a
# version line, because the resolver announces the version of whatever it picks. It refuses to
# run at all when asked for anything else, which is also what a real qemu does.
fake_qemu() {  # <path> <has-user: yes|no> <version-string>
    {
        printf '#!/bin/sh\n'
        printf 'case "$1" in\n'
        printf '  -netdev)\n'
        printf '    printf "Available netdev backend types:\\n"\n'
        [ "$2" = yes ] && printf '    printf "socket\\nhubport\\nuser\\ntap\\n"\n'
        [ "$2" = no  ] && printf '    printf "socket\\nhubport\\npasst\\ntap\\n"\n'
        printf '    exit 0 ;;\n'
        printf '  --version)\n'
        printf '    printf "%s\\n"\n' "$3"
        printf '    exit 0 ;;\n'
        printf 'esac\n'
        printf 'printf "fake: refusing %%s\\n" "$*" >&2\nexit 64\n'
    } > "$1"
    chmod +x "$1"
}
bad="$work/noslirp/qemu-system-x86_64"      # no `user`: the QEMU 11 shape
good="$work/slirp/qemu-system-x86_64"       # has `user`: the QEMU 7 Debian shape
mkdir -p "$work/noslirp" "$work/slirp"
fake_qemu "$bad"  no  'QEMU emulator version 11.1.2 (stand-in, no slirp)'
fake_qemu "$good" yes 'QEMU emulator version 7.2.22 (stand-in, slirp)'

# resolve <env...> -- prints stdout, stderr, rc; used by every case below.
resolve() {  # runs the resolver with a controlled PATH/QEMU and captures the outcome
    out=$(env PATH="$RESOLVE_PATH" "${RESOLVE_QEMU[@]}" bash "$lib" 2>"$work/err")
    rc=$?
    err=$(cat "$work/err")
}

# --- 1. QEMU=/nonexistent must fail, loudly, with no fallback -----------------------
RESOLVE_PATH="$work/noslirp:$work/slirp:/usr/bin:/bin"
RESOLVE_QEMU=(QEMU=/nonexistent/qemu-system-x86_64)
resolve
if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
    ok "1 QEMU=/nonexistent fails" "rc=$rc, no binary chosen"
else
    no "1 QEMU=/nonexistent fails" "rc=$rc, chose '$out'"
fi
case "$err" in
    *"could not be run"*) ok "1 rejection names the cause" "probe reported, not a guess" ;;
    *) no "1 rejection names the cause" "stderr: $(printf '%s' "$err" | head -1)" ;;
esac
case "$err" in
    *noslirp*|*slirp/qemu-system-x86_64*)
        no "1 no fallback past a bad override" "it tried another candidate: $out" ;;
    *) ok "1 no fallback past a bad override" "only the override was probed" ;;
esac

# --- 2. PATH's first qemu-system-x86_64 has no `user` ------------------------------
RESOLVE_PATH="$work/noslirp:$work/slirp:/usr/bin:/bin"
RESOLVE_QEMU=()
resolve
if [ "$rc" -eq 0 ] && [ "$out" = "$good" ]; then
    ok "2 skips a first-on-PATH binary with no user" "chose ${out##*/} from the 2nd entry"
else
    no "2 skips a first-on-PATH binary with no user" "rc=$rc, chose '$out'"
fi
case "$err" in
    *"does not list the user-mode backend"*) ok "2 rejection names the cause" "probe output quoted" ;;
    *) no "2 rejection names the cause" "stderr: $(printf '%s' "$err" | head -1)" ;;
esac

# --- 3. QEMU=<good binary> is honoured even though PATH disagrees ------------------
RESOLVE_PATH="$work/noslirp:/usr/bin:/bin"
RESOLVE_QEMU=("QEMU=$good")
resolve
if [ "$rc" -eq 0 ] && [ "$out" = "$good" ]; then
    ok "3 honours an explicit QEMU=" "override used, PATH never consulted"
else
    no "3 honours an explicit QEMU=" "rc=$rc, chose '$out'"
fi
case "$err" in
    *"7.2.22"*) ok "3 announces the binary and version" "version line is in the log" ;;
    *) no "3 announces the binary and version" "stderr: $(printf '%s' "$err" | head -1)" ;;
esac

# --- 4. an override that exists but cannot do user-mode NAT also fails --------------
RESOLVE_PATH="$work/slirp:/usr/bin:/bin"
RESOLVE_QEMU=("QEMU=$bad")
resolve
if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
    ok "4 refuses an override without the backend" "rc=$rc, the good PATH entry was not used"
else
    no "4 refuses an override without the backend" "rc=$rc, chose '$out'"
fi

# --- 5. nothing anywhere: fails, rather than booting without a NIC ------------------
# The resolver's last candidate is the hard-coded /usr/bin/qemu-system-x86_64, so a host that
# has one WITH the backend cannot present this case, and pretending otherwise would be a test
# that passes without having tested anything.
empty="$work/empty"; mkdir -p "$empty"
if [ -x /usr/bin/qemu-system-x86_64 ] \
   && /usr/bin/qemu-system-x86_64 -netdev help 2>&1 | grep -qx user; then
    skip "5 no candidate anywhere -> failure" \
         "/usr/bin/qemu-system-x86_64 has the backend, so this host cannot show the case"
else
    RESOLVE_PATH="$empty"
    RESOLVE_QEMU=()
    resolve
    if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
        ok "5 no candidate at all -> failure" "rc=$rc"
    else
        no "5 no candidate at all -> failure" "rc=$rc, chose '$out'"
    fi
    case "$err" in
        *"-netdev user"*) ok "5 failure explains the NIC is why" "message names the backend" ;;
        *) no "5 failure explains the NIC is why" "stderr: $(printf '%s' "$err" | head -1)" ;;
    esac
fi

# --- 6. this host's real fallback: /usr/bin/qemu-system-x86_64 ---------------------
if [ -x /usr/bin/qemu-system-x86_64 ] \
   && /usr/bin/qemu-system-x86_64 -netdev help 2>&1 | grep -qx user; then
    RESOLVE_PATH="$work/noslirp:/usr/bin:/bin"
    RESOLVE_QEMU=()
    resolve
    if [ "$rc" -eq 0 ] && [ "$out" = /usr/bin/qemu-system-x86_64 ]; then
        ok "6 real host: picks /usr/bin over a no-slirp PATH" "$out"
    else
        no "6 real host: picks /usr/bin over a no-slirp PATH" "rc=$rc, chose '$out'"
    fi
else
    skip "6 real host: picks /usr/bin over a no-slirp PATH" "/usr/bin/qemu-system-x86_64 has no user backend"
fi

# --- 7. this host's real PATH order, unresolved by any stand-in --------------------
first=$(type -a -p qemu-system-x86_64 2>/dev/null | head -1 || true)
if [ -n "$first" ] && ! "$first" -netdev help 2>&1 | grep -qx user; then
    RESOLVE_PATH="$PATH"
    RESOLVE_QEMU=()
    resolve
    if [ "$rc" -eq 0 ] && [ "$out" != "$first" ]; then
        ok "7 real host: first on PATH is rejected" "$first -> $out"
    else
        no "7 real host: first on PATH is rejected" "rc=$rc, chose '$out'"
    fi
else
    skip "7 real host: first on PATH is rejected" "no qemu-system-x86_64 on PATH lacks the user backend"
fi

printf '\n%d passed, %d failed, %d not applicable\n' "$pass" "$fail" "$na"
exit $(( fail ? 1 : 0 ))