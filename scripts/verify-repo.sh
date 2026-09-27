#!/usr/bin/env bash
# Phase 11 verifier: clay-repo-server (package repository HTTP server).
#
# Verifies:
#   - clay-repo-server compiles from vendored source (offline, no GOFLAGS)
#   - /health returns ok
#   - /index.txt is served in index format (name|version|arch|deps|sha|desc|url)
#   - /packages/<name>.clay and its .sig are downloadable
#   - POST /api/upload accepts a .clay+.sig with the Bearer API key and
#     the package lands in the repo dir; index subsequently lists it
#   - upload without an API key is rejected 401
#   - package/signature basename mismatch is rejected 400
#   - read-only mode rejects uploads 403
#   - repos.conf ships the main/community/local placeholders
#
# Usage: bash scripts/verify-repo.sh
set -eu
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
server_dir="$project_root/src/clay-repo-server"
bin=/tmp/opencode/verify-repo-server
work=$(mktemp -d)
trap 'kill ${srv_pid:-} 2>/dev/null || true; rm -rf "$work" "$bin"' EXIT

pass=0; fail=0
ok() { printf 'PASS  %-50s %s\n' "$1" "$2"; pass=$((pass+1)); }
bad() { printf 'FAIL  %-50s %s\n' "$1" "$2"; fail=$((fail+1)); }

# --- 1) Compile from source (vendored deps, plain build) ---------------------
if (cd "$server_dir" && timeout 120 go build -o "$bin" .) 2>"$work/build.err"; then
    ok "repo-server compiles" "go build from src/clay-repo-server"
else
    bad "repo-server compiles" "see: $work/build.err"
fi
[[ -x "$bin" ]] || { echo "ABORT: no server binary — cannot continue" >&2; exit 1; }

# --- 2) Build a tiny fixture repo with one real signed package ---------------
# mkpkg.sh packs a staged tree + signs with keys/ (like chroot-pkg-all does).
stage="$work/stage"
repo="$work/repo"
mkdir -p "$stage/usr/bin" "$repo"
printf '#!/bin/sh\necho verify-repo-ok\n' > "$stage/usr/bin/verify-repo-tool"
chmod 755 "$stage/usr/bin/verify-repo-tool"
bash "$project_root/scripts/mkpkg.sh" "$stage" verify-repo-tool 1.0 \
    "" "$repo/verify-repo-tool-1.0-x86_64.clay" > "$work/pack.log" 2>&1 \
    && ok "fixture package built" "$(basename "$repo"/*.clay)" \
    || bad "fixture package built" "mkpkg failed: see $work/pack.log"
[[ -f "$repo/verify-repo-tool-1.0-x86_64.clay.sig" ]] \
    && ok "fixture package signed" ".sig exists" || bad "fixture package signed" "no .sig"

# --- 3) Start the server (read-write, API key set) ---------------------------
port=$((40000 + RANDOM % 10000))
CLAY_REPO_PKGS="$repo" \
CLAY_REPO_ADDR="127.0.0.1:$port" \
CLAY_REPO_API_KEY="verify-secret" \
"$bin" > "$work/server.log" 2>&1 &
srv_pid=$!
sleep 1

# --- 4) /health --------------------------------------------------------------
if curl -fsS "http://127.0.0.1:$port/health" | grep -q '"status":"ok"'; then
    ok "/health" "returns {status:ok}"
else
    bad "/health" "no ok response"
fi

# --- 5) /index.txt -----------------------------------------------------------
if idx=$(curl -fsS "http://127.0.0.1:$port/index.txt") && \
    echo "$idx" | grep -q '^verify-repo-tool|1.0|x86_64|'; then
    ok "/index.txt" "lists fixture package with 7-field index row"
else
    bad "/index.txt" "index row missing/malformed"
fi

# --- 6) package + signature download -----------------------------------------
if curl -fsS "http://127.0.0.1:$port/packages/verify-repo-tool-1.0-x86_64.clay" \
        -o "$work/dl.clay" \
    && cmp -s "$work/dl.clay" "$repo/verify-repo-tool-1.0-x86_64.clay"; then
    ok "/packages/<name>.clay" "binary identical to repo copy"
else
    bad "/packages/<name>.clay" "download mismatch"
fi
if curl -fsS "http://127.0.0.1:$port/packages/verify-repo-tool-1.0-x86_64.clay.sig" \
        -o "$work/dl.sig" \
    && cmp -s "$work/dl.sig" "$repo/verify-repo-tool-1.0-x86_64.clay.sig"; then
    ok "/packages/<name>.clay.sig" "signature served"
else
    bad "/packages/<name>.clay.sig" "signature mismatch"
fi

# --- 7) upload a second package with the API key -----------------------------
stage2="$work/stage2"
mkdir -p "$stage2/usr/bin"
printf '#!/bin/sh\necho verify-repo-upload\n' > "$stage2/usr/bin/verify-repo-upload"
chmod 755 "$stage2/usr/bin/verify-repo-upload"
bash "$project_root/scripts/mkpkg.sh" "$stage2" verify-repo-upload 1.0 \
    "" "$work/verify-repo-upload-1.0-x86_64.clay" > /dev/null 2>&1
up=$(curl -sS -o "$work/up.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$work/verify-repo-upload-1.0-x86_64.clay" \
    -F "signature=@$work/verify-repo-upload-1.0-x86_64.clay.sig" \
    "http://127.0.0.1:$port/api/upload")
if [ "$up" = "200" ] && grep -q '"status":"ok"' "$work/up.json" \
    && [[ -f "$repo/verify-repo-upload-1.0-x86_64.clay" ]]; then
    ok "POST /api/upload" "200 ok; package landed in repo dir"
else
    bad "POST /api/upload" "http=$up payload=$(cat "$work/up.json" 2>/dev/null)"
fi

# --- 8) index rebuilt after upload -------------------------------------------
if idx2=$(curl -fsS "http://127.0.0.1:$port/index.txt") && \
    echo "$idx2" | grep -q '^verify-repo-upload|1.0|x86_64|'; then
    ok "index rebuild after upload" "uploaded package indexed"
else
    bad "index rebuild after upload" "uploaded package missing from index"
fi

# --- 9) upload without API key -> 401 ----------------------------------------
up401=$(curl -sS -o /dev/null -w '%{http_code}' \
    -F "package=@$work/verify-repo-upload-1.0-x86_64.clay" \
    -F "signature=@$work/verify-repo-upload-1.0-x86_64.clay.sig" \
    "http://127.0.0.1:$port/api/upload")
[ "$up401" = "401" ] && ok "upload without API key" "rejected 401 Unauthorized" \
    || bad "upload without API key" "got http=$up401"

# --- 10) mismatched basename -> 400 ------------------------------------------
up400=$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$work/verify-repo-upload-1.0-x86_64.clay" \
    -F "signature=@$repo/verify-repo-tool-1.0-x86_64.clay.sig" \
    "http://127.0.0.1:$port/api/upload")
[ "$up400" = "400" ] && ok "basename mismatch upload" "rejected 400" \
    || bad "basename mismatch upload" "got http=$up400"

# --- 11) read-only mode rejects uploads --------------------------------------
kill "$srv_pid" 2>/dev/null; wait "$srv_pid" 2>/dev/null || true; sleep 1
CLAY_REPO_PKGS="$repo" \
CLAY_REPO_ADDR="127.0.0.1:$port" \
CLAY_REPO_API_KEY="verify-secret" \
CLAY_REPO_READONLY="true" \
"$bin" > "$work/server-ro.log" 2>&1 &
srv_pid=$!
sleep 1
up403=$(curl -sS -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$work/verify-repo-upload-1.0-x86_64.clay" \
    -F "signature=@$work/verify-repo-upload-1.0-x86_64.clay.sig" \
    "http://127.0.0.1:$port/api/upload")
[ "$up403" = "403" ] && ok "read-only mode" "upload rejected 403" \
    || bad "read-only mode" "got http=$up403"

# --- 12) repos.conf ships main/community/local placeholders ------------------
conf="$project_root/rootfs/etc/clay/repos.conf"
if [[ -f "$conf" ]] && grep -q '^main|' "$conf" && grep -q '^community|' "$conf" \
    && grep -q '^local|' "$conf"; then
    ok "repos.conf placeholders" "main / community / local present (rootfs/etc/clay/)"
else
    bad "repos.conf placeholders" "missing or malformed in $conf"
fi

# --- 13) the D-Bus bus configs are well-formed XML --------------------------
# Worth a check of its own. dbus-broker-launch parses these with expat, and the
# two ways to break them are both invisible in a visual diff and fatal at boot:
# a literal '<' in a comment starts a bogus element, and '--' inside a comment
# terminates it. Either one yields "Invalid XML ... not well-formed" from the
# launcher, which then exits and leaves a bus that looks alive (socket bound,
# broker running) but answers nothing.
confdir="$project_root/rootfs/usr/share/dbus-1"
xml_ok=yes
for c in system.conf session.conf; do
    f="$confdir/$c"
    if [[ ! -f "$f" ]]; then
        xml_ok="missing $c"; break
    fi
    # xmllint is not guaranteed to be present; fall back to python's expat.
    if command -v xmllint >/dev/null 2>&1; then
        xmllint --noout "$f" 2>/dev/null || { xml_ok="not well-formed: $c"; break; }
    else
        python3 -c "import xml.dom.minidom,sys; xml.dom.minidom.parse(sys.argv[1])" \
            "$f" 2>/dev/null || { xml_ok="not well-formed: $c"; break; }
    fi
    # The parse above is the authoritative check; it catches both failure modes
    # (a stray '<' or a '--' inside a comment) because expat applies the same
    # rules dbus-broker-launch will.
    :
done
if [ "$xml_ok" = yes ]; then
    ok "dbus bus configs" "system.conf + session.conf are well-formed XML"
else
    bad "dbus bus configs" "$xml_ok"
fi

# --- verdict ----------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && echo "PHASE 11 REPO SERVER VERIFIED"
exit $(( fail ? 1 : 0 ))