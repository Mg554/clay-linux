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
# CLAY_REPO_SERVER_DIR points this gate at a different clay-repo-server source tree, which is
# how the mutation check is run: the pre-M5 server is extracted with `git show <rev>:` into the
# scratch directory and the SAME gate is pointed at it, so what fails is this gate and not a
# reduced copy of it. It defaults to the tree, so a plain run still measures the tree.
server_dir="${CLAY_REPO_SERVER_DIR:-$project_root/src/clay-repo-server}"
bin=${TMPDIR:-/tmp}/verify-repo-server
work=$(mktemp -d)

# --- stopping a server this gate started -------------------------------------------------
# This gate starts SIX servers. Every one of them has to be stopped, or stopped reliably, in
# two situations: when its own check fails, and when the gate itself exits early. Both were
# wrong.
#
#  * `kill $p; wait $p` does not stop a server that ignores SIGTERM -- `wait` then blocks
#    FOREVER. MEASURED with the scratch mutant build/scratch/m6/mutant-ignore-term (the
#    pre-M5 server plus `signal.Ignore(syscall.SIGTERM)`): this gate stopped after 13 of its
#    41 checks with rc 124 under `timeout 100`, and the server was still running afterwards.
#    A gate that hangs reports nothing, which is strictly worse than one that aborts.
#  * The EXIT trap killed only `$srv_pid`. The two servers started as `$nopid` (the empty-key
#    and the empty-keyring cases) were not in it, so a gate that died between starting one of
#    them and stopping it left that server running -- holding the port the next case binds.
#
# So: every started pid is tracked, the trap stops all of them, and stopping escalates
# SIGTERM -> bounded wait -> SIGKILL -> reap, then PROVES the pid is gone and says so loudly
# if it is not. No check is changed by this; only the teardown is.
server_pids=""
track_server() { server_pids="$server_pids $1"; }

stop_server() {   # <pid>... : stop them for certain, or complain that we could not
    local p alive waited
    for p in "$@"; do
        [ -n "${p:-}" ] || continue
        kill -TERM "$p" 2>/dev/null || true
    done
    # Bounded wait. 3s is three orders of magnitude more than a Go server needs to act on
    # SIGTERM (the normal case is sub-millisecond); the escalation below is what makes this
    # bound safe to have at all.
    waited=0
    while [ "$waited" -lt 30 ]; do
        alive=0
        for p in "$@"; do
            [ -n "${p:-}" ] || continue
            if kill -0 "$p" 2>/dev/null; then alive=1; fi
        done
        [ "$alive" = 0 ] && break
        sleep 0.1
        waited=$((waited+1))
    done
    for p in "$@"; do
        [ -n "${p:-}" ] || continue
        if kill -0 "$p" 2>/dev/null; then kill -KILL "$p" 2>/dev/null || true; fi
    done
    for p in "$@"; do
        [ -n "${p:-}" ] || continue
        wait "$p" 2>/dev/null || true      # reap: never leave a zombie holding a port
    done
    for p in "$@"; do
        [ -n "${p:-}" ] || continue
        if kill -0 "$p" 2>/dev/null; then
            printf 'gate teardown defect: pid %s survived SIGTERM and SIGKILL. The next case\n' "$p" >&2
            printf '  is either measuring the wrong server or dying on "address already in use".\n' >&2
        else
            # Forget it once it is gone. A pid left in the tracking list is a hazard of its
            # own: the kernel is free to reuse it for an unrelated process, and the EXIT
            # trap would then signal something that has nothing to do with this gate.
            server_pids=$(printf '%s' "$server_pids" | tr ' ' '\n' | grep -vx -- "$p" | tr '\n' ' ')
        fi
    done
    return 0
}

stop_all_servers() {
    # shellcheck disable=SC2086
    [ -n "$server_pids" ] || return 0
    stop_server $server_pids
}
trap 'stop_all_servers; rm -rf "$work" "$bin"' EXIT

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
# The trusted keyring the upload path verifies against. A server that accepts uploads must have
# one: refusing to start without it is half of the H-2 fix. The key is COPIED as a .pub out of
# keys/ so the server process is never pointed at the directory that holds private keys.
keyring="$work/trusted-keys"
mkdir -p "$keyring"
cp "$project_root/keys/clay-release-ed25519.pub" "$keyring/"

port=$((40000 + RANDOM % 10000))
CLAY_REPO_PKGS="$repo" \
CLAY_REPO_ADDR="127.0.0.1:$port" \
CLAY_REPO_API_KEY="verify-secret" \
CLAY_REPO_TRUSTED_KEYS="$keyring" \
"$bin" > "$work/server.log" 2>&1 &
srv_pid=$!
track_server "$srv_pid"
sleep 1
if ! kill -0 "$srv_pid" 2>/dev/null; then
    bad "server started" "it exited: $(tail -2 "$work/server.log")"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"
    echo "PHASE 11 REPO SERVER FAILED"
    exit 1
fi

# --- 4) /health --------------------------------------------------------------
if curl -fsS "http://127.0.0.1:$port/health" | grep -q '"status":"ok"'; then
    ok "/health" "returns {status:ok}"
else
    bad "/health" "no ok response"
fi

# The upload ceiling has to admit the largest package that actually exists, or that package
# could never be published. Compared against packages/ itself rather than against a number
# written in a comment: gcc-15.3.0-x86_64.clay is the largest thing CLAY builds, and it is
# the file that decides this. /health publishes the ceiling the server is really using.
largest=$(ls -l "$project_root"/packages/*.clay 2>/dev/null | awk '{ if ($5 > m) m = $5 } END { print m+0 }')
health=$(curl -fsS "http://127.0.0.1:$port/health")
ceiling=$(printf '%s' "$health" | sed -n 's/.*"max_upload_bytes":\([0-9]*\).*/\1/p')
if [ -n "$largest" ] && [ "${ceiling:-0}" -ge "$largest" ] 2>/dev/null; then
    ok "upload ceiling covers the largest package" \
       "limit ${ceiling}B >= packages/gcc* largest ${largest}B"
else
    bad "upload ceiling covers the largest package" \
       "server reports ${ceiling:-none}, packages/ largest is ${largest:-none}"
fi
# The four timeouts are published so this can be measured rather than read out of the source.
# The check is per key, because Go marshals a map with sorted keys and the order is not the one
# written here.
missing=""
for t in read_header read write idle; do
    printf '%s' "$health" | grep -qE "\"$t\":[0-9]*[1-9]" || missing="$missing $t"
done
if [ -z "$missing" ]; then
    ok "the server publishes its timeouts" \
       "$(printf '%s' "$health" | sed -n 's/.*"timeouts_seconds":{\(.*\)}.*/\1/p')"
else
    bad "the server publishes its timeouts" "no positive value for:$missing -- $health"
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
stop_server "$srv_pid"; srv_pid=; sleep 1
CLAY_REPO_PKGS="$repo" \
CLAY_REPO_ADDR="127.0.0.1:$port" \
CLAY_REPO_API_KEY="verify-secret" \
CLAY_REPO_READONLY="true" \
"$bin" > "$work/server-ro.log" 2>&1 &
srv_pid=$!
track_server "$srv_pid"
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
# fails its own pattern, and it skips it SILENTLY -- so a name it does not accept
# produces a source that is never downloaded, never hashed, and never reported
# missing. The pin then quietly stops being enforced, and the build fails much
# later for an unrelated-looking reason. Caught here instead.
#
# The pattern is READ OUT OF scripts/fetch-sources.sh rather than restated here.
# It used to be restated as ^[a-z0-9]+$, which fetch-sources.sh no longer uses: it was
# corrected to accept hyphens (hyphens are legal in package names -- wireless-regdb, xdg-*,
# lib-*), and this check was not corrected with it, so it reported a defect that had already
# been fixed on the other side. A check that restates its subject's rule is exactly the kind
# that drifts; this one cannot, and if the extraction below stops working it FAILS rather than
# quietly passing everything.
pin_re=$(sed -n 's/.*=~ \(.*\) \]\] *|| continue.*/\1/p' "$project_root/scripts/fetch-sources.sh" | head -1)
if [ -z "$pin_re" ]; then
    bad "pin table names" "could not read the parser's own pattern out of scripts/fetch-sources.sh"
else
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
        [[ "$pkg" =~ $pin_re ]] || badpins="$badpins $pkg"
    done < "$project_root/docs/versions.md"
    [ "$nchecked" -gt 0 ] || badpins=" (no pin rows were recognised at all -- the parser and this check have diverged)"
    # The control: the extracted pattern must actually accept the hyphenated names it is
    # there to accept and reject a name the parser could not use. Without this the check
    # would also pass if the extraction returned something that matches everything.
    if [[ "wireless-regdb" =~ $pin_re && ! "Not A Package" =~ $pin_re ]]; then
        ok "pin table names" \
           "all $nchecked pin rows in docs/versions.md match fetch-sources.sh's own /$pin_re/"
    else
        bad "pin table names" \
            "the pattern read out of fetch-sources.sh (/$pin_re/) does not behave like a package-name parser"
    fi
    if [ -n "$badpins" ]; then
        bad "pin table names" "fetch-sources.sh would silently skip:$badpins"
    fi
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
#
# Only TRACKED files are scanned, and that is the whole correction. /rootfs/ is in .gitignore
# because "the driver live-installs every package into it", so on any machine where a build has
# run that directory legitimately contains the package's own files. MEASURED here: 38 files sit
# in rootfs/usr/lib/udev/rules.d/, of which 2 are tracked CLAY policy (70-clay-devices.rules,
# 90-clay-seat.rules) and 36 are untracked build output; `diff -rq` against the copy inside
# packages/udev-257.13-x86_64.clay reports the 35 udev ones byte-identical, and the last one is
# from libinput. The previous version of this check read the filesystem, so it failed on build
# output -- which makes it a check that can never pass in a built tree, and a check that always
# fails is not a stricter check, it is an absent one. What it still guards is the leak that
# matters and that .gitignore cannot express (the whole directory is ignored): package content
# COMMITTED to rootfs/, which is the only version of this defect anyone else could inherit.
strays=""
site_files="$work/site-policy-files"
: > "$site_files"
for d in rootfs/usr/lib/udev/rules.d rootfs/etc/sway/config.d; do
    git -C "$project_root" ls-files -- "$d" >> "$site_files" || true
done
nscanned=$(wc -l < "$site_files")
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    case "$(basename "$rel")" in
        *clay*|*sway*|*portals*) : ;;
        *) strays="$strays $rel" ;;
    esac
done < "$site_files"
if [ -z "$strays" ] && [ "$nscanned" -gt 0 ]; then
    ok "rootfs site policy" \
       "$nscanned tracked file(s) in the two overlay dirs, all CLAY's own"
else
    bad "rootfs site policy" \
        "package files tracked under rootfs/ (should be packages):${strays:- (and $nscanned were scanned)}"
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

# --- 14) H-2: the server must fail closed, and a refusal must leave no trace ----
#
# Everything above proves the happy path works. Everything below drives the real binary and
# asserts the refusal AND that the repository directory is byte-for-byte what it was before the
# attempt. The directory state is a digest over every file's NAME, SIZE and sha256, not over the
# one file the attempt was about: a refusal that leaves a temp file behind is a refusal that can
# be resumed into a corrupt repository, and a leftover temp file is invisible to any check that
# looks only at the published name.

repo_state() {   # one digest over the whole repository directory
    ( cd "$repo" && ls -A | LC_ALL=C sort | while IFS= read -r f; do
        printf '%s %s\n' "$f" "$(sha256sum -- "$f" | cut -d' ' -f1)"
    done ) | sha256sum | cut -d' ' -f1
}

# Build a fixture package with mkpkg.sh (the project's real signer, real .clay + .sig).
# The fifth argument is how many random bytes to pad the payload with: the fixtures have to fit
# under the 4096 byte ceiling this section runs the server with, except the one that must not.
mkfixture() {    # <name> <version> <deps> <stagedir> [padbytes] [marker] -> path of the .clay
    local name="$1" ver="$2" deps="$3" dir="$4" pad="${5:-0}" marker="${6:-$1 $2}"
    local out="$work/$1-$2-x86_64.clay"
    rm -rf "$dir"; mkdir -p "$dir/usr/bin" "$dir/usr/share"
    printf '#!/bin/sh\necho %s\n' "$marker" > "$dir/usr/bin/$name"
    chmod 755 "$dir/usr/bin/$name"
    # Random bytes, so "oversize" means oversize AFTER compression rather than before it.
    if [ "$pad" -gt 0 ]; then head -c "$pad" /dev/urandom > "$dir/usr/share/$name-blob"; fi
    bash "$project_root/scripts/mkpkg.sh" "$dir" "$name" "$ver" "$deps" "$out" >/dev/null 2>&1 \
        || bad "fixture $name-$ver" "mkpkg.sh failed"
    printf '%s' "$out"
}

# --- 14a) an empty API key must stop the server from starting at all ------------
stop_server "$srv_pid"; srv_pid=; sleep 1
p=$((40000 + RANDOM % 10000))
CLAY_REPO_PKGS="$repo" CLAY_REPO_ADDR="127.0.0.1:$p" \
    "$bin" > "$work/nokey.log" 2>&1 &
nopid=$!
track_server "$nopid"
refused=no
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! kill -0 "$nopid" 2>/dev/null; then refused=yes; break; fi
    sleep 0.3
done
if [ "$refused" = yes ] && grep -q 'CLAY_REPO_API_KEY' "$work/nokey.log"; then
    ok "an empty API key stops the server" \
       "rc!=0: $(head -1 "$work/nokey.log" | cut -c1-70)…"
else
    # It is still running, i.e. it would serve uploads to anybody. Stop it -- for certain --
    # before recording the failure: a server left behind here holds this port, and the next
    # case would die on "address already in use" instead of reporting its own result.
    stop_server "$nopid"
    bad "an empty API key stops the server" \
        "it kept running, so anyone could upload: $(tail -1 "$work/nokey.log")"
fi
stop_server "$nopid"

# ...and read-only is the ONLY configuration in which an empty key is allowed.
p=$((40000 + RANDOM % 10000))
CLAY_REPO_PKGS="$repo" CLAY_REPO_ADDR="127.0.0.1:$p" CLAY_REPO_READONLY="true" \
    "$bin" > "$work/nokey-ro.log" 2>&1 &
nopid=$!
track_server "$nopid"
ro_started=no
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS --max-time 1 "http://127.0.0.1:$p/health" 2>/dev/null | grep -q '"status":"ok"'; then
        ro_started=yes; break
    fi
    if ! kill -0 "$nopid" 2>/dev/null; then break; fi
    sleep 0.3
done
[ "$ro_started" = yes ] \
    && ok "read-only needs no API key" "starts and serves /health" \
    || bad "read-only needs no API key" "refused to start: $(tail -1 "$work/nokey-ro.log")"
stop_server "$nopid"

# --- 14b) a writable server with no trusted keyring must not start either -------
# Started in the background and polled rather than run in the foreground: a server that does
# NOT refuse has to be killable, and a foreground `server` would hang this gate forever
# instead of failing it. That is exactly what the pre-M5 server does with these variables.
p=$((40000 + RANDOM % 10000))
CLAY_REPO_PKGS="$repo" CLAY_REPO_ADDR="127.0.0.1:$p" CLAY_REPO_API_KEY="verify-secret" \
    CLAY_REPO_TRUSTED_KEYS="$work/no-such-keyring" \
    "$bin" > "$work/nokeys.log" 2>&1 &
nopid=$!
track_server "$nopid"
refused=no
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! kill -0 "$nopid" 2>/dev/null; then refused=yes; break; fi
    sleep 0.3
done
if [ "$refused" = yes ] && grep -q 'keyring' "$work/nokeys.log"; then
    ok "an empty trusted keyring stops the server" \
       "every upload would be unverifiable: $(head -1 "$work/nokeys.log" | cut -c1-70)…"
else
    # Same as 14a: a server that survives this case must not survive the port.
    stop_server "$nopid"
    bad "an empty trusted keyring stops the server" \
        "it kept running with no key to verify an upload against"
fi
stop_server "$nopid"

# --- 14c) the negative cases, against a read-write server with a small ceiling --
port=$((40000 + RANDOM % 10000))
CLAY_REPO_PKGS="$repo" \
CLAY_REPO_ADDR="127.0.0.1:$port" \
CLAY_REPO_API_KEY="verify-secret" \
CLAY_REPO_TRUSTED_KEYS="$keyring" \
CLAY_REPO_MAX_UPLOAD=4096 \
"$bin" > "$work/server-neg.log" 2>&1 &
srv_pid=$!
track_server "$srv_pid"
sleep 1
if ! kill -0 "$srv_pid" 2>/dev/null; then
    bad "read-write server started" "exited: $(tail -2 "$work/server-neg.log")"
else
    ok "read-write server started" "api key + keyring + a 4096 byte ceiling"
fi

post_upload() {   # <code> <what> <expected-code> <body>
    if [ "$1" = "$3" ]; then
        if [ "$(repo_state)" = "$before" ]; then
            ok "$2" "$3, repository directory byte-identical"
        else
            bad "$2" "$3 but the repository directory changed"
        fi
    else
        bad "$2" "got http=$1, want $3: $(head -c 120 "$4" 2>/dev/null)"
    fi
}

# The one case where the directory MUST change: a signed, non-conflicting upload. It must gain
# exactly the package and its signature, and no temp file.
post_accept() {   # <code> <what> <body>
    if [ "$1" != "200" ]; then
        bad "$2" "got http=$1, want 200: $(head -c 120 "$3" 2>/dev/null)"
        return
    fi
    local gained stray
    gained=$( cd "$repo" && ls -A | LC_ALL=C sort | while IFS= read -r f; do
        printf '%s %s\n' "$f" "$(sha256sum -- "$f" | cut -d' ' -f1)"; done )
    stray=$(printf '%s\n' "$gained" | grep 'clay-upload' || true)
    if [ -z "$stray" ] && [ "$(printf '%s\n' "$gained" | wc -l)" -ge 2 ]; then
        ok "$2" "200, published with no temp file left"
    else
        bad "$2" "200 but the directory holds:$(printf '%s\n' "$gained" | tr '\n' ' ')"
    fi
}

# A DIFFERENT package claiming a name-version the repository already holds. Re-uploading the
# published file itself would prove nothing: a server that happily rewrites it with identical
# bytes would still pass a sha256 comparison, and that server is exactly the one this rule is
# about. So the second upload carries different content under the same name-version.
pubpkg="$work/verify-repo-upload-1.0-x86_64.clay"
pubsum_before=$(sha256sum -- "$repo/verify-repo-upload-1.0-x86_64.clay" | cut -d' ' -f1)
impostor=$(mkfixture "verify-repo-upload" "1.0" "" "$work/stage-impostor" 0 "IMPOSTOR")
if cmp -s "$impostor" "$repo/verify-repo-upload-1.0-x86_64.clay"; then
    bad "the overwrite fixture is a distinct package" \
        "it is byte-identical to the published one, so the 409 case would be vacuous"
else
    ok "the overwrite fixture is a distinct package" "same name-version, different bytes"
fi
before=$(repo_state)
code=$(curl -sS -o "$work/dup.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$impostor" \
    -F "signature=@$impostor.sig" \
    "http://127.0.0.1:$port/api/upload" || true)
post_upload "$code" "an existing name-version is refused" 409 "$work/dup.json"
if [ "$(sha256sum -- "$repo/verify-repo-upload-1.0-x86_64.clay" | cut -d' ' -f1)" = "$pubsum_before" ]; then
    ok "the published package was not overwritten" "sha256 unchanged after the 409"
else
    bad "the published package was not overwritten" \
        "sha256 went $pubsum_before -> $(sha256sum -- "$repo/verify-repo-upload-1.0-x86_64.clay" | cut -d' ' -f1)"
fi

# Oversize -> 413. The fixture is ~64 KiB of random bytes against a 4096 byte ceiling.
big=$(mkfixture "verify-repo-big" "1.0" "" "$work/stage-big" 65536)
before=$(repo_state)
code=$(curl -sS -o "$work/big.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$big" -F "signature=@$big.sig" \
    "http://127.0.0.1:$port/api/upload" || true)
post_upload "$code" "an oversize upload is refused" 413 "$work/big.json"

# No signature at all -> 400.
nosig=$(mkfixture "verify-repo-nosig" "1.0" "" "$work/stage-nosig")
before=$(repo_state)
code=$(curl -sS -o "$work/nosig.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$nosig" \
    "http://127.0.0.1:$port/api/upload" || true)
post_upload "$code" "an upload with no signature is refused" 400 "$work/nosig.json"

# A signature by a key CLAY does not trust -> 400.
#
# The project's own untrusted test key, the same one verify-package-signatures.sh and
# verify-clay-pkg.sh use. Only openssl reads it; nothing here prints key material. The CONTROL
# comes first: that signature really does verify against its own public key, so the 400 below can
# only be about TRUST and not about a signature that happens to be corrupt.
untrusted_key="$project_root/keys/clay-untrusted-test-ed25519.pem"
if [ ! -f "$untrusted_key" ]; then
    openssl genpkey -algorithm ed25519 -out "$untrusted_key" 2>/dev/null \
        && chmod 0600 "$untrusted_key"
fi
badsig=$(mkfixture "verify-repo-badsig" "1.0" "" "$work/stage-badsig")
printf 'clay-package-v1 %s' "$(sha256sum -- "$badsig" | cut -d' ' -f1)" > "$work/u.msg"
openssl pkey -in "$untrusted_key" -pubout -out "$work/untrusted.pub" 2>/dev/null
openssl pkeyutl -sign -inkey "$untrusted_key" -rawin -in "$work/u.msg" \
    -out "$badsig.sig" 2>/dev/null
if openssl pkeyutl -verify -pubin -inkey "$work/untrusted.pub" -rawin -in "$work/u.msg" \
        -sigfile "$badsig.sig" >/dev/null 2>&1; then
    ok "control: the untrusted signature is genuine" "so the refusal below is about trust"
else
    bad "control: the untrusted signature is genuine" "control broken"
fi
before=$(repo_state)
code=$(curl -sS -o "$work/badsig.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$badsig" -F "signature=@$badsig.sig" \
    "http://127.0.0.1:$port/api/upload" || true)
post_upload "$code" "an untrusted signature is refused" 400 "$work/badsig.json"
rm -f "$work/u.msg" "$work/untrusted.pub"

# A tampered payload carrying the genuine signature -> 400. The signature is valid for the
# bytes mkpkg.sh signed; the bytes uploaded are not. One byte is flipped inside the compressed
# stream, which is exactly the substitution an attacker makes, and the signature covers the
# file's sha256 so the server must refuse it before it ever tries to open it as an archive.
tamp=$(mkfixture "verify-repo-tamper" "1.0" "" "$work/stage-tamper")
cp "$tamp" "$work/verify-repo-tampered-1.0-x86_64.clay"
cp "$tamp.sig" "$work/verify-repo-tampered-1.0-x86_64.clay.sig"
printf 'X' | dd of="$work/verify-repo-tampered-1.0-x86_64.clay" bs=1 seek=200 \
    conv=notrunc status=none
if cmp -s "$tamp" "$work/verify-repo-tampered-1.0-x86_64.clay"; then
    bad "the tamper fixture is identical to the genuine package" "the 400 case would be vacuous"
else
    ok "the tamper fixture differs from the genuine package" "one byte flipped at offset 200"
fi
before=$(repo_state)
code=$(curl -sS -o "$work/tamper.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$work/verify-repo-tampered-1.0-x86_64.clay" \
    -F "signature=@$work/verify-repo-tampered-1.0-x86_64.clay.sig" \
    "http://127.0.0.1:$port/api/upload" || true)
post_upload "$code" "a tampered payload with a real .sig is refused" 400 "$work/tamper.json"

# --- 14d) the index: deps from the manifest, newest version numerically --------
dep_pkg=$(mkfixture "verify-repo-deps" "1.0" "libfoo,libbar" "$work/stage-deps")
before=$(repo_state)
code=$(curl -sS -o "$work/deps.json" -w '%{http_code}' \
    -H "Authorization: Bearer verify-secret" \
    -F "package=@$dep_pkg" -F "signature=@$dep_pkg.sig" \
    "http://127.0.0.1:$port/api/upload" || true)
post_accept "$code" "a signed package with deps is accepted" "$work/deps.json"
if curl -fsS "http://127.0.0.1:$port/index.txt" \
    | grep -q '^verify-repo-deps|1.0|x86_64|libfoo,libbar|'; then
    ok "index deps come from the package manifest" \
       "field 4 = $(curl -fsS "http://127.0.0.1:$port/index.txt" | grep '^verify-repo-deps|' | cut -d'|' -f4)"
else
    bad "index deps come from the package manifest" \
       "$(curl -fsS "http://127.0.0.1:$port/index.txt" | grep '^verify-repo-deps|' || echo 'no row')"
fi

# 9.2 and 10.0 of the same package: a byte compare would advertise 9.2 as the newest.
v92=$(mkfixture "verify-repo-order" "9.2" "" "$work/stage-92")
v100=$(mkfixture "verify-repo-order" "10.0" "" "$work/stage-100")
for v in "$v92" "$v100"; do
    curl -sS -o /dev/null -H "Authorization: Bearer verify-secret" \
        -F "package=@$v" -F "signature=@$v.sig" \
        "http://127.0.0.1:$port/api/upload" >/dev/null
done
if row=$(curl -fsS "http://127.0.0.1:$port/index.txt" | grep '^verify-repo-order|'); then
    if [ "$(printf '%s' "$row" | cut -d'|' -f2)" = "10.0" ]; then
        ok "the index orders versions numerically" "9.2 and 10.0 both published, index says 10.0"
    else
        bad "the index orders versions numerically" "index says $(printf '%s' "$row" | cut -d'|' -f2)"
    fi
else
    bad "the index orders versions numerically" "no row for verify-repo-order"
fi

# The URL clay-pkg consumes, and the .sig it derives from it by appending ".sig".
if row=$(curl -fsS "http://127.0.0.1:$port/index.txt" | grep '^verify-repo-deps|'); then
    url=$(printf '%s' "$row" | cut -d'|' -f7)
    if [ "$url" = "/packages/verify-repo-deps-1.0-x86_64.clay" ]; then
        ok "the index URL is the one clay-pkg resolves" "field 7 = $url"
    else
        bad "the index URL is the one clay-pkg resolves" "field 7 = $url"
    fi
    if curl -fsS "http://127.0.0.1:$port$url.sig" -o "$work/url.sig" \
        && cmp -s "$work/url.sig" "$dep_pkg.sig"; then
        ok "\$url.sig is served beside the package" "byte identical to the uploaded .sig"
    else
        bad "\$url.sig is served beside the package" "the URL clay-pkg derives does not resolve"
    fi
fi

# --- 14e) an in-progress upload is not reachable ------------------------------
# A temp file from an interrupted upload lives in the served directory by design (that is what
# makes the publish atomic), so the download path has to refuse it explicitly.
tmpf="$repo/.clay-upload-leftover"
printf 'half a package\n' > "$tmpf"
if curl -fsS --max-time 5 "http://127.0.0.1:$port/packages/.clay-upload-leftover" >/dev/null 2>&1; then
    bad "an in-progress upload is not downloadable" "the temp file was served"
else
    ok "an in-progress upload is not downloadable" "refused, as a dotfile"
fi
if curl -fsS --max-time 5 "http://127.0.0.1:$port/index.txt" 2>/dev/null | grep -q 'clay-upload'; then
    bad "an in-progress upload is not indexed" "a temp file appeared in the index"
else
    ok "an in-progress upload is not indexed" ""
fi
rm -f "$tmpf"

# A directory listing of the whole repository is not a feature of an index endpoint.
if curl -fsS --max-time 5 "http://127.0.0.1:$port/packages/" 2>/dev/null | grep -qi 'directory listing'; then
    bad "the download path serves no directory listing" "it answered with one"
else
    ok "the download path serves no directory listing" ""
fi

stop_server "$srv_pid"; srv_pid=

# --- verdict ----------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && echo "PHASE 11 REPO SERVER VERIFIED"
exit $(( fail ? 1 : 0 ))