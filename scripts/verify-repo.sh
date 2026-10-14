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
bin=${TMPDIR:-/tmp}/verify-repo-server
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

# Every row of the pin table in docs/versions.md must be parseable by
# scripts/fetch-sources.sh. That script skips any row whose package-name column
# fails ^[a-z0-9]+$, and it skips it SILENTLY -- so a hyphenated name such as
# "json-glib" produces a source that is never downloaded, never hashed, and never
# reported missing. The pin then quietly stops being enforced, and the build fails
# much later for an unrelated-looking reason. Caught here instead.
#
# The convention that avoids it: strip separators from the package name and keep
# them only in the filename column -- "alsalib" / alsa-lib-1.2.16.tar.bz2, "sdlib" /
# systemd-257.13.tar.gz, "jsonc" / json-c-0.19.tar.gz.
badpins=""
nchecked=0
while IFS='|' read -r _ raw_pkg _ver _file raw_sha _rest; do
    pkg=$(printf '%s' "$raw_pkg" | awk '{$1=$1};1')
    sha=$(printf '%s' "$raw_sha" | awk '{$1=$1};1')
    # Only rows carrying a real pinned sha256 are pin rows. docs/versions.md also
    # contains a "Host build prerequisites" table whose first column is an item
    # name ("OS", "compiler", ...), and matching on the name alone swept that in.
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || continue
    nchecked=$((nchecked + 1))
    [[ "$pkg" =~ ^[a-z0-9]+$ ]] || badpins="$badpins $pkg"
done < "$project_root/docs/versions.md"
[ "$nchecked" -gt 0 ] || badpins=" (no pin rows were recognised at all -- the parser and this check have diverged)"
if [ -z "$badpins" ]; then
    ok "pin table names" "all $nchecked pin rows in docs/versions.md are parser-safe [a-z0-9]+"
else
    bad "pin table names" "fetch-sources.sh would silently skip:$badpins"
fi

# rootfs/ is SITE POLICY. It holds the handful of files a distro owns rather than
# a package: the session launchers, /etc/rc.boot, the bus configs, the sway config
# and the udev rules. Package content must never be copied in there.
#
# This check exists because that leak happened, and it is quiet: 38 upstream udev
# rules from the `udev` package ended up in rootfs/usr/lib/udev/rules.d/, where
# nothing complained. They then shadowed the package's own copies in the image, and
# a future editor of rootfs/ would reasonably assume the directory is the whole of
# CLAY's udev policy, when in fact it had become a duplicate of an upstream
# package. The muddiest signal was mtimes from two different months in a directory
# that is supposed to hold two hand-written files.
#
# So: every file in a rootfs/ directory that mirrors a package-owned path must be
# CLAY's own. Naming them *clay* is the convention the two real files already
# follow, which makes the check a name test rather than a heuristic.
strays=""
for d in "$project_root/rootfs/usr/lib/udev/rules.d" \
         "$project_root/rootfs/etc/sway/config.d"; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
        [ -e "$f" ] || continue
        case "$(basename "$f")" in
            *clay*|*sway*|*portals*) : ;;
            *) strays="$strays ${f#"$project_root"/}" ;;
        esac
    done
done
if [ -z "$strays" ]; then
    ok "rootfs site policy" "no package content leaked into rootfs/ overlay dirs"
else
    bad "rootfs site policy" "package files under rootfs/ (should be packages):$strays"
fi

# --- the boot path must still start its services ------------------------------------
# Added after an index-based line splice deleted 99 lines of rootfs/etc/rc.boot --
# everything between `ip link set eth0 up` and the end of the time section -- during
# Phase 16 Step 2. `sh -n` still passed, because the file remained valid shell; the
# damage was invisible to every syntax check. The boot still worked, and even still
# printed CLAY-NET-OK, because the address had been configured by the time the probe ran.
# What was actually gone was the code that STARTED dhcpcd and chronyd.
#
# The general lesson is that a static check can only guard the invariants someone thought
# to name, so the ones named here are the load-bearing ones of the boot path: a script
# that has been edited must still start the network, the time daemon and the session.
# `git diff` would have caught it as a reviewer, but there is no reviewer here.
boot_missing=""
rcboot="$project_root/rootfs/etc/rc.boot"
if [ -f "$rcboot" ]; then
    for want in "dhcpcd" "chronyd" "CLAY-PTMX"; do
        grep -q "$want" "$rcboot" || boot_missing="$boot_missing $want"
    done
    # The network and time sections must be present as EXECUTABLE lines, not only in
    # the comments that document them -- a file that explains why dhcpcd matters and no
    # longer runs it is worse than one that never claimed to.
    #
    # The chronyd pattern allows an `if ! ` guard, because chronyd is now started that
    # way: its stderr is captured to a file and reported if the daemon refuses to start.
    # That is a change in HOW it is started, not WHETHER it is, and the check is about
    # whether. Narrowing the pattern to a bare `chronyd` would have meant either reverting
    # the error reporting or dropping the check; keeping it means neither, and the pattern
    # still only matches a line that runs the daemon rather than one that mentions it.
    grep -qE '^[[:space:]]*(setsid )?dhcpcd ' "$rcboot" || boot_missing="$boot_missing dhcpcd-start"
    grep -qE '^[[:space:]]*(if[[:space:]]+![[:space:]]+)?chronyd[[:space:]]' "$rcboot" \
        || boot_missing="$boot_missing chronyd-start"
    if [ -n "$boot_missing" ]; then
        bad "rc.boot service starts" "rc.boot no longer has:$boot_missing"
    else
        ok "rc.boot service starts" "dhcpcd, chronyd and the PTY check all present"
    fi
else
    bad "rc.boot service starts" "$rcboot is missing (git add -f rootfs/etc/rc.boot)"
fi

# --- packaging driver syntax ---------------------------------------------------
# `bash -n scripts/chroot-pkg-all.sh` CANNOT check the driver. The driver is written
# into the chroot through a quoted heredoc:
#     cat > "$native_dir/driver.sh" <<'DRIVER_EOF'
# and bash treats a quoted heredoc body as opaque text, so the wrapper parses cleanly
# no matter what is inside. The body is only parsed when the chroot sources it, which
# is why a syntax error there surfaces as a driver that fails before it builds
# anything:
#     /build/driver.sh: line 2915: syntax error: unexpected end of file from `if'
#     command on line 427
#
# That exact failure happened in Phase 16 Step 2: a splice joined a block's closing
# `fi` to the next line as `fiauto bash 5.3 ...`, so an `if` opened at line 427
# swallowed the entire rest of the driver -- 240 lines of packages silently became
# unreachable and the build produced nothing, while `bash -n` on the wrapper
# reported success throughout. It cost a build to find and a second to understand.
#
# So the body is extracted and checked properly here. It is a static check on a file
# that is regenerated on every driver run, so it is exact rather than a proxy.
driver="$project_root/scripts/chroot-pkg-all.sh"
body=$(awk '/^cat > "\$native_dir\/driver\.sh" <<.DRIVER_EOF.$/{f=1;next} /^DRIVER_EOF$/{f=0} f' "$driver")
if [ -z "$body" ]; then
    bad "driver body syntax" "could not extract the driver heredoc from chroot-pkg-all.sh"
else
    tmpbody=$(mktemp)
    printf '%s\n' "$body" > "$tmpbody"
    if err=$(bash -n "$tmpbody" 2>&1); then
        ok "driver body syntax" "$(printf '%s\n' "$body" | grep -c .) lines parse cleanly"
    else
        bad "driver body syntax" "$err"
    fi
    rm -f "$tmpbody"
fi

# --- verdict ----------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && echo "PHASE 11 REPO SERVER VERIFIED"
exit $(( fail ? 1 : 0 ))