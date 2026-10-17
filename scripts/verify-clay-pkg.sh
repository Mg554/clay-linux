#!/usr/bin/env bash
# The M4 gate for clay-pkg: run the REAL src/clay-pkg/clay-pkg.sh against a throwaway root,
# over a REAL repository, and assert the behaviour the review found broken.
#
# WHY A THROWAWAY ROOT AND NOT THE HOST
# -------------------------------------
# clay-pkg writes to /var/lib/clay, extracts tar payloads into / and removes paths under /.
# Running it against the machine it is being tested from would be the most destructive test
# ever written, and this host's own / is Debian, not CLAY. So the script is run inside
# `bwrap --bind <throwaway root> /`: inside that namespace the throwaway root IS /, so
# /var/lib/clay/installed, /usr/lib/clay/trusted-keys, /etc/clay/repos.conf, /tmp and `tar -C /`
# are the real paths the real code uses. No path-prefix override, no CLAY_ROOT, no second code
# path: the only thing that differs from a CLAY system is which userland binaries are present,
# and the host's filesystem is not reachable at all (every absolute path outside the throwaway
# root either does not exist or is empty).
#
# `bwrap --bind` is checked by the "sandbox is not the host" case below, not assumed.
#
# WHAT IS ASSERTED (the review's findings, one section each)
#   B-2  remote install/upgrade: the .sig is downloaded, the index URL is resolved, the index
#        sha256 is checked, and upgrade-all reads field 7 rather than field 3.
#   B-3  remove/upgrade: no abort on directories, ownership-aware removal (a path another
#        installed package owns is never deleted; a non-empty directory is never deleted), and
#        an upgrade that is staged and survives a failure with the old version intact.
#   H-3  no /tmp TOCTOU (mktemp -d, mode 700, trap-cleaned), the signature is checked on the
#        same copy that is extracted, and downgrades are refused without an explicit flag.
#   M-3  exact dependency matching, correct rollback name parsing, and a verify-installed that
#        agrees with the file list the installer actually wrote.
#
# TWO CONTROL ARMS, because a suite that cannot fail proves nothing:
#   * the untrusted-signature arm proves the refusal is about TRUST and not about a broken
#     signature -- the same signature is verified, by the same key, in the harness itself;
#   * CLAY_PKG_SH=<other clay-pkg.sh> runs this suite against a different implementation, which
#     is how the mutation check in the M4 report was done (e.g. against HEAD's clay-pkg.sh).
#
# Usage:  bash scripts/verify-clay-pkg.sh
# Env:    CLAY_PKG_SH   path to the clay-pkg script under test
#                       (default: src/clay-pkg/clay-pkg.sh)
# Exit:   0 only when every check passed.
set -u
export LC_ALL=C

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CLAY_PKG="${CLAY_PKG_SH:-$project_root/src/clay-pkg/clay-pkg.sh}"

scratch="$project_root/build/scratch/m4"
gate="$scratch/verify-clay-pkg"
log="$scratch/verify-clay-pkg.log"

[ -f "$CLAY_PKG" ] || { echo "FAIL: no clay-pkg at $CLAY_PKG" >&2; exit 1; }

# ---------------------------------------------------------------- output
pass=0; fail=0
say() { printf '%s\n' "$*"; printf '%s\n' "$*" >> "$log"; }
ok()  { say "$(printf 'PASS  %-56s %s' "$1" "${2:-}")"; pass=$((pass+1)); }
bad() { say "$(printf 'FAIL  %-56s %s' "$1" "${2:-}")"; fail=$((fail+1)); }
sec() { say ""; say "== $1"; }
dump() {   # indent captured command output into the log; print nothing to stdout
    local l
    while IFS= read -r l; do printf '    | %s\n' "$l" >> "$log"; done
}
fatal() { say ""; say "ABORT: $*"; printf '%d passed, %d failed\n' "$pass" "$fail"; exit 1; }

# ---------------------------------------------------------------- clean slate
# "run twice from a clean state" is the exit criterion, so the state IS cleaned here rather
# than being assumed clean.
rm -rf "$gate"
mkdir -p "$gate" || fatal "cannot create $gate"
: > "$log"
say "clay-pkg gate   $(date '+%Y-%m-%d %H:%M:%S')"
say "  script under test : $CLAY_PKG"
say "  sha256            : $(sha256sum "$CLAY_PKG" | cut -d' ' -f1)"
say "  throwaway root    : $gate/root"

root="$gate/root"
repo="$gate/repo"          # served by the project's own clay-repo-server
lie="$gate/repo-lie"       # hand-written index: correct package, WRONG sha256
old="$gate/repo-old"       # hand-written index: an OLDER version of an installed package
fix="$gate/fix"            # fixtures
SRV_PID=""; HTTP_PID=""; LIE_PID=""; OLD_PID=""
server_bin="$gate/clay-repo-server"
cleanup() {
    local p
    for p in "$SRV_PID" "$HTTP_PID" "$LIE_PID" "$OLD_PID"; do
        [ -n "$p" ] && kill "$p" 2>/dev/null
    done
    wait 2>/dev/null
    return 0
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------- the throwaway root
# Exactly the userland clay-pkg needs, copied in. Debian is usr-merged, so the copy mirrors
# that; /bin/sh is required because GNU tar runs its filter programs through it -- without it
# `tar -cJf`/`-xJf` die with "xz: Cannot exec: No such file or directory", which looks like a
# missing xz and is not.
mkroot() {
    mkdir -p "$root"/usr/bin "$root"/usr/sbin "$root"/usr/lib/clay/trusted-keys \
             "$root"/usr/share "$root"/usr/lib/ssl "$root"/etc/clay \
             "$root"/var/lib/clay "$root"/tmp "$root"/root "$root"/usr/lib64
    ln -sfn usr/bin   "$root/bin"
    ln -sfn usr/sbin  "$root/sbin"
    ln -sfn usr/lib   "$root/lib"
    ln -sfn usr/lib64 "$root/lib64"
    local p real lib
    for p in bash env sh tar xz openssl curl sha256sum cut sort grep find awk date mkdir rm \
             rmdir cat dirname basename readlink wc head mktemp cp mv chmod ls touch sed tail tac; do
        real=$(command -v "$p" 2>/dev/null) || fatal "host has no '$p', cannot build the root"
        cp -fL "$real" "$root/usr/bin/$p"; chmod 0755 "$root/usr/bin/$p"
        ldd "$real" 2>/dev/null | awk '{ if ($1 ~ /^\//) print $1; else if ($3 ~ /^\//) print $3 }' |
        while read -r lib; do
            [ -e "$root$lib" ] && continue
            mkdir -p "$root$(dirname "$lib")"
            cp -fL "$lib" "$root$lib" 2>/dev/null
            chmod 0755 "$root$lib" 2>/dev/null
        done
    done
    cp -fL "$(readlink -f /lib64/ld-linux-x86-64.so.2)" "$root/usr/lib64/ld-linux-x86-64.so.2"
    [ -e /etc/ld.so.cache ] && cp -f /etc/ld.so.cache "$root/etc/ld.so.cache"
    [ -e /usr/lib/ssl/openssl.cnf ] && cp -f /usr/lib/ssl/openssl.cnf "$root/usr/lib/ssl/openssl.cnf"
    mkdir -p "$root/usr/lib/ssl/openssl.cnf.d"
    cp -f /usr/lib/ssl/openssl.cnf.d/* "$root/usr/lib/ssl/openssl.cnf.d/" 2>/dev/null
    # The trust anchor: the project's release public key, installed the way CLAY installs it.
    cp -f "$project_root/keys/clay-release-ed25519.pub" \
          "$root/usr/lib/clay/trusted-keys/clay-release-ed25519.pub"
    return 0
}
mkroot || fatal "could not build the throwaway root"

# Run a command with the throwaway root as /. The host filesystem is not reachable; the only
# host paths bound in are READ-ONLY and are the things under test (the clay-pkg script itself,
# the fixtures and packages/). The script is bind-mounted at its own absolute path rather than
# copied in, so what runs here is the file in the tree, not a snapshot of it.
inroot() {
    bwrap --bind "$root" / \
          --ro-bind "$CLAY_PKG" "$CLAY_PKG" \
          --ro-bind "$fix" "$fix" \
          --ro-bind "$project_root/packages" "$project_root/packages" \
          --proc /proc --dev /dev -- \
        /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LC_ALL=C "$@"
}
OUT=""; RC=0
clay() {   # <clay-pkg args...>  -> $OUT, $RC
    OUT=$(inroot /bin/bash "$CLAY_PKG" "$@" 2>&1); RC=$?
}
sha_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
tree_hash() {   # stable digest of a subtree's contents (paths + bytes)
    ( cd "$1" 2>/dev/null && find . -type f | LC_ALL=C sort | while read -r f; do
        printf '%s ' "$f"; sha256sum "$f" | cut -d' ' -f1; done ) | sha256sum | cut -d' ' -f1
}

# ---------------------------------------------------------------- fixtures
mkpkg() {  # <stage> <name> <ver> <deps> <out.clay> -- the project's own signer
    bash "$project_root/scripts/mkpkg.sh" "$1" "$2" "$3" "$4" "$5" \
        > "$gate/mkpkg-$2-$3.log" 2>&1 || { dump < "$gate/mkpkg-$2-$3.log"; fatal "mkpkg.sh failed for $2-$3"; }
}

# The untrusted test key. This is the same key and the same location
# scripts/verify-package-signatures.sh uses (negative control 6); it is NOT in the keyring and
# its contents are never printed here -- only its path is.
untrusted_priv="$project_root/keys/clay-untrusted-test-ed25519.pem"
if [ ! -f "$untrusted_priv" ]; then
    openssl genpkey -algorithm ed25519 -out "$untrusted_priv" 2>/dev/null \
        || fatal "cannot create the untrusted test key at $untrusted_priv"
    chmod 0600 "$untrusted_priv"
fi
sign_untrusted() {  # <file.clay> -- a valid signature by a key CLAY does not trust
    printf 'clay-package-v1 %s' "$(sha256sum "$1" | cut -d' ' -f1)" > "$gate/.untrusted.msg"
    openssl pkeyutl -sign -inkey "$untrusted_priv" -rawin -in "$gate/.untrusted.msg" \
        -out "$1.sig" 2>/dev/null || fatal "untrusted signing failed"
    rm -f "$gate/.untrusted.msg"
}

mkdir -p "$fix" "$repo" "$lie/packages" "$old/packages"

# clay-m4-libs owns data/shared.txt -- the file clay-m4-tool ALSO owns. Shared ownership is
# what an ownership-aware removal has to survive.
mkdir -p "$fix/libs/usr/share/clay-m4tool/data"
printf 'shared payload, owned by two packages\n' > "$fix/libs/usr/share/clay-m4tool/data/shared.txt"
printf 'libs only\n' > "$fix/libs/usr/share/clay-m4tool/data/libs.txt"
mkpkg "$fix/libs" clay-m4-libs 1.0 "" "$fix/clay-m4-libs-1.0-x86_64.clay"

# clay-m4-tool 1.0 and 1.1. The name is HYPHENATED on purpose: `cut -d'-' -f1` resolves it to
# "clay", which is a package that does not exist (M-3).
mkdir -p "$fix/tool10/usr/share/clay-m4tool/data"
printf 'tool v1.0\n' > "$fix/tool10/usr/share/clay-m4tool/tool.txt"
printf 'shared payload, owned by two packages\n' > "$fix/tool10/usr/share/clay-m4tool/data/shared.txt"
printf 'only in 1.0\n' > "$fix/tool10/usr/share/clay-m4tool/data/tool-1.0.txt"
mkpkg "$fix/tool10" clay-m4-tool 1.0 "" "$fix/clay-m4-tool-1.0-x86_64.clay"

mkdir -p "$fix/tool11/usr/share/clay-m4tool/data/zz-nested"
printf 'tool v1.1\n' > "$fix/tool11/usr/share/clay-m4tool/tool.txt"
printf 'shared payload, owned by two packages\n' > "$fix/tool11/usr/share/clay-m4tool/data/shared.txt"
printf 'only in 1.1\n' > "$fix/tool11/usr/share/clay-m4tool/data/tool-1.1.txt"
printf 'new subdirectory in 1.1\n' > "$fix/tool11/usr/share/clay-m4tool/data/zz-nested/deep.txt"
mkpkg "$fix/tool11" clay-m4-tool 1.1 "" "$fix/clay-m4-tool-1.1-x86_64.clay"

mkdir -p "$fix/tool09/usr/share/clay-m4tool/data"
printf 'tool v0.9\n' > "$fix/tool09/usr/share/clay-m4tool/tool.txt"
printf 'shared payload, owned by two packages\n' > "$fix/tool09/usr/share/clay-m4tool/data/shared.txt"
printf 'only in 0.9\n' > "$fix/tool09/usr/share/clay-m4tool/data/tool-0.9.txt"
mkpkg "$fix/tool09" clay-m4-tool 0.9 "" "$fix/clay-m4-tool-0.9-x86_64.clay"

# alpha / alpha-libs / user -- the M-3 `grep -w` false positive. `grep -qw clay-m4-alpha` matches
# the string "clay-m4-alpha-libs", so the old dependency check refused to remove clay-m4-alpha
# even though only clay-m4-user depends on clay-m4-alpha-libs.
mkdir -p "$fix/alpha/usr/share/clay-m4alpha"
printf 'alpha\n' > "$fix/alpha/usr/share/clay-m4alpha/alpha.txt"
mkpkg "$fix/alpha" clay-m4-alpha 1.0 "" "$fix/clay-m4-alpha-1.0-x86_64.clay"
mkdir -p "$fix/alphalibs/usr/share/clay-m4alpha"
printf 'alpha libs\n' > "$fix/alphalibs/usr/share/clay-m4alpha/libs.txt"
mkpkg "$fix/alphalibs" clay-m4-alpha-libs 1.0 "" "$fix/clay-m4-alpha-libs-1.0-x86_64.clay"
mkdir -p "$fix/user/usr/share/clay-m4user"
printf 'user\n' > "$fix/user/usr/share/clay-m4user/user.txt"
mkpkg "$fix/user" clay-m4-user 1.0 "clay-m4-alpha-libs" "$fix/clay-m4-user-1.0-x86_64.clay"

# needsdep depends on something that is never installed.
mkdir -p "$fix/needsdep/usr/share/clay-m4dep"
printf 'dep\n' > "$fix/needsdep/usr/share/clay-m4dep/dep.txt"
mkpkg "$fix/needsdep" clay-m4-needsdep 1.0 "clay-m4-notinstalled" "$fix/clay-m4-needsdep-1.0-x86_64.clay"

# badsig: a real, valid archive signed by the untrusted key. Its signature is genuinely valid --
# the harness proves that below, so a refusal can only mean "CLAY does not trust the signer".
cp "$fix/clay-m4-libs-1.0-x86_64.clay" "$fix/clay-m4-badsig-1.0-x86_64.clay"
cp "$fix/clay-m4-libs-1.0-x86_64.clay.sig" "$fix/clay-m4-badsig-1.0-x86_64.clay.sig"
sign_untrusted "$fix/clay-m4-badsig-1.0-x86_64.clay"

# tampered: a REPACKED but structurally valid package carrying the original signature. Appending
# bytes would make the archive undecodable and the failure would be about that, not about
# authenticity.
tar -xf "$fix/clay-m4-libs-1.0-x86_64.clay" -C "$fix" || fatal "cannot unpack the fixture"
mkdir -p "$fix/repack/payload" "$fix/repack/meta"
tar -xf "$fix/clay-m4-libs-1.0-x86_64.clay" -C "$fix/repack/payload" --exclude='./.clay' --exclude='.clay'
tar -xf "$fix/clay-m4-libs-1.0-x86_64.clay" -C "$fix/repack/meta" .clay/manifest
printf 'TAMPERED\n' >> "$fix/repack/payload/usr/share/clay-m4tool/data/libs.txt"
tar --sort=name --owner=0 --group=0 -cJf "$fix/clay-m4-tampered-1.0-x86_64.clay" \
    -C "$fix/repack/payload" . -C "$fix/repack/meta" .clay || fatal "cannot repack the fixture"
cp "$fix/clay-m4-libs-1.0-x86_64.clay.sig" "$fix/clay-m4-tampered-1.0-x86_64.clay.sig"
tar -xOf "$fix/clay-m4-tampered-1.0-x86_64.clay" .clay/manifest | grep -q '^name: ' \
    || fatal "the tampered fixture is malformed, not tampered"

# unsigned: the same archive with no .sig at all.
cp "$fix/clay-m4-libs-1.0-x86_64.clay" "$fix/clay-m4-unsigned-1.0-x86_64.clay"
rm -f "$fix/clay-m4-unsigned-1.0-x86_64.clay.sig"

# ---------------------------------------------------------------- repositories
if ! (cd "$project_root/src/clay-repo-server" && go build -o "$server_bin" .) \
        > "$gate/repo-build.log" 2>&1; then
    dump < "$gate/repo-build.log"; fatal "clay-repo-server does not build"
fi
cp -f "$fix/clay-m4-tool-1.0-x86_64.clay" "$fix/clay-m4-tool-1.0-x86_64.clay.sig" \
      "$fix/clay-m4-tool-1.1-x86_64.clay" "$fix/clay-m4-tool-1.1-x86_64.clay.sig" \
      "$fix/clay-m4-libs-1.0-x86_64.clay" "$fix/clay-m4-libs-1.0-x86_64.clay.sig" \
      "$fix/clay-m4-badsig-1.0-x86_64.clay" "$fix/clay-m4-badsig-1.0-x86_64.clay.sig" \
      "$fix/clay-m4-tampered-1.0-x86_64.clay" "$fix/clay-m4-tampered-1.0-x86_64.clay.sig" \
      "$repo/"

start_repo_server() {   # <dir> <logname> ; sets SRV_PORT/SRV_PID
    local dir="$1" nm="$2" tries=0 p pid
    while [ $tries -lt 8 ]; do
        p=$(( 43000 + (RANDOM % 5000) ))
        if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$p/health" 2>/dev/null; then
            tries=$((tries + 1)); continue
        fi
        CLAY_REPO_PKGS="$dir" CLAY_REPO_ADDR="127.0.0.1:$p" \
        CLAY_REPO_API_KEY="verify-clay-pkg-key" CLAY_REPO_READONLY=true \
            "$server_bin" > "$gate/$nm.log" 2>&1 &
        pid=$!
        local i
        for i in $(seq 1 60); do
            if curl -fsS --max-time 1 "http://127.0.0.1:$p/health" 2>/dev/null | grep -q '"status":"ok"'
            then SRV_PORT=$p; SRV_PID=$pid; return 0; fi
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        tries=$((tries + 1))
    done
    return 1
}
start_http() {   # <dir> <logname> ; sets HTTP_PORT/HTTP_PID  (a plain file server, no index)
    local dir="$1" nm="$2" tries=0 p pid i
    while [ $tries -lt 8 ]; do
        p=$(( 48000 + (RANDOM % 2000) ))
        if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$p/" 2>/dev/null; then
            tries=$((tries + 1)); continue
        fi
        python3 -m http.server "$p" --bind 127.0.0.1 --directory "$dir" \
            > "$gate/$nm.log" 2>&1 &
        pid=$!
        for i in $(seq 1 60); do
            curl -fsS --max-time 1 "http://127.0.0.1:$p/index.txt" >/dev/null 2>&1 \
                && { HTTP_PORT=$p; HTTP_PID=$pid; return 0; }
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        tries=$((tries + 1))
    done
    return 1
}
SRV_PORT=""; HTTP_PORT=""; LIE_PORT=""; OLD_PORT=""
start_repo_server "$repo" "repo-server" || fatal "could not start clay-repo-server"
say "  repo server    : http://127.0.0.1:$SRV_PORT (clay-repo-server, read-only, 127.0.0.1)"

# A hand-written index with the RIGHT package and a WRONG sha256: what a lying repository or a
# man-in-the-middle serves, since the index itself is unsigned. The package and its signature
# are the genuine ones, so the download succeeds and only the digest is wrong -- a 404 here
# would be a different failure.
cp -f "$fix/clay-m4-libs-1.0-x86_64.clay" "$fix/clay-m4-libs-1.0-x86_64.clay.sig" "$lie/packages/"
{
    printf '# index written by hand: the package is genuine, the digest is not\n'
    printf 'clay-m4-libs|1.0|x86_64||'
    printf '%064d|clay-m4-libs 1.0 served with a wrong digest|/packages/clay-m4-libs-1.0-x86_64.clay\n' 0
} > "$lie/index.txt"
# An older version of a package that will be installed at 1.1: a downgrade, correctly signed.
cp -f "$fix/clay-m4-tool-0.9-x86_64.clay" "$fix/clay-m4-tool-0.9-x86_64.clay.sig" "$old/packages/"
{
    printf '# index written by hand: an older version, correctly signed\n'
    printf 'clay-m4-tool|0.9|x86_64||%s|clay-m4-tool 0.9|/packages/clay-m4-tool-0.9-x86_64.clay\n' \
        "$(sha_of "$fix/clay-m4-tool-0.9-x86_64.clay")"
} > "$old/index.txt"
start_http "$lie" "repo-lie" || fatal "could not start the lying-repository server"
LIE_PORT=$HTTP_PORT; LIE_PID=$HTTP_PID; HTTP_PID=""
start_http "$old" "repo-old" || fatal "could not start the old-repository server"
OLD_PORT=$HTTP_PORT; OLD_PID=$HTTP_PID; HTTP_PID=""
say "  lying repo     : http://127.0.0.1:$LIE_PORT (wrong index digest)"
say "  downgrade repo : http://127.0.0.1:$OLD_PORT (index advertises 0.9)"

printf '# real repo (clay-repo-server)\nreal|http://127.0.0.1:%s|1\n' "$SRV_PORT" > "$root/etc/clay/repos.conf"

# ================================================================= 1. the sandbox
sec "1. the throwaway root is not the host"
out=$(inroot /bin/sh -c 'touch /usr/m4-canary' 2>&1); rc=$?
if [ $rc -eq 0 ] && [ -f "$root/usr/m4-canary" ] && [ ! -e /usr/m4-canary ]; then
    ok "a write inside the sandbox lands in the throwaway root" \
       "root/usr/m4-canary created; /usr/m4-canary absent on the host"
else
    bad "a write inside the sandbox lands in the throwaway root" \
        "rc=$rc, in root=$([ -f "$root/usr/m4-canary" ] && echo yes || echo no), on host=$([ -e /usr/m4-canary ] && echo yes || echo no)"
fi
rm -f "$root/usr/m4-canary"
# The host's /etc is Debian's. If the sandbox could see it, every /etc path clay-pkg and the
# gate use would be the host's.
if [ -e /etc/debian_version ] && ! inroot /bin/sh -c 'test -e /etc/debian_version'; then
    ok "the host filesystem is unreachable from the sandbox" "/etc/debian_version exists here, not in there"
else
    bad "the host filesystem is unreachable from the sandbox" "the host /etc is visible inside"
fi
clay list
if [ $RC -eq 0 ]; then ok "clay-pkg list runs on the fresh root" "rc=0, empty database"
else bad "clay-pkg list runs on the fresh root" "rc=$RC: $(printf '%s' "$OUT" | tail -1)"; fi

# ================================================================= 2. install-local
sec "2. install-local (a REAL package from packages/)"
real_pkg="$project_root/packages/clay-busd-1.0-x86_64.clay"
[ -f "$real_pkg" ] || fatal "missing $real_pkg"
payload=$(tar -tf "$real_pkg" | grep -v '^\./\.clay' | grep -v '/$' | head -1)
payload="${payload#./}"
clay install "$real_pkg"
dump <<< "$OUT"
if [ $RC -eq 0 ] && [ -f "$root/$payload" ]; then
    ok "install-local installs a real packages/ package" "$(basename "$real_pkg") -> /$payload"
else bad "install-local installs a real packages/ package" "rc=$RC, /$payload present=$([ -f "$root/$payload" ] && echo yes || echo no)"; fi
if [ "$(awk 'NF{print NF; exit}' "$root/var/lib/clay/installed/clay-busd/files")" = "3" ]; then
    ok "the recorded file list is the manifest's own format" \
       "first entry: $(head -1 "$root/var/lib/clay/installed/clay-busd/files" | awk '{print "path "$1", hash="substr($2,1,12)"..., mode="$3}')"
else
    bad "the recorded file list is the manifest's own format" \
        "expected 3 fields per line, got $(head -1 "$root/var/lib/clay/installed/clay-busd/files" | awk '{print NF}')"
fi

sec "3. install-local refuses what it must"
clay install "$fix/clay-m4-needsdep-1.0-x86_64.clay"; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -q 'Missing dependency: clay-m4-notinstalled' \
   && [ ! -e "$root/usr/share/clay-m4dep/dep.txt" ]; then
    ok "a missing dependency is refused, nothing extracted" "rc=$RC, payload absent"
else bad "a missing dependency is refused, nothing extracted" "rc=$RC"; fi

clay install "$fix/clay-m4-unsigned-1.0-x86_64.clay"; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -q 'no signature'; then
    ok "a package with no .sig is refused" "UNVERIFIED, rc=$RC"
else bad "a package with no .sig is refused" "rc=$RC"; fi

# Control: the untrusted signature is genuinely valid, so the refusal below is about TRUST.
untrusted_pub="$gate/untrusted.pub"
openssl pkey -in "$untrusted_priv" -pubout -out "$untrusted_pub" 2>/dev/null
printf 'clay-package-v1 %s' "$(sha_of "$fix/clay-m4-badsig-1.0-x86_64.clay")" > "$gate/u.msg"
if openssl pkeyutl -verify -pubin -inkey "$untrusted_pub" -rawin -in "$gate/u.msg" \
        -sigfile "$fix/clay-m4-badsig-1.0-x86_64.clay.sig" >/dev/null 2>&1; then
    ok "control: the untrusted signature is genuinely valid" "so the refusal is about trust"
else
    bad "control: the untrusted signature is genuinely valid" "control broken"
fi
rm -f "$gate/u.msg"
clay install "$fix/clay-m4-badsig-1.0-x86_64.clay"; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -qi 'REJECTED' \
   && [ ! -e "$root/usr/share/clay-m4tool/data/libs.txt" ]; then
    ok "a package signed by an untrusted key is refused" "REJECTED, nothing extracted"
else bad "a package signed by an untrusted key is refused" "rc=$RC"; fi

clay install "$fix/clay-m4-tampered-1.0-x86_64.clay"; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -qi 'REJECTED'; then
    ok "a tampered payload with a real .sig is refused" "REJECTED, rc=$RC"
else bad "a tampered payload with a real .sig is refused" "rc=$RC"; fi

# ================================================================= 4. sync
sec "4. sync against the project's own clay-repo-server"
clay sync; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ -f "$root/var/lib/clay/index/real.idx" ] \
   && grep -q '^clay-m4-tool|1.1|' "$root/var/lib/clay/index/real.idx"; then
    ok "sync fetches the index from 127.0.0.1" \
       "real.idx: $(grep '^clay-m4-tool|' "$root/var/lib/clay/index/real.idx" | cut -d'|' -f1-2,7)"
else bad "sync fetches the index from 127.0.0.1" "rc=$RC"; fi
if grep -q '^clay-m4-libs|1.0|[^|]*|[^|]*|[^|]*|.*|/packages/clay-m4-libs-1.0-x86_64.clay$' \
        "$root/var/lib/clay/index/real.idx"; then
    ok "the index URL is relative, exactly as the server writes it" \
       "field 7 = $(awk -F'|' '$1=="clay-m4-libs"{print $7}' "$root/var/lib/clay/index/real.idx")"
else
    bad "the index URL is relative, exactly as the server writes it" "field 7 unexpected"
fi

# ================================================================= 5. install-remote
sec "5. install-remote (B-2)"
# A decoy at the predictable path the old code used. It must survive untouched: if the
# download still went to /tmp/<name>-<ver>.clay it would be overwritten.
printf 'DECOY - must never be used\n' > "$root/tmp/clay-m4-libs-1.0-x86_64.clay"
clay install-remote clay-m4-libs; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ -f "$root/usr/share/clay-m4tool/data/libs.txt" ] \
   && [ "$(cat "$root/usr/share/clay-m4tool/data/libs.txt")" = "libs only" ]; then
    ok "install-remote installs the genuine package" "libs.txt from the repository"
else bad "install-remote installs the genuine package" "rc=$RC"; fi
if grep -q 'Signature OK' <<< "$OUT"; then
    ok "install-remote downloaded and verified the .sig" \
       "$(grep -m1 'Signature OK' <<< "$OUT")"
else
    bad "install-remote downloaded and verified the .sig" "no 'Signature OK' in the output"
fi
if [ "$(cat "$root/tmp/clay-m4-libs-1.0-x86_64.clay" 2>/dev/null)" = "DECOY - must never be used" ]; then
    ok "the predictable /tmp/<name>-<ver>.clay is never written" "the decoy was left alone"
else
    bad "the predictable /tmp/<name>-<ver>.clay is never written" "the decoy was overwritten"
fi
# Removed now so that section 17 can assert that /tmp is empty rather than holding the
# gate's own decoy.
rm -f "$root/tmp/clay-m4-libs-1.0-x86_64.clay"
clay install-remote clay-m4-badsig; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -qi 'REJECTED'; then
    ok "install-remote refuses an untrusted signer too" "REJECTED, rc=$RC"
else bad "install-remote refuses an untrusted signer too" "rc=$RC"; fi
clay install-remote clay-m4-tampered; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -qi 'REJECTED'; then
    ok "install-remote refuses a tampered payload (same copy verified)" "REJECTED, rc=$RC"
else bad "install-remote refuses a tampered payload (same copy verified)" "rc=$RC"; fi

sec "6. the index digest is checked (B-2/H-3)"
# Enable the lying repository alongside the real one and re-sync, so both indexes are present.
printf '# real and the lying one\nreal|http://127.0.0.1:%s|1\nlie|http://127.0.0.1:%s|1\n' \
    "$SRV_PORT" "$LIE_PORT" > "$root/etc/clay/repos.conf"
clay install-remote clay-m4-libs; dump <<< "$OUT"
if [ $RC -eq 0 ] && grep -q 'already installed' <<< "$OUT"; then
    ok "install-remote of the indexed version is a no-op" "$(printf '%s' "$OUT" | tail -1)"
else bad "install-remote of the indexed version is a no-op" "rc=$RC"; fi
clay sync >/dev/null 2>&1
if [ -f "$root/var/lib/clay/index/lie.idx" ] && grep -q '^clay-m4-libs|' "$root/var/lib/clay/index/lie.idx"; then
    ok "the lying repository's index is present" \
       "digest field = $(awk -F'|' '$1=="clay-m4-libs"{print substr($5,1,16)"..."}' "$root/var/lib/clay/index/lie.idx"), real = $(awk -F'|' '$1=="clay-m4-libs"{print substr($5,1,16)"..."}' "$root/var/lib/clay/index/real.idx")"
else
    bad "the lying repository's index is present" "no lie.idx"
fi
# Narrow to the lying repository alone, remove the package, and install-remote must refuse.
clay remove clay-m4-libs >/dev/null 2>&1
printf '# the lying one only\nlie|http://127.0.0.1:%s|1\n' "$LIE_PORT" > "$root/etc/clay/repos.conf"
clay sync >/dev/null 2>&1
clay install-remote clay-m4-libs; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -qiE 'digest|sha256|does not match'; then
    ok "install-remote refuses a package whose index digest is wrong" \
       "$(printf '%s' "$OUT" | grep -iE 'digest|sha256|does not match' | head -1)"
else bad "install-remote refuses a package whose index digest is wrong" "rc=$RC"; fi
if [ ! -e "$root/usr/share/clay-m4tool/data/libs.txt" ]; then
    ok "nothing is extracted when the digest does not match" "libs.txt absent"
else
    bad "nothing is extracted when the digest does not match" "libs.txt was installed"
fi
printf 'real|http://127.0.0.1:%s|1\n' "$SRV_PORT" > "$root/etc/clay/repos.conf"
clay sync >/dev/null 2>&1

# ================================================================= 7. remove
sec "7. remove (B-3): ownership, directories, no abort"
clay install-remote clay-m4-libs >/dev/null 2>&1
clay install "$fix/clay-m4-tool-1.0-x86_64.clay" >/dev/null 2>&1
# clay-m4-tool and clay-m4-libs BOTH own data/shared.txt.
[ -d "$root/var/lib/clay/installed/clay-m4-tool" ] && [ -d "$root/var/lib/clay/installed/clay-m4-libs" ] \
    || fatal "cannot set up the shared-file case"
clay remove clay-m4-tool; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ ! -d "$root/var/lib/clay/installed/clay-m4-tool" ]; then
    ok "remove succeeds on a package that ships directories" "rc=0, state entry gone"
else bad "remove succeeds on a package that ships directories" "rc=$RC, state entry left behind"; fi
if [ ! -e "$root/usr/share/clay-m4tool/tool.txt" ] \
   && [ ! -e "$root/usr/share/clay-m4tool/data/tool-1.0.txt" ]; then
    ok "remove deletes the files this package alone owned" "tool.txt and tool-1.0.txt gone"
else bad "remove deletes the files this package alone owned" "files left behind"; fi
if [ -f "$root/usr/share/clay-m4tool/data/shared.txt" ]; then
    ok "remove never deletes a path another package owns" "data/shared.txt survives clay-m4-libs"
else bad "remove never deletes a path another package owns" "shared.txt was deleted"; fi
if [ -d "$root/usr/share/clay-m4tool/data" ] && [ -f "$root/usr/share/clay-m4tool/data/libs.txt" ]; then
    ok "remove never deletes a directory that is not empty" "data/ survives, still holds libs.txt"
else bad "remove never deletes a directory that is not empty" "data/ was removed"; fi

sec "8. remove: the last owner empties the directories"
clay remove clay-m4-libs; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ ! -e "$root/usr/share/clay-m4tool/data/shared.txt" ]; then
    ok "remove deletes shared.txt once no package owns it" "rc=0"
else bad "remove deletes shared.txt once no package owns it" "rc=$RC"; fi
if [ ! -e "$root/usr/share/clay-m4tool" ]; then
    ok "remove then removes the directories it emptied" "usr/share/clay-m4tool is gone"
else bad "remove then removes the directories it emptied" "left: $(find "$root/usr/share/clay-m4tool" -mindepth 1 2>/dev/null | tr '\n' ' ')"; fi

sec "9. remove: dependency matching is exact (M-3)"
clay install "$fix/clay-m4-alpha-1.0-x86_64.clay"  >/dev/null 2>&1
clay install "$fix/clay-m4-alpha-libs-1.0-x86_64.clay" >/dev/null 2>&1
clay install "$fix/clay-m4-user-1.0-x86_64.clay"  >/dev/null 2>&1
if [ -d "$root/var/lib/clay/installed/clay-m4-user" ]; then
    ok "three packages installed for the dependency test" "clay-m4-alpha, -alpha-libs, -user"
else bad "three packages installed for the dependency test" "setup failed"; fi
clay remove clay-m4-alpha; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ ! -d "$root/var/lib/clay/installed/clay-m4-alpha" ]; then
    ok "removing clay-m4-alpha succeeds although clay-m4-alpha-libs exists" \
       "grep -w would have matched clay-m4-alpha inside clay-m4-alpha-libs"
else bad "removing clay-m4-alpha succeeds although clay-m4-alpha-libs exists" "rc=$RC: $(printf '%s' "$OUT" | tail -1)"; fi
clay remove clay-m4-alpha-libs; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -q 'required by'; then
    ok "removing a package something depends on is still refused" \
       "$(printf '%s' "$OUT" | grep 'required by' | head -1)"
else bad "removing a package something depends on is still refused" "rc=$RC"; fi
clay remove clay-m4-user >/dev/null 2>&1
clay remove clay-m4-alpha-libs >/dev/null 2>&1

# ================================================================= 10. upgrade
sec "10. upgrade (B-3): staged, and it actually replaces"
clay install-remote clay-m4-libs >/dev/null 2>&1
clay install "$fix/clay-m4-tool-1.0-x86_64.clay" >/dev/null 2>&1
[ -f "$root/usr/share/clay-m4tool/data/tool-1.0.txt" ] || fatal "cannot set up the upgrade case"
before=$(tree_hash "$root/usr/share/clay-m4tool")
clay upgrade "$fix/clay-m4-tool-1.1-x86_64.clay"; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)" = "1.1" ]; then
    ok "upgrade moves the package to 1.1" "version file says 1.1"
else bad "upgrade moves the package to 1.1" "rc=$RC, version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)"; fi
if [ -f "$root/usr/share/clay-m4tool/data/tool-1.1.txt" ] && [ ! -e "$root/usr/share/clay-m4tool/data/tool-1.0.txt" ]; then
    ok "upgrade adds the new file and removes the old one" "tool-1.1.txt present, tool-1.0.txt gone"
else bad "upgrade adds the new file and removes the old one" "wrong file set"; fi
if [ -f "$root/usr/share/clay-m4tool/data/zz-nested/deep.txt" ]; then
    ok "upgrade creates a directory the new version brings" "data/zz-nested/deep.txt present"
else bad "upgrade creates a directory the new version brings" "data/zz-nested/deep.txt missing"; fi
if [ -f "$root/usr/share/clay-m4tool/data/shared.txt" ] \
   && [ "$(cat "$root/usr/share/clay-m4tool/tool.txt")" = "tool v1.1" ]; then
    ok "upgrade rewrote its own file and kept the shared one" "tool.txt is v1.1, shared.txt intact"
else bad "upgrade rewrote its own file and kept the shared one" "unexpected contents"; fi
[ "$before" != "$(tree_hash "$root/usr/share/clay-m4tool")" ] \
    && ok "upgrade really changed the tree" "digest moved" \
    || bad "upgrade really changed the tree" "digest unchanged -- the case is vacuous"

sec "11. upgrade-all reads the index URL and the digest (B-2)"
clay remove clay-m4-tool >/dev/null 2>&1
clay install "$fix/clay-m4-tool-1.0-x86_64.clay" >/dev/null 2>&1   # installed at 1.0, index says 1.1
clay upgrade-all; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)" = "1.1" ] \
   && grep -q 'Upgraded 1 package(s)' <<< "$OUT"; then
    ok "upgrade-all upgrades to the indexed version" "1.0 -> 1.1: $(grep -m1 'Upgrade available' <<< "$OUT")"
else bad "upgrade-all upgrades to the indexed version" "rc=$RC, version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)"; fi
clay upgrade-all; dump <<< "$OUT"
if [ $RC -eq 0 ] && grep -q 'All packages up to date' <<< "$OUT"; then
    ok "upgrade-all is idempotent" "second run finds nothing to do"
else bad "upgrade-all is idempotent" "rc=$RC"; fi

sec "12. a staged upgrade survives a failure with the old version intact (B-3)"
clay remove clay-m4-tool >/dev/null 2>&1
clay install "$fix/clay-m4-tool-1.0-x86_64.clay" >/dev/null 2>&1
[ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)" = "1.0" ] \
    || fatal "cannot set up the staged-failure case"
before_hash=$(tree_hash "$root/usr/share/clay-m4tool")
before_ver=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")
# The directory the new version adds files to is made read-only. Overwriting a file that is
# already there only needs write permission on the FILE, so the read-only directory has to be
# the one the new FILES land in -- otherwise the upgrade sails through.
chmod 0555 "$root/usr/share/clay-m4tool/data"
clay upgrade "$fix/clay-m4-tool-1.1-x86_64.clay"; dump <<< "$OUT"
chmod 0755 "$root/usr/share/clay-m4tool/data"
if [ $RC -ne 0 ]; then ok "an upgrade that cannot write the destination fails" "rc=$RC, $(printf '%s' "$OUT" | tail -1)"
else bad "an upgrade that cannot write the destination fails" "rc=0 -- it claimed success"; fi
if [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)" = "$before_ver" ]; then
    ok "the failed upgrade left the old version installed" "still $before_ver"
else bad "the failed upgrade left the old version installed" "version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)"; fi
if [ "$before_hash" = "$(tree_hash "$root/usr/share/clay-m4tool")" ]; then
    ok "the failed upgrade left the tree byte-identical" "subtree digest ${before_hash:0:16} unchanged"
else bad "the failed upgrade left the tree byte-identical" "the tree changed"; fi
if [ -d "$root/var/lib/clay/installed/clay-m4-tool" ] \
   && grep -q '^name: clay-m4-tool$' "$root/var/lib/clay/installed/clay-m4-tool/manifest"; then
    ok "the state directory survived the failure intact" "manifest still names clay-m4-tool"
else bad "the state directory survived the failure intact" "state directory damaged"; fi

sec "13. a failure in the middle of the swap rolls back (B-3)"
# A regular file where the new version needs a directory: the swap writes some files and then
# fails on a path it cannot create, so the rollback has real work to do.
printf 'not a directory\n' > "$root/usr/share/clay-m4tool/data/zz-nested"
before_hash=$(tree_hash "$root/usr/share/clay-m4tool")
clay upgrade "$fix/clay-m4-tool-1.1-x86_64.clay"; dump <<< "$OUT"
if [ $RC -ne 0 ]; then ok "a mid-swap failure is reported, not ignored" "rc=$RC, $(printf '%s' "$OUT" | tail -1)"
else bad "a mid-swap failure is reported, not ignored" "rc=0"; fi
if [ "$before_hash" = "$(tree_hash "$root/usr/share/clay-m4tool")" ]; then
    ok "the mid-swap failure was rolled back completely" "subtree digest ${before_hash:0:16} unchanged"
else bad "the mid-swap failure was rolled back completely" "the tree differs: $(find "$root/usr/share/clay-m4tool" -mindepth 1 | tr '\n' ' ')"; fi
rm -f "$root/usr/share/clay-m4tool/data/zz-nested"
if [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)" = "1.0" ]; then
    ok "the mid-swap failure left the old version installed" "still 1.0"
else bad "the mid-swap failure left the old version installed" "version moved"; fi

# ================================================================= 14. rollback
sec "14. rollback parses the package name correctly (M-3)"
clay install-remote clay-m4-libs >/dev/null 2>&1
txn=$(grep '|install|' "$root/var/lib/clay/history.log" 2>/dev/null | grep 'clay-m4-libs' | tail -1 | cut -d'|' -f1)
if [ -n "$txn" ]; then ok "the install transaction was found" "txn=$txn, details=$(grep "^$txn|" "$root/var/lib/clay/history.log" | cut -d'|' -f4-)"
else bad "the install transaction was found" "no install transaction for clay-m4-libs in the history"; fi
clay rollback "$txn"; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ ! -d "$root/var/lib/clay/installed/clay-m4-libs" ] \
   && [ ! -e "$root/usr/share/clay-m4tool/data/libs.txt" ]; then
    ok "rollback removed the hyphenated package itself" "clay-m4-libs, not 'clay' from cut -d'-' -f1"
else bad "rollback removed the hyphenated package itself" "rc=$RC: $(printf '%s' "$OUT" | tail -1)"; fi

# ================================================================= 15. downgrade
sec "15. downgrades are refused without an explicit flag (H-3)"
# Put clay-m4-tool at 1.1 so that the indexed 0.9 is genuinely OLDER than what is installed.
clay upgrade "$fix/clay-m4-tool-1.1-x86_64.clay" >/dev/null 2>&1
cur=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version" 2>/dev/null)
[ "$cur" = "1.1" ] || fatal "cannot set up the downgrade case (installed version is '$cur')"
printf 'old|http://127.0.0.1:%s|1\n' "$OLD_PORT" > "$root/etc/clay/repos.conf"
clay sync >/dev/null 2>&1
if grep -q '^clay-m4-tool|0.9|' "$root/var/lib/clay/index/old.idx"; then
    ok "the downgrade repository is indexed" \
       "index offers 0.9, installed $(cat "$root/var/lib/clay/installed/clay-m4-tool/version")"
else bad "the downgrade repository is indexed" "old.idx missing the 0.9 row"; fi
clay upgrade-all; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")" = "1.1" ] \
   && grep -q 'older than the installed' <<< "$OUT"; then
    ok "upgrade-all refuses to downgrade" "$(printf '%s' "$OUT" | grep 'older than the installed' | head -1)"
else bad "upgrade-all refuses to downgrade" "rc=$RC, version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")"; fi
clay install-remote clay-m4-tool; dump <<< "$OUT"
if [ $RC -ne 0 ] && printf '%s' "$OUT" | grep -qi 'downgrade' \
   && [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")" = "1.1" ]; then
    ok "install-remote refuses a downgrade too" "$(printf '%s' "$OUT" | grep -i downgrade | head -1)"
else bad "install-remote refuses a downgrade too" "rc=$RC, version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")"; fi
clay upgrade "$fix/clay-m4-tool-0.9-x86_64.clay"; dump <<< "$OUT"
if [ $RC -ne 0 ] && [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")" = "1.1" ]; then
    ok "upgrade refuses a downgrade without the flag" \
       "rc=$RC, still 1.1: $(printf '%s' "$OUT" | grep -i 'older than' | head -1)"
else bad "upgrade refuses a downgrade without the flag" "rc=$RC, version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")"; fi
# The flag has to be real. A refusal that nothing can override is a bug, not a safety feature.
clay upgrade "$fix/clay-m4-tool-0.9-x86_64.clay" --allow-downgrade; dump <<< "$OUT"
if [ $RC -eq 0 ] && [ "$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")" = "0.9" ] \
   && [ -f "$root/usr/share/clay-m4tool/data/tool-0.9.txt" ]; then
    ok "--allow-downgrade does downgrade" "1.1 -> 0.9, tool-0.9.txt in place"
else bad "--allow-downgrade does downgrade" "rc=$RC, version=$(cat "$root/var/lib/clay/installed/clay-m4-tool/version")"; fi
printf 'real|http://127.0.0.1:%s|1\n' "$SRV_PORT" > "$root/etc/clay/repos.conf"
clay sync >/dev/null 2>&1

# ================================================================= 16. verify-installed
sec "16. verify-installed agrees with what was installed (M-3)"
clay verify-installed; dump <<< "$OUT"
if [ $RC -eq 0 ] && ! grep -q 'MODIFIED' <<< "$OUT"; then
    ok "verify-installed is clean on an untouched system" \
       "$(grep 'checked .* package' <<< "$OUT" | head -1)"
else bad "verify-installed is clean on an untouched system" "rc=$RC: $(grep -m1 MODIFIED <<< "$OUT")"; fi
if ! grep -q 'missing' <<< "$OUT"; then
    ok "verify-installed reports no missing files" "$(grep -m1 'checked .* package' <<< "$OUT")"
else bad "verify-installed reports no missing files" "$(grep -m1 missing <<< "$OUT")"; fi
printf 'tampered by the test\n' >> "$root/usr/share/clay-m4tool/tool.txt"
clay verify-installed; dump <<< "$OUT"
if [ $RC -ne 0 ] && grep -q 'MODIFIED .*clay-m4tool/tool.txt' <<< "$OUT"; then
    ok "verify-installed detects a modified file" "$(grep -m1 MODIFIED <<< "$OUT" | tr -s ' ')"
else bad "verify-installed detects a modified file" "rc=$RC"; fi

# ================================================================= 17. /tmp hygiene
sec "17. no predictable download path (H-3)"
left=$(ls -A "$root/tmp" 2>/dev/null | tr '\n' ' ')
if [ -z "$left" ]; then ok "the private staging directory is removed on exit" "/tmp in the root is empty"
else bad "the private staging directory is removed on exit" "left behind: $left"; fi
if [ ! -e "$root/tmp/clay-m4-tool-1.1-x86_64.clay" ] && [ ! -e "$root/tmp/clay-m4-libs-1.0-x86_64.clay" ]; then
    ok "no <name>-<ver>.clay was ever left in /tmp" ""
else bad "no <name>-<ver>.clay was ever left in /tmp" "found in the root's /tmp"; fi

# ================================================================= 18. the recorded file list
# Two defects that made `clay-pkg verify-installed` impossible to pass on a healthy system, and
# that no existing check could see: both need a package whose recorded file list has a shape the
# old reader silently mangled, and the suite had no such package.
#
# MEASURED on the live image before the fix: cmake reported 23 and setuptools 3 MISSING files
# that exist and are shipped by the package -- 26 paths containing a space -- and 9 packages
# reported 179 MODIFIED files that are owned by another installed package.
sec "18. paths with spaces, and paths two packages share (M6)"

m6mk() {   # <name> <path-with-or-without-spaces> <content>
    local n="$1" p="$2" c="$3"
    local stg="$fix/stage-$n"
    rm -rf "$stg"; mkdir -p "$stg/$(dirname "$p")"
    printf '%s\n' "$c" > "$stg/$p"
    chmod 644 "$stg/$p"
    bash "$project_root/scripts/mkpkg.sh" "$stg" "$n" 1.0 "" "$fix/$n-1.0-x86_64.clay" >/dev/null 2>&1 \
        || bad "fixture $n" "mkpkg.sh failed"
}
m6mk m6-spaces      "usr/share/m6 dir/a file with spaces.txt" "spaces"
m6mk m6-shared-win  "usr/share/m6-shared/data.txt"            "the winner"
m6mk m6-shared-lose "usr/share/m6-shared/data.txt"            "the loser"
for pf in m6-spaces m6-shared-win m6-shared-lose; do
    clay install "$fix/$pf-1.0-x86_64.clay" >/dev/null 2>&1
done
clay verify-installed; dump <<< "$OUT"

# 1. A recorded path containing spaces must be VERIFIED, not reported missing.
if grep -q "^OK: m6-spaces " <<< "$OUT" && ! grep -qE "^(WARN: m6-spaces| +MODIFIED m6-spaces)" <<< "$OUT"; then
    ok "a recorded path containing spaces is verified, not reported missing" \
       "$(grep -m1 '^OK: m6-spaces' <<< "$OUT")"
else
    bad "a recorded path containing spaces is verified, not reported missing" \
        "$(grep -m1 -E '^(WARN: m6-spaces| +MODIFIED m6-spaces)' <<< "$OUT" | tr -s ' ')"
fi

# 2. Two packages recording the same path: the loser's record is stale BY CONSTRUCTION, and
#    that is not damage. The winner verifies the bytes; the loser must not be failed for them.
if grep -q "^OK: m6-shared-win " <<< "$OUT" && ! grep -qE "^(WARN: m6-shared-lose| +MODIFIED m6-shared-lose)" <<< "$OUT"; then
    ok "a path two packages share is not reported as modified for the loser" \
       "m6-shared-win owns the bytes and verifies them"
else
    bad "a path two packages share is not reported as modified for the loser" \
        "$(grep -m1 'm6-shared-lose:' <<< "$OUT" | tr -s ' ')"
fi

# 3. THE CONTROL. A modified file that nobody else owns MUST still fail, spaces and all -- the
#    point of 18.1 and 18.2 is that they skip nothing, they only stop counting a package's own
#    stale bookkeeping as tampering. Without this the two checks above would pass just as well
#    against a checker that verified nothing.
printf 'tampered\n' >> "$root/usr/share/m6 dir/a file with spaces.txt"
clay verify-installed; dump <<< "$OUT"
if [ $RC -ne 0 ] && grep -q 'MODIFIED m6-spaces/usr/share/m6 dir/a file with spaces.txt' <<< "$OUT"; then
    ok "CONTROL: a modified file with a space in its name is still detected" \
       "$(grep -m1 'MODIFIED m6-spaces' <<< "$OUT" | tr -s ' ')"
else
    bad "CONTROL: a modified file with a space in its name is still detected" "rc=$RC"
fi
printf 'spaces\n' > "$root/usr/share/m6 dir/a file with spaces.txt"

# ================================================================= 19. what a package claims
# A package's manifest is signed at build time, so it is the only record of what the image
# contains -- and `verify-installed` compares the image against it. When a package records a
# file the image does not have, no file can ever satisfy the record, and the check reports it
# forever.
#
# MEASURED on the live image: busybox recorded `bin/halt`, `bin/poweroff`, `bin/reboot` and
# `bin/ip`. Three are regular files -- mkunion copies rootfs/usr/sbin/clay-halt over them --
# and `bin/ip` is ABSENT, because mkunion deletes it so iproute2's /usr/sbin/ip wins. Nothing
# was wrong with the image; the manifest was claiming paths the image deliberately does not
# ship. busybox's recipe drops those four applets, and this section is what keeps them dropped.
sec "19. busybox claims only the applets this image ships (M6)"
bb="$project_root/packages/busybox-1.38.0-x86_64.clay"
[ -f "$bb" ] || fatal "missing $bb"
bbrows=$(tar -xOf "$bb" .clay/manifest | awk '/^files:$/{f=1;next} f')
claimed=""
for a in halt poweroff reboot ip; do
    grep -q "^bin/$a " <<< "$bbrows" && claimed="$claimed bin/$a"
done
if [ -z "$claimed" ]; then
    ok "busybox claims no applet the image replaces or removes" \
       "bin/{halt,poweroff,reboot,ip}: not recorded; bin/sh, bin/route, bin/ls still are"
else
    bad "busybox claims no applet the image replaces or removes" "recorded: $claimed"
fi
absent=""
for a in sh route ls; do
    grep -q "^bin/$a " <<< "$bbrows" || absent="$absent bin/$a"
done
if [ -z "$absent" ]; then
    ok "CONTROL: the applet farm is intact otherwise" "bin/sh, bin/route (iproute2 ships none), bin/ls"
else
    bad "CONTROL: the applet farm is intact otherwise" "no longer recorded:$absent"
fi
# The replacement is real, not a deletion: the lifecycle names must be owned by something.
if [ -f "$project_root/rootfs/usr/sbin/clay-halt" ]; then
    ok "the three lifecycle names have an owner" \
       "rootfs/usr/sbin/clay-halt, copied to /bin/{halt,poweroff,reboot} by mkunion"
else
    bad "the three lifecycle names have an owner" "rootfs/usr/sbin/clay-halt is missing"
fi

# The same rule for the one file in the image that is generated rather than shipped.
# MEASURED: glibc's manifest recorded etc/ld.so.cache with hash 44b16e7d..., and the image's
# cache -- regenerated by mkunion with `ldconfig -r "$stage"` over the merged library set --
# is a different file. A recorded hash that cannot match is a permanent false alarm.
gl="$project_root/packages/glibc-2.44-x86_64.clay"
if [ -f "$gl" ]; then
    glrows=$(tar -xOf "$gl" .clay/manifest | awk '/^files:$/{f=1;next} f')
    if ! grep -q '^etc/ld\.so\.cache ' <<< "$glrows"; then
        ok "glibc claims no etc/ld.so.cache" "the image's cache is generated by mkunion, not shipped"
    else
        bad "glibc claims no etc/ld.so.cache" "recorded: $(grep -m1 '^etc/ld\.so\.cache ' <<< "$glrows")"
    fi
    # CONTROL: dropping it from the package must not have dropped it from the image. mkunion
    # regenerates the cache with ldconfig over the staged tree and then gates on it; if that
    # regeneration or that gate were ever removed, this check would be the only thing left
    # saying the image still has to ship one.
    if grep -q 'ldconfig -r' "$project_root/scripts/mkunion.sh" \
       && grep -q 'ld\.so\.cache' "$project_root/scripts/mkunion.sh"; then
        ok "CONTROL: the image's cache is still generated and gated" \
           "mkunion.sh: ldconfig -r \"\$stage\", then a gate on the result"
    else
        bad "CONTROL: the image's cache is still generated and gated" \
            "mkunion.sh no longer regenerates/gates etc/ld.so.cache"
    fi
else
    bad "glibc's package is present to check" "missing $gl"
fi

# ================================================================= 20. declared configuration
# A package's hash for a configuration file describes upstream's default, not this system's
# file: the site's rootfs/ policy overlays it at image build time and an administrator edits it
# per machine. The manifest now has a `config:` section for exactly those paths, and
# verify-installed reports a change there instead of failing on it.
#
# MEASURED on the live image before this: shadow/etc/login.defs and sway/etc/sway/config were
# reported MODIFIED, and both are deliberate overlays (mkunion copies rootfs/etc/login.defs over
# shadow's copy). Failing on them means verify-installed can never return 0 on a healthy CLAY,
# which is what blocked the M6 daily loop.
sec "20. declared configuration: reported, not failed (M6)"
m6mkcfg() {  # <name> <config-path> <payload-path> <content>
    local n="$1" cfg="$2" p="$3" c="$4"
    local stg="$fix/stage-$n"
    rm -rf "$stg"; mkdir -p "$stg/$(dirname "$p")" "$stg/$(dirname "$cfg")"
    printf '%s\n' "$c" > "$stg/$p"
    printf '%s\n' "$c" > "$stg/$cfg"
    chmod 644 "$stg/$p" "$stg/$cfg"
    bash "$project_root/scripts/mkpkg.sh" "$stg" "$n" 1.0 "" "$fix/$n-1.0-x86_64.clay" "$cfg" \
        > "$fix/$n.mkpkg.log" 2>&1 || bad "fixture $n" "mkpkg.sh failed: $(tail -1 "$fix/$n.mkpkg.log")"
}
m6mkcfg m6-conf "etc/m6test/site.conf" "usr/share/m6test/payload.txt" "as shipped"
clay install "$fix/m6-conf-1.0-x86_64.clay" >/dev/null 2>&1
clay verify-installed; dump <<< "$OUT"
# SCOPE. The verdict asserted here is about m6-conf, not about the whole root. Section 16
# deliberately appended a line to clay-m4-tool's payload and never took it back, so the root
# already carries one damaged package before this section starts and `verify-installed` exits
# 1 for that reason alone. Asserting rc=0 here would be asserting about a package this section
# does not own, and "fixing" it by restoring clay-m4-tool's file would silently unmake
# section 16's tamper for any later section. So the check is: m6-conf is OK, m6-conf has no
# WARN line, and -- printed in the message when it fails -- who else does have problems.
m6conf_problems() { grep -c '^WARN: m6-conf' <<< "$OUT"; }
if grep -q "^OK: m6-conf " <<< "$OUT" && [ "$(m6conf_problems)" = "0" ]; then
    ok "an unmodified declared config file verifies like any other" \
       "$(grep -m1 '^OK: m6-conf' <<< "$OUT")"
else
    bad "an unmodified declared config file verifies like any other" \
       "$(grep -m1 -E '^(OK|WARN): m6-conf' <<< "$OUT"); others: $(grep -c '^WARN: ' <<< "$OUT") package(s) damaged by earlier sections"
fi

# 1. The change itself: reported as CONFIG CHANGED, m6-conf intact, not counted as damage.
printf 'edited by the administrator\n' > "$root/etc/m6test/site.conf"
clay verify-installed; dump <<< "$OUT"
if grep -q 'CONFIG CHANGED m6-conf/etc/m6test/site.conf' <<< "$OUT" \
   && grep -q '^OK: m6-conf ' <<< "$OUT" \
   && ! grep -q 'MODIFIED m6-conf' <<< "$OUT" \
   && [ "$(m6conf_problems)" = "0" ]; then
    ok "a changed declared config file is reported, not failed" \
       "$(grep -m1 'CONFIG CHANGED' <<< "$OUT" | tr -s ' ')"
else
    bad "a changed declared config file is reported, not failed" \
       "rc=$RC: $(grep -m1 -E 'CONFIG CHANGED|MODIFIED m6-conf|WARN: m6-conf|^OK: m6-conf' <<< "$OUT" | tr -s ' ')"
fi

# 2. THE CONTROL. The declaration exempts ONE path. Everything else in the same package is
#    still compared, so the check above would pass just as well against a checker that
#    verified nothing at all after the config path.
printf 'tampered\n' >> "$root/usr/share/m6test/payload.txt"
clay verify-installed; dump <<< "$OUT"
if [ $RC -ne 0 ] && grep -q 'MODIFIED m6-conf/usr/share/m6test/payload.txt' <<< "$OUT"; then
    ok "CONTROL: a changed NON-config file in the same package still fails" \
       "$(grep -m1 'MODIFIED m6-conf' <<< "$OUT" | tr -s ' ')"
else
    bad "CONTROL: a changed NON-config file in the same package still fails" "rc=$RC"
fi
printf 'as shipped\n' > "$root/usr/share/m6test/payload.txt"

# 3. A declared config file that is GONE is damage, not a preference: the declaration gives up
#    the comparison, not the requirement that the file exist.
mv "$root/etc/m6test/site.conf" "$fix/site.conf.kept"
clay verify-installed; dump <<< "$OUT"
if [ $RC -ne 0 ] && grep -q 'WARN: m6-conf: 0 modified, 1 missing' <<< "$OUT"; then
    ok "a MISSING declared config file still fails" "$(grep -m1 'WARN: m6-conf' <<< "$OUT")"
else
    bad "a MISSING declared config file still fails" "rc=$RC: $(grep -m1 'm6-conf' <<< "$OUT")"
fi
mv "$fix/site.conf.kept" "$root/etc/m6test/site.conf"

# 4. The declaration is checked at pack time, so it cannot become a way to exempt anything:
#    a path the package does not ship as a regular file is refused. The OLD mkpkg.sh had no
#    config argument and packed that package without complaint, which is why this is a check.
mkdir -p "$fix/stage-nope/etc"; printf 'x\n' > "$fix/stage-nope/etc/real.conf"
mkout=$(bash "$project_root/scripts/mkpkg.sh" "$fix/stage-nope" m6-nope 1.0 "" \
        "$fix/m6-nope.clay" "etc/absent.conf" 2>&1); rc_mk=$?
if [ "$rc_mk" -ne 0 ] && grep -q 'which it does not ship as a regular file' <<< "$mkout"; then
    ok "mkpkg.sh refuses a config path the package does not ship" \
       "$(grep -m1 'FAIL mkpkg' <<< "$mkout" | tr -s ' ')"
else
    bad "mkpkg.sh refuses a config path the package does not ship" "rc=$rc_mk"
fi

# 5. The section's PLACEMENT is what keeps every existing manifest reader working: a consumer
#    that takes "everything from `files:` to the end" must still get file rows and nothing else.
secrows=$(tar -xOf "$fix/m6-conf-1.0-x86_64.clay" .clay/manifest | awk '/^files:$/{f=1;next} f')
if ! grep -q 'config' <<< "$secrows" && grep -q '^usr/share/m6test/payload.txt ' <<< "$secrows"; then
    ok "the config: section sits BEFORE files:, so manifest readers are unchanged" \
       "$(grep -c . <<< "$secrows") file rows, no config line among them"
else
    bad "the config: section sits BEFORE files:, so manifest readers are unchanged" \
        "$(head -2 <<< "$secrows")"
fi

# ---------------------------------------------------------------- verdict
say ""
say "$pass passed, $fail failed"
if [ "$fail" -eq 0 ]; then
    say "CLAY-PKG GATE VERIFIED"
    exit 0
fi
say "CLAY-PKG GATE FAILED"
exit 1
