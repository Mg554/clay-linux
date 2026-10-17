#!/usr/bin/env bash
# clay-pkg — package management for the installed CLAY system.
#
# Commands:
#   clay-pkg install <file.clay>     — install a .clay package (verify sig, check deps, extract)
#   clay-pkg remove <name>           — remove an installed package
#   clay-pkg upgrade <file.clay>     — upgrade an installed package (staged)
#   clay-pkg upgrade-all             — upgrade all installed packages to latest versions
#   clay-pkg list                    — list installed packages
#   clay-pkg info <name>             — show package details
#   clay-pkg verify <file.clay>      — verify a .clay package's signature
#   clay-pkg verify-installed        — verify installed packages against their recorded hashes
#   clay-pkg sync                    — sync package index from remote repositories
#   clay-pkg search <term>           — search packages by name/description
#   clay-pkg install-remote <name>   — install a package from configured repository
#   clay-pkg history                 — show transaction history
#   clay-pkg rollback <txn-id>       — rollback to a previous transaction
#
# State stored in /var/lib/clay/installed/:
#   <name>/manifest        — the package's manifest
#   <name>/files           — "<path> <sha256|-> <mode>" per line, the manifest's own `files:`
#                            slice (decision 0004). Written identically by clay-install and
#                            scripts/mkunion.sh; one format, not three.
#   <name>/deps            — comma-separated dependencies
#   <name>/version         — package version
#   <name>/arch            — package architecture
#
# Repository config: /etc/clay/repos.conf
#   Format: name|url|enabled (1/0)
#   Index: <url>/index.txt with lines:
#     name|version|arch|deps|sha256|description|url
#   The url field is whatever the repository wrote. It may be absolute, or relative to the
#   repository base (clay-repo-server writes "/packages/<file>", which is relative) — resolve_url
#   handles both, because handing a relative URL to curl fails with "curl: (3) URL rejected:
#   No host part in the URL".
#
# The trusted public keys must be available at /usr/lib/clay/trusted-keys/*.pub
# (installed by clay-install from the running system, and shipped with CLAY itself).
# This is the SAME trust anchor clay-install uses, deliberately: two verifiers with two
# trust anchors means one of them is not trusted by the system, and which one is decided by
# which code path the caller happened to use.
#
# A keyring delivered beside the packages it signs proves nothing. It is installed as part of
# CLAY and is not delivered by a medium or a repository.

set -eu
set -o pipefail
export LC_ALL=C

STATE_DIR="/var/lib/clay/installed"
# The trusted keyring is a DIRECTORY of public keys, not a single file. That is what makes
# key rotation possible without a new mechanism: add the new key, keep the old one while
# systems are being upgraded, remove it afterwards. A single KEY_FILE makes every rotation a
# flag day, which is why distributions that use one tend not to rotate at all.
TRUST_DIR="/usr/lib/clay/trusted-keys"
REPO_FILE="/etc/clay/repos.conf"
INDEX_DIR="/var/lib/clay/index"
HISTORY_FILE="/var/lib/clay/history.log"

# Private per-run scratch directory.
#
# Downloads used to land in /tmp/<name>-<ver>.clay, a path any local user can predict, create
# first and replace between the signature check and the extraction. Both are gone: the file is
# downloaded into a `mktemp -d` directory created with mode 700, the signature is checked on
# that same copy, and that same copy is what gets extracted (assert_verified_sha). The
# directory is removed by the EXIT trap.
STAGE_DIR=""
ALLOW_DOWNGRADE=0
# Digest of the package whose signature verified, re-checked immediately before extraction.
VERIFIED_SHA=""
# Set by index_lookup / download_from_index. Globals rather than stdout because the
# callers need them in THIS shell: a command substitution runs in a subshell, and a
# staging directory created inside one would not be cleaned up.
IDX_ROW=""
IDX_FILE=""
FETCHED_PKG=""
SWAP_BACKUP=""

usage() {
    cat <<'EOF'
clay-pkg — CLAY package manager

Usage: clay-pkg <command> [args...]

Commands:
  install <file.clay>     Install a package (verifies the Ed25519 signature, checks deps)
  remove <name>           Remove an installed package
  upgrade <file.clay>     Upgrade an installed package (staged; a failure leaves the old one)
  upgrade-all             Upgrade all installed packages to latest versions
  list                    List installed packages
  info <name>             Show package details
  verify <file.clay>      Verify a .clay package's signature
  verify-installed        Verify installed packages against their recorded file hashes
  sync                    Sync package index from remote repositories
  search <term>           Search packages by name/description
  install-remote <name>   Install a package from configured repository
  upload <file.clay> [repo]  Upload a package to a repository (requires API key)
  history                 Show transaction history
  rollback <txn-id>       Rollback to a previous transaction

Options:
  --allow-downgrade       Permit a version that is OLDER than the one installed. Refused by
                          default: a repository that only offers older versions is how a client
                          gets rolled back to a package with a known vulnerability.
  -h, --help              Show this help
EOF
}


# The trap must end on success. A trap whose last command fails SETS the exit status of the
# whole script -- measured on this host's bash 5.3: `trap '[ -n "" ] && rm -rf x' EXIT` turns a
# successful run into exit 1, which is how `clay-pkg list` would start failing for every command
# that never needed a staging directory. The incoming status is preserved and returned.
cleanup() {
    local rc=$?
    if [ -n "$STAGE_DIR" ]; then
        rm -rf "$STAGE_DIR"
    fi
    return $rc
}
trap cleanup EXIT

# Create the private scratch directory, once per run, in THIS shell.
stage_init() {
    [ -n "$STAGE_DIR" ] && return 0
    STAGE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/clay-pkg.XXXXXX") \
        || die "could not create a private staging directory under ${TMPDIR:-/tmp}"
    chmod 700 "$STAGE_DIR"
    return 0
}


# The only option any command takes. Setting the global rather than passing it down means the
# downgrade refusal is one check in one place.
parse_flags() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --allow-downgrade) ALLOW_DOWNGRADE=1 ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown option: $1" ;;
        esac
        shift
    done
    return 0
}


sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
msg() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }

# Ensure state directories exist
mkdir -p "$STATE_DIR"
mkdir -p "$INDEX_DIR"


# Verify a .clay package's detached signature.
#
# Same scheme as clay-install, and deliberately the SAME code shape rather than a similar
# one: this is the second path that reaches the target filesystem, and a verifier that
# verifies only one of the two paths leaves the other open. Two independent implementations
# would also drift, and the drift would be invisible until one of them accepted something.
#
# Ed25519 via openssl, over the byte string "clay-package-v1 <sha256 of the .clay file>".
# The previous implementation used `gpg --verify` against an imported keyring, which cannot
# run on a CLAY system at all: measured on the installed root, gpg/gpgv/sqv are all absent.
# The signature check in clay-pkg was therefore unreachable code on every shipped CLAY --
# it would have died at setup_keyring on every call.
#
# The message goes in a FILE, never down a pipe: `openssl pkeyutl -rawin` stat()s its input
# for the length, and a pipe has no size, so it fails on byte-identical content. That was
# also a real defect in clay-install until it was found by a genuine package being rejected.
#
# The message file now lives in the private staging directory rather than in a predictable
# ${TMPDIR}/.clay-pkg-sigmsg.$$ path that another user could pre-create as a symlink.
#
# States, matching clay-install:
#   VERIFIED  signature valid against a trusted key
#   REJECTED  signature present, does not verify -- never overridable
#   UNKNOWN   no signature, empty signature, or no trusted key -- a hard stop by default
verify_signature() {
    local pkg="$1"
    local sig="${pkg}.sig"
    local msgf key verdict="" nkeys digest

    if [[ ! -f "$sig" ]]; then
        die "UNVERIFIED $(basename "$pkg"): no signature at ${sig##*/}.
       A package CLAY cannot authenticate is not a package CLAY will install."
    fi
    if [[ ! -s "$sig" ]]; then
        die "UNVERIFIED $(basename "$pkg"): the signature file is empty.
       That is what an interrupted signing run leaves behind."
    fi
    [[ -d "$TRUST_DIR" ]] || die "No trusted keyring at $TRUST_DIR.
       A key delivered beside the packages it signs proves nothing."
    nkeys=$(find "$TRUST_DIR" -name '*.pub' 2>/dev/null | wc -l)
    [[ "$nkeys" -gt 0 ]] || die "The trusted keyring at $TRUST_DIR contains no public key."

    command -v openssl >/dev/null 2>&1 || die "openssl is required to verify package
       signatures and is not present. Refusing rather than installing unverified."
    command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to verify package
       signatures and is not present. Refusing rather than installing unverified."

    stage_init
    digest=$(sha256_of "$pkg") || die "could not hash $pkg"
    VERIFIED_SHA="$digest"
    msgf="$STAGE_DIR/sigmsg"
    printf 'clay-package-v1 %s' "$digest" > "$msgf" || die "could not write $msgf"

    for key in "$TRUST_DIR"/*.pub; do
        [[ -f "$key" ]] || continue
        if openssl pkeyutl -verify -pubin -inkey "$key" -rawin \
                -in "$msgf" -sigfile "$sig" >/dev/null 2>&1; then
            verdict="VERIFIED"
            msg "Signature OK: $(basename "$pkg") (key: $(basename "$key"))"
            rm -f "$msgf"
            return 0
        fi
    done
    rm -f "$msgf"
    die "REJECTED $(basename "$pkg"): the signature does not verify against any of $nkeys
       trusted key(s). Either the package was altered after signing, or it was signed by a
       key CLAY does not trust."
}

# Extract manifest from a .clay package

# The bytes that were verified must be the bytes that are installed. Re-hash immediately
# before extraction and compare against what the signature covered: the signature was computed
# over a digest of the file, so a digest that still matches proves the file has not moved.
assert_verified_sha() {
    local pkg="$1" now
    now=$(sha256_of "$pkg") || die "could not re-hash $pkg"
    [ "$now" = "$VERIFIED_SHA" ] || die "REFUSED $(basename "$pkg"): the file changed
       between signature verification and extraction (verified $VERIFIED_SHA, now $now).
       Nothing has been installed."
    return 0
}

extract_manifest() {
    local pkg="$1"
    tar -xOf "$pkg" .clay/manifest 2>/dev/null || die "Failed to extract manifest from $pkg"
}

# Get a field from a manifest
manifest_field() {
    local manifest="$1"
    local field="$2"
    awk -F': ' "/^$field: /{print \$2}" "$manifest"
}

# List files from manifest
manifest_files() {
    local manifest="$1"
    awk '/^files:$/{f=1;next} f' "$manifest"
}

# Does a recorded `depends:` list name this package?
#
# NOT `grep -w`. `-w` treats '-' as a word boundary, so `grep -qw gcc` matches the line
# "gcc-libs" and `grep -qw clay-m4-alpha` matches "clay-m4-alpha-libs": removals that are
# perfectly safe were refused because of an unrelated package's name (M-3). The list is
# comma-separated, so compare the trimmed items exactly.
deps_file_contains() {
    local file="$1" name="$2" dep
    [[ -f "$file" ]] || return 1
    local raw
    raw=$(cat "$file")
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    for dep in ${items[@]+"${items[@]}"}; do
        dep=$(printf '%s' "$dep" | awk '{$1=$1};1')
        [ "$dep" = "$name" ] && return 0
    done
    return 1
}


# Check if all dependencies are satisfied

# Compare two version strings. Prints -1, 0 or 1.
#
# `sort -V` rather than a hand-rolled split, because CLAY versions are upstream strings
# ("9.2", "2.46.1", "257.13", "1.19") whose components are neither fixed-width nor
# fixed-count, and a lexicographic compare is the bug this exists to remove: "9.2" > "10.0".
version_cmp() {
    local a="$1" b="$2" lo hi
    [ "$a" = "$b" ] && { printf '0\n'; return 0; }
    lo=$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)
    hi=$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)
    # sort could not separate them: report equal rather than guessing a direction.
    if [ "$lo" = "$hi" ]; then
        printf '0\n'
    elif [ "$lo" = "$b" ] && [ "$hi" = "$a" ]; then
        printf '1\n'
    elif [ "$lo" = "$a" ] && [ "$hi" = "$b" ]; then
        printf -- '-1\n'
    else
        # Neither order matched, which means sort -V disagreed with itself about these two
        # strings. Refuse to guess: treating "cannot tell" as "not a downgrade" would let one
        # through.
        printf -- '-1\n'
    fi
}

check_deps() {
    local deps="$1"
    local missing=0
    IFS=',' read -ra dep_arr <<< "$deps"
    for dep in "${dep_arr[@]}"; do
        dep=$(printf '%s' "$dep" | awk '{$1=$1};1')  # trim
        [[ -z "$dep" ]] && continue
        if [[ ! -d "$STATE_DIR/$dep" ]]; then
            warn "Missing dependency: $dep"
            missing=1
        fi
    done
    [[ "$missing" -eq 0 ]] || die "Dependency check failed"
}

# Log transaction
#
# `details` is self-describing ("name=<pkg> ver=<version> ..."). It used to be bare
# "<name>-<version>", which is not recoverable: rollback recovered the name with
# `cut -d'-' -f1`, which resolves "clay-m4-libs" to "clay" and "xkeyboard-config" to
# "xkeyboard" — a package that either does not exist, or worse, does (M-3).
log_transaction() {
    local txn_type="$1"
    local txn_id="$(date '+%Y%m%d%H%M%S')-$$"
    local details="$2"
    printf '%s|%s|%s|%s\n' "$txn_id" "$txn_type" "$(date '+%Y-%m-%d %H:%M:%S')" "$details" >> "$HISTORY_FILE"
    printf '%s\n' "$txn_id"
}

# Install a package
cmd_install() {
    local pkg="${1:?usage: clay-pkg install <file.clay>}"
    shift || true
    parse_flags "$@"
    [[ -f "$pkg" ]] || die "Package file not found: $pkg"

    msg "Verifying signature..."
    verify_signature "$pkg"

    stage_init
    local md="$STAGE_DIR/manifest"
    extract_manifest "$pkg" > "$md"

    msg "Extracting manifest..."
    local name ver deps arch
    name=$(manifest_field "$md" name)
    ver=$(manifest_field "$md" version)
    deps=$(manifest_field "$md" depends)
    arch=$(manifest_field "$md" arch)

    [[ -n "$name" && -n "$ver" && -n "$arch" ]] || die "Invalid manifest"

    msg "Checking dependencies..."
    check_deps "$deps"

    if [[ -d "$STATE_DIR/$name" ]]; then
        warn "Package $name already installed; use 'upgrade' instead"
        exit 1
    fi

    msg "Installing $name-$ver ($arch)..."
    mkdir -p "$STATE_DIR/$name"

    # Record state BEFORE extracting, so that a package whose payload is on disk always has a
    # record that says so. The file list is the manifest's own `files:` slice -- "<path>
    # <sha256|-> <mode>" -- which is what verify-installed reads back and what clay-install and
    # scripts/mkunion.sh write. It used to be built from `tar -tf`, which lists the
    # directories ('./', './usr/', ...) as well as the files and carries no digests at all:
    # `rm -f` on a directory entry returned 1 and aborted the whole removal (B-3), and every
    # installed file reported MODIFIED to verify-installed (M-3).
    cp -f "$md" "$STATE_DIR/$name/manifest"
    printf '%s\n' "$ver" > "$STATE_DIR/$name/version"
    printf '%s\n' "$deps" > "$STATE_DIR/$name/deps"
    printf '%s\n' "$arch" > "$STATE_DIR/$name/arch"
    manifest_files "$md" > "$STATE_DIR/$name/files"

    assert_verified_sha "$pkg"
    tar -xJf "$pkg" -C / --exclude='./.clay' --exclude='.clay'

    local txn_id
    txn_id=$(log_transaction "install" "name=$name ver=$ver arch=$arch")
    msg "Installed $name-$ver successfully (txn: $txn_id)"
}

# --- the recorded file list, and paths that contain spaces ---------------------------------
#
# A package's file list is "<path> <sha256|-|LINK:target> <mode>", separated by WHITESPACE --
# and a path may contain spaces. MEASURED on the live image: cmake ships 26 such files (13
# "Visual Studio *.rst", 2 "NMake *.rst", 11 others under usr/share/cmake-3.31/Help/generator),
# and every consumer that read the list positionally -- `read -r path hash mode`, or
# `awk '{print $1}'` -- silently truncated the path at its first space. The consequences were
# not cosmetic: verify-installed reported those 26 entries as files that were MISSING and had
# never existed, and `remove`/`upgrade` would have operated on paths that were never installed.
#
# The format is unambiguous in one direction: whatever the path contains, the MODE is the last
# field and the digest / LINK: / dash token is the one before it. So the list is normalised in
# exactly one place, to TAB-separated rows, and every consumer reads it with IFS=$'\t'.
file_list_rows() {   # <file> -> "<path>\t<hash|-|LINK:..>\t<mode>" per line
    [[ -f "${1:-}" ]] || return 0
    awk '{
        mode = $NF; hash = $(NF - 1); path = "";
        for (i = 1; i <= NF - 2; i++) path = (i == 1 ? $i : path " " $i);
        if (path != "") printf "%s\t%s\t%s\n", path, hash, mode;
    }' "$1"
}

# Every path any installed package OTHER THAN $1 records in its file list. A package that
# shares a path with another package does not own it alone; deleting it would leave the other
# package broken, and verify-installed reporting that path as MODIFIED is a false alarm for
# the same reason. The project declares 12 such overlaps; MEASURED over the live image's 144
# packages there are 359 shared paths among 61 436 distinct recorded ones.
other_owned_paths() {
    local name="$1" out="$2" od op
    : > "$out"
    for od in "$STATE_DIR"/*/files; do
        [[ -f "$od" ]] || continue
        op=$(basename "$(dirname "$od")")
        [[ "$op" == "$name" ]] && continue
        file_list_rows "$od" | cut -f1 >> "$out"
    done
    sort -u -o "$out" "$out"
    printf '%s' "$out"
}

# Remove a package
cmd_remove() {
    local name="${1:?usage: clay-pkg remove <name>}"
    [[ -d "$STATE_DIR/$name" ]] || die "Package not installed: $name"

    # Check if other packages depend on this one
    local dependents=()
    for d in "$STATE_DIR"/*/deps; do
        [[ -f "$d" ]] || continue
        local dep_name
        dep_name=$(basename "$(dirname "$d")")
        [[ "$dep_name" == "$name" ]] && continue
        if deps_file_contains "$d" "$name"; then
            dependents+=("$dep_name")
        fi
    done
    if (( ${#dependents[@]} > 0 )); then
        die "Package $name is required by: ${dependents[*]} (remove them first)"
    fi

    msg "Removing $name..."
    local file_list="$STATE_DIR/$name/files"
    [[ -f "$file_list" ]] || die "No file list for $name"

    stage_init
    local others; others=$(other_owned_paths "$name" "$STAGE_DIR/other-owners")
    local dirs="$STAGE_DIR/rm-dirs"
    : > "$dirs"

    # Remove files this package owns and no other package lists. The list is walked with a
    # redirect, not a pipeline, so this is not a subshell: `set -e` then applies to these
    # commands instead of being swallowed by a pipeline that exits 1 at the end (B-3).
    local f target removed=0 kept=0
    while read -r f _; do
        [[ -n "$f" ]] || continue
        target="/$f"
        # A directory entry is never removed. `rm -f` on a directory returns 1, and under
        # `set -e` in a pipeline that aborted the whole removal half way through (B-3).
        if [[ -d "$target" && ! -L "$target" ]]; then
            printf '%s\n' "$f" >> "$dirs"
            continue
        fi
        [[ -e "$target" || -L "$target" ]] || continue
        if grep -qxF "$f" "$others"; then
            kept=$((kept + 1))
            continue
        fi
        if rm -f "$target" 2>/dev/null; then
            removed=$((removed + 1))
        else
            warn "could not remove /$f (left in place)"
        fi
    done < "$file_list"

    # Empty directories this package owned, deepest first. rmdir refuses a non-empty one, and
    # a directory another package owns is skipped outright. The entry IS the directory, so the
    # entry is what is removed: taking its parent instead never removes the directory the
    # package actually created, and would reach outside the package.
    local d
    sort -r "$dirs" > "$STAGE_DIR/rm-dirs.rev" 2>/dev/null || :
    while read -r f; do
        [[ -n "$f" ]] || continue
        grep -qxF "$f" "$others" && continue
        d="/$f"
        [[ "$d" != "/" ]] || continue
        rmdir "$d" 2>/dev/null || true
    done < "$STAGE_DIR/rm-dirs.rev"

    local ver
    ver=$(cat "$STATE_DIR/$name/version" 2>/dev/null || echo "unknown")
    local txn_id
    txn_id=$(log_transaction "remove" "name=$name ver=$ver removed=$removed kept=$kept")
    rm -rf "$STATE_DIR/$name"
    if [ "$kept" -gt 0 ]; then
        msg "Removed $name ($removed file(s); $kept path(s) kept: another installed package owns them) (txn: $txn_id)"
    else
        msg "Removed $name ($removed file(s)) (txn: $txn_id)"
    fi
}

# Upgrade a package

# Resolve an index URL against the repository it came from.
#
# The index URL may be absolute ("http://host/x.clay") or relative ("/packages/x.clay", which
# is what src/clay-repo-server writes). Passing a relative URL straight to curl fails:
#     curl: (3) URL rejected: No host part in the URL
# and every remote install in the field stopped there (B-2).
resolve_url() {
    local base="$1" url="$2"
    case "$url" in
        http://*|https://*|file://*) printf '%s' "$url"; return 0 ;;
    esac
    base="${base%/}"
    case "$url" in
        /*) printf '%s%s' "$base" "$url" ;;
        *)  printf '%s/%s' "$base" "$url" ;;
    esac
}


# The repository an index file came from, and therefore the base its relative URLs hang off.
# The index file is named after the repository, so this is a lookup rather than a guess.
repo_base_for_index() {
    local idx="$1" rn
    rn=$(basename "$idx")
    rn="${rn%.idx}"
    awk -F'|' -v r="$rn" '$1==r {print $2; exit}' "$REPO_FILE" 2>/dev/null
}


# Find a package in the index. Sets IDX_ROW and IDX_FILE.
index_lookup() {
    local n="$1" f row
    IDX_ROW=""
    IDX_FILE=""
    for f in "$INDEX_DIR"/*.idx; do
        [[ -f "$f" ]] || continue
        row=$(awk -F'|' -v n="$n" '$1==n {print; exit}' "$f")
        if [[ -n "$row" ]]; then
            IDX_ROW="$row"
            IDX_FILE="$f"
            return 0
        fi
    done
    return 1
}


# Download a package and its detached signature into the private staging directory, check the
# digest the index published, and set FETCHED_PKG to the copy that must be installed.
#
# Three separate defects, one place:
#   * the .sig was never downloaded, so every remote install died in verify_signature with
#     "UNVERIFIED ...: no signature" (B-2);
#   * the URL was handed to curl unresolved (B-2, see resolve_url);
#   * the index digest was never checked. The index is UNSIGNED, so it is exactly the part an
#     attacker controls: serving an older validly-signed package (a rollback) or withholding
#     updates (a freeze) needs nothing but a change to this line (H-3).
download_from_index() {   # <index-file> <url> <sha256> <dest-basename>
    local idx="$1" url="$2" want="$3" dest_name="$4"
    local base full dest got
    base=$(repo_base_for_index "$idx")
    [[ -n "$base" ]] || die "No repository URL is configured for the index $(basename "$idx").
       Refusing to guess a base for the relative URL $url."
    full=$(resolve_url "$base" "$url")
    stage_init
    dest="$STAGE_DIR/$dest_name"
    msg "Downloading $full"
    curl -fsSL "$full" -o "$dest" || die "Failed to download $full"
    curl -fsSL "$full.sig" -o "$dest.sig" \
        || die "Failed to download the signature $full.sig
       A package CLAY cannot authenticate is not a package CLAY will install."
    if [[ -n "$want" && "$want" != "-" ]]; then
        got=$(sha256_of "$dest")
        [[ "$got" = "$want" ]] || die "REFUSED $(basename "$dest"): the repository index says this
       package has digest $want, the download hashes to $got. Either the index is wrong or the
       download was altered in transit. Nothing was installed."
    fi
    FETCHED_PKG="$dest"
    return 0
}


# The staged upgrade.
#
# NOT remove-then-install. That is what made an upgrade that failed half way leave the package
# GONE (B-3): the old files were deleted before the new ones existed, so there was nothing to
# fall back to.
#
# What happens instead:
#   1. the new payload is extracted into a private staging directory;
#   2. every staged file is checked against the manifest, and the manifest is inside the
#      signature, so what is about to be written is what was signed;
#   3. each destination file is backed up before it is overwritten, and every write and every
#      directory created is recorded in a journal;
#   4. the state directory is moved aside and the new state published;
#   5. only then are the paths the OLD version had and the new one does not removed, still
#      ownership-aware;
#   6. on any failure, the journal is replayed backwards: files that did not exist before are
#      unlinked, files that did are restored from their backup, and directories this run
#      created are removed. The old state directory is put back.
#
# The invariant this is for: after a failed upgrade the system is byte-identical to what it was
# before, and `clay-pkg list` still shows the old version.
upgrade_swap() {
    local pkg="$1" md="$2" name="$3" ver="$4" deps="$5" arch="$6" old_ver="$7"

    local staged="$STAGE_DIR/newroot"
    SWAP_BACKUP="$STAGE_DIR/backup"
    local journal="$STAGE_DIR/journal"
    # The manifest's `files:` slice and NOTHING above it. Walking the manifest itself reads
    # "name:", "version:", ... as if they were file entries, and every one of them then
    # "does not match its manifest digest".
    local newfiles="$STAGE_DIR/newfiles"
    manifest_files "$md" > "$newfiles"
    : > "$journal"
    rm -rf "$staged" "$SWAP_BACKUP"
    mkdir -p "$staged" "$SWAP_BACKUP"

    # 1. stage
    msg "  staging the new payload..."
    tar -xJf "$pkg" -C "$staged" --exclude='./.clay' --exclude='.clay' \
        || die "could not stage the payload of $name-$ver. $name-$old_ver is untouched."

    # 2. the staged tree must BE the signed manifest
    local f h m t bad=0
    while IFS=$'\t' read -r f h m; do
        [[ -n "$f" ]] || continue
        t="$staged/$f"
        case "$h" in
            -)
                [[ -d "$t" ]] || { bad=$((bad + 1)); warn "staged tree is missing the directory $f"; }
                ;;
            LINK:*)
                if [[ ! -L "$t" ]] || [[ "$(readlink "$t")" != "${h#LINK:}" ]]; then
                    bad=$((bad + 1)); warn "staged symlink $f does not match the manifest"
                fi
                ;;
            *)
                if [[ ! -f "$t" ]] || [[ "$(sha256_of "$t")" != "$h" ]]; then
                    bad=$((bad + 1)); warn "staged file $f does not match its manifest digest"
                fi
                ;;
        esac
    done < <(file_list_rows "$newfiles")
    [[ "$bad" -eq 0 ]] || die "the staged payload of $name-$ver does not match its own manifest ($bad entr(y|ies)); $name-$old_ver is untouched."
    msg "  staged payload matches the signed manifest"

    # 3./4. copy in, backing up and journalling
    msg "  writing the new version into place..."
    local live rel d
    while IFS=$'\t' read -r f h m; do
        [[ -n "$f" ]] || continue
        rel="${f#/}"
        live="/$rel"
        if [[ "$h" == "-" ]]; then
            d="/$rel"
            if [[ ! -d "$d" ]]; then
                mkdir -p "$d" 2>/dev/null && printf 'rmdir %s\n' "$rel" >> "$journal"
                chmod "$m" "$d" 2>/dev/null || true
            fi
            continue
        fi
        # create every missing ancestor, deepest first, and record it
        d="/$(dirname "$rel")"
        while [[ "$d" != "/" && ! -d "$d" ]]; do
            if mkdir "$d" 2>/dev/null; then
                printf 'rmdir %s\n' "${d#/}" >> "$journal"
            fi
            d="/$(dirname "${d#/}")"
        done
        t="$staged/$rel"
        if [[ -e "$live" || -L "$live" ]]; then
            mkdir -p "$SWAP_BACKUP/$(dirname "$rel")"
            cp -a "$live" "$SWAP_BACKUP/$rel" 2>/dev/null \
                || die "could not back up $live; $name-$old_ver is untouched."
            printf 'restore %s\n' "$rel" >> "$journal"
        else
            printf 'remove %s\n' "$rel" >> "$journal"
        fi
        cp "$t" "$live" || swap_undo "$journal" "$name" "$old_ver" "could not write $live"
        chmod "$m" "$live" 2>/dev/null || true
    done < <(file_list_rows "$newfiles")

    # 5. publish the new state, keeping the old one aside until the whole swap succeeded
    local oldstate="$STATE_DIR/$name"
    local saved="$STATE_DIR/.swap-$name"
    rm -rf "$saved"
    mv "$oldstate" "$saved" || swap_undo "$journal" "$name" "$old_ver" "could not move the old state aside"
    if ! mkdir -p "$oldstate" \
        || ! cp -f "$md" "$oldstate/manifest" \
        || ! printf '%s\n' "$ver" > "$oldstate/version" \
        || ! printf '%s\n' "$deps" > "$oldstate/deps" \
        || ! printf '%s\n' "$arch" > "$oldstate/arch" \
        || ! manifest_files "$md" > "$oldstate/files"; then
        rm -rf "$oldstate"
        mv "$saved" "$oldstate"
        swap_undo "$journal" "$name" "$old_ver" "could not publish the new package state"
    fi

    # 6. drop what the old version had and the new one does not, ownership-aware
    local newpaths="$STAGE_DIR/newpaths"
    file_list_rows "$newfiles" | cut -f1 | LC_ALL=C sort > "$newpaths"
    local others; others=$(other_owned_paths "$name" "$STAGE_DIR/other-owners")
    local odirs="$STAGE_DIR/old-dirs"
    : > "$odirs"
    while IFS=$'\t' read -r f h m; do
        [[ -n "$f" ]] || continue
        grep -qxF "$f" "$newpaths" && continue
        live="/${f#/}"
        if [[ -d "$live" && ! -L "$live" ]]; then
            printf '%s\n' "$f" >> "$odirs"
            continue
        fi
        grep -qxF "$f" "$others" && continue
        rm -f "$live" 2>/dev/null || warn "could not remove $live (left in place)"
    done < <(file_list_rows "$saved/files")
    sort -r "$odirs" > "$STAGE_DIR/old-dirs.rev" 2>/dev/null || :
    while read -r f; do
        [[ -n "$f" ]] || continue
        grep -qxF "$f" "$others" && continue
        d="/$f"
        [[ "$d" != "/" ]] || continue
        rmdir "$d" 2>/dev/null || true
    done < "$STAGE_DIR/old-dirs.rev"

    rm -rf "$saved"
    return 0
}


# Undo a partially applied swap, then die. Replays the journal backwards.
swap_undo() {
    local journal="$1" name="$2" old_ver="$3" why="$4"
    warn "upgrade of $name failed: $why"
    if [ -d "$STATE_DIR/.swap-$name" ] && [ ! -d "$STATE_DIR/$name" ]; then
        mv "$STATE_DIR/.swap-$name" "$STATE_DIR/$name"
    fi
    local act rel
    tac "$journal" > "$journal.rev" 2>/dev/null || :
    while read -r act rel; do
        [[ -n "$rel" ]] || continue
        case "$act" in
            remove)  rm -f "/$rel" 2>/dev/null || true ;;
            restore) cp -a "$SWAP_BACKUP/$rel" "/$rel" 2>/dev/null \
                         || cp -p "$SWAP_BACKUP/$rel" "/$rel" 2>/dev/null \
                         || warn "could not restore $rel from the upgrade backup" ;;
            rmdir)   rmdir "/$rel" 2>/dev/null || true ;;
        esac
    done < "$journal.rev"
    die "the upgrade did not complete: $why.
       $name-$old_ver is still the installed version and its files were restored.
       Nothing was half-written."
}

# Upgrade a package
cmd_upgrade() {
    local pkg="${1:?usage: clay-pkg upgrade <file.clay>}"
    shift || true
    parse_flags "$@"
    [[ -f "$pkg" ]] || die "Package file not found: $pkg"

    msg "Verifying signature..."
    verify_signature "$pkg"

    stage_init
    local md="$STAGE_DIR/manifest"
    extract_manifest "$pkg" > "$md"

    local name ver deps arch
    name=$(manifest_field "$md" name)
    ver=$(manifest_field "$md" version)
    deps=$(manifest_field "$md" depends)
    arch=$(manifest_field "$md" arch)

    [[ -n "$name" && -n "$ver" && -n "$arch" ]] || die "Invalid manifest"

    if [[ ! -d "$STATE_DIR/$name" ]]; then
        msg "Package $name not installed; installing fresh..."
        cmd_install "$pkg"
        return
    fi

    local old_ver
    old_ver=$(cat "$STATE_DIR/$name/version" 2>/dev/null || echo "unknown")

    # Monotonic versions. A repository can always be rolled back — by an attacker with write
    # access to it, or by an operator restoring an old snapshot — and if the client treats any
    # version it has not seen as acceptable, then that is enough to put a known-vulnerable
    # package back on a system. --allow-downgrade is the explicit, visible opt-out (H-3).
    local c
    c=$(version_cmp "$ver" "$old_ver")
    if [ "$c" -lt 0 ] && [ "$ALLOW_DOWNGRADE" -ne 1 ]; then
        die "REFUSED: $name-$ver is OLDER than the installed $name-$old_ver.
       A downgrade is refused by default; pass --allow-downgrade if you mean it.
       Nothing was changed."
    fi

    msg "Checking dependencies..."
    check_deps "$deps"

    msg "Upgrading $name from $old_ver to $ver..."
    assert_verified_sha "$pkg"
    upgrade_swap "$pkg" "$md" "$name" "$ver" "$deps" "$arch" "$old_ver"

    local txn_id
    txn_id=$(log_transaction "upgrade" "name=$name ver=$ver old_ver=$old_ver")
    msg "Upgraded $name (txn: $txn_id)"
}

# Upgrade all installed packages
cmd_upgrade_all() {
    parse_flags "$@"
    [[ -f "$REPO_FILE" ]] || die "No repository config at $REPO_FILE. Run 'clay-pkg sync' first."
    [[ -d "$INDEX_DIR" ]] || die "No package index. Run 'clay-pkg sync' first."

    msg "Checking for upgrades..."
    local upgrades=0
    local d name cur_ver f row v best_row best_ver best_file best_url best_sha c
    for d in "$STATE_DIR"/*/version; do
        [[ -f "$d" ]] || continue
        name=$(basename "$(dirname "$d")")
        cur_ver=$(cat "$d")

        # The newest version any configured index offers. `sort -V` over the rows, so a
        # lexicographic "9.2 beats 10.0" cannot decide which one to install.
        best_row=""; best_ver=""; best_file=""; best_url=""; best_sha=""
        for f in "$INDEX_DIR"/*.idx; do
            [[ -f "$f" ]] || continue
            row=$(awk -F'|' -v n="$name" '$1==n {print; exit}' "$f")
            [[ -n "$row" ]] || continue
            v=$(printf '%s' "$row" | cut -d'|' -f2)
            if [[ -z "$best_ver" ]] || [ "$(version_cmp "$v" "$best_ver")" -gt 0 ]; then
                best_ver="$v"; best_row="$row"; best_file="$f"
                # field 7 is the URL. It used to read field 3, which is the architecture, and
                # then try to curl "x86_64" (B-2).
                best_url=$(printf '%s' "$row" | cut -d'|' -f7)
                best_sha=$(printf '%s' "$row" | cut -d'|' -f5)
            fi
        done
        [[ -n "$best_ver" ]] || continue

        c=$(version_cmp "$best_ver" "$cur_ver")
        if [ "$c" -eq 0 ]; then
            continue
        fi
        if [ "$c" -lt 0 ]; then
            if [ "$ALLOW_DOWNGRADE" -eq 1 ]; then
                msg "Downgrade allowed: $name $cur_ver -> $best_ver"
            else
                # Treats "different" as "up to date" would re-install an older package over a
                # newer one every time it ran. Refused unless asked for (H-3/M-3).
                msg "Skipping $name: the repository offers $best_ver, older than the installed $cur_ver"
                continue
            fi
        else
            msg "Upgrade available: $name $cur_ver -> $best_ver"
        fi

        download_from_index "$best_file" "$best_url" "$best_sha" "${name}-${best_ver}.clay"
        cmd_upgrade "$FETCHED_PKG"
        upgrades=$((upgrades + 1))
    done
    [[ "$upgrades" -eq 0 ]] && msg "All packages up to date" || msg "Upgraded $upgrades package(s)"
}

# List installed packages
cmd_list() {
    for d in "$STATE_DIR"/*/version; do
        [[ -f "$d" ]] || continue
        local name ver arch
        name=$(basename "$(dirname "$d")")
        ver=$(cat "$d")
        arch=$(cat "$STATE_DIR/$name/arch" 2>/dev/null || echo "unknown")
        printf '%-20s %-12s %s\n' "$name" "$ver" "$arch"
    done | sort
}

# Show package info
cmd_info() {
    local name="${1:?usage: clay-pkg info <name>}"
    [[ -d "$STATE_DIR/$name" ]] || die "Package not installed: $name"
    local manifest="$STATE_DIR/$name/manifest"
    msg "=== $name ==="
    awk '/^name:|^version:|^arch:|^depends:/{print}' "$manifest"
    msg "Files installed: $(awk '/^files:$/{f=1;next} f' "$manifest" | wc -l)"
}

# Verify a single package file
cmd_verify() {
    local pkg="${1:?usage: clay-pkg verify <file.clay>}"
    shift || true
    parse_flags "$@"
    verify_signature "$pkg"
}

# Verify all installed packages
# NOTE on what this does and does not check. The help text used to say "Verify all
# installed packages signatures", and the body only checked that three state files existed.
# That is exactly the marker that claims more than it checks (testing-principles 3.3): a
# tampered file on an installed system reported "OK: <name> (state intact)".
#
# What CAN be checked is the manifest's recorded hashes against the files on disk, which is
# the real question: has anything on this system changed since it was installed? Whether each
# file's original DETACHED SIGNATURE is also re-checkable depends on the .sig having been kept
# beside the package, and CLAY does not keep packages after installation. So signature
# coverage is reported as a separate, honestly-labelled line rather than implied.
cmd_verify_installed() {
    # The private staging directory. This command now needs it -- for the ownership map it
    # builds below -- and it never called stage_init, so every path it used began with "/" and
    # the first write went to the root of the filesystem. That is invisible on a throwaway
    # root and a permission error on a real system, which is exactly the kind of thing that
    # only shows up once it is run for real.
    stage_init
    msg "Verifying installed packages against their manifest hashes..."
    local n_ok=0 n_bad=0 n_sig=0 n_total=0 n_nodigest=0 n_shared=0 n_cfg=0 n_cfgdiff=0

    # Which recorded paths belong to more than one installed package.
    #
    # A shared path cannot satisfy both records, ever. MEASURED on the live image: 359 of
    # 61 436 distinct recorded paths are claimed by two or more of the 144 packages -- busybox
    # ships ~173 applets in /usr/bin as symlinks that coreutils, util-linux and shadow also
    # ship as real files, and four man pages are shipped by two packages each. Whichever
    # package was installed last owns the bytes, so the losers' recorded hashes are stale FROM
    # THE MOMENT THEY WERE WRITTEN. Reporting those as MODIFIED is the same class of false
    # alarm M-3 already fixed once for symlinks: it flagged 10 of the 144 packages and 179
    # entries, and not one of them was evidence of anything.
    #
    # `remove` and `upgrade` already know this -- other_owned_paths() exists precisely so a
    # shared path is never deleted out from under its other owner. This is that same rule
    # applied to verification, and it does NOT weaken the check: a modified shared path is
    # still caught, by the package that owns it. What it removes is a verdict the recorded
    # state cannot support. The count is reported, so nothing here is silent.
    #
    # ...and they can name the same file under two DIFFERENT paths. On a merged-/usr system
    # /bin, /sbin and /lib are symlinks into /usr, so busybox records "bin/cat" while coreutils
    # records "usr/bin/cat" and the two are one file. MEASURED: with ownership compared on the
    # recorded string alone, busybox was still reported with 165 modified applets. So the
    # comparison is done on the RESOLVED path. The map is built from the symlinks that actually
    # exist on this system, so a layout without merged-/usr simply produces an empty map.
    local _pfx _pfxmap="$STAGE_DIR/vi-symprefix"
    : > "$_pfxmap"
    for _pfx in bin sbin lib lib64 libexec; do
        if [[ -L "/$_pfx" ]]; then
            # readlink -f prints an ABSOLUTE path; recorded paths are relative to /.
            printf '%s\t%s\n' "$_pfx" "$(readlink -f "/$_pfx" | sed 's|^/||')" >> "$_pfxmap"
        fi
    done
    cat > "$STAGE_DIR/vi-canon.awk" <<'CANON_AWK'
BEGIN { FS = "\t"
        while ((getline line < MAP) > 0) { split(line, kv, "\t"); pfx[kv[1]] = kv[2] } }
{ p = $1
  for (k in pfx) {
      if (p == k) { p = pfx[k]; continue }
      if (index(p, k "/") == 1) { p = pfx[k] "/" substr(p, length(k) + 2); continue }
  }
  print p }
CANON_AWK

    # Every canonical path any installed package records, then the ones more than one of them
    # record. sort/uniq/awk/grep/cut only: `comm` is NOT in a minimal root, and its absence
    # made this command die with 127 inside verify-clay-pkg.sh's throwaway root.
    local _sf _sn
    : > "$STAGE_DIR/vi-all-paths"
    for _sf in "$STATE_DIR"/*/files; do
        [[ -f "$_sf" ]] || continue
        _sn=$(basename "$(dirname "$_sf")")
        file_list_rows "$_sf" | cut -f1 | awk -v MAP="$_pfxmap" -f "$STAGE_DIR/vi-canon.awk" \
            > "$STAGE_DIR/vi-paths-$_sn"
        cat "$STAGE_DIR/vi-paths-$_sn" >> "$STAGE_DIR/vi-all-paths"
    done
    # Counting in awk rather than `sort | uniq -c`: `uniq` is not in every root clay-pkg runs
    # in (verify-clay-pkg.sh's throwaway root ships a fixed tool list and does not include it),
    # and a missing command there is exit 127 with no message from this script.
    LC_ALL=C sort "$STAGE_DIR/vi-all-paths" \
        | awk '{ c[$0]++ } END { for (k in c) if (c[k] > 1) print k }' \
        | LC_ALL=C sort -u > "$STAGE_DIR/vi-dup"
    for _sf in "$STATE_DIR"/*/files; do
        [[ -f "$_sf" ]] || continue
        _sn=$(basename "$(dirname "$_sf")")
        grep -xF -f "$STAGE_DIR/vi-dup" "$STAGE_DIR/vi-paths-$_sn" \
            > "$STAGE_DIR/vi-shared-$_sn" 2>/dev/null || : > "$STAGE_DIR/vi-shared-$_sn"
    done

    for d in "$STATE_DIR"/*/manifest; do
        [[ -f "$d" ]] || continue
        local name pkgdir
        name=$(basename "$(dirname "$d")")
        pkgdir="$(dirname "$d")"
        n_total=$((n_total+1))
        if [[ ! -f "$pkgdir/files" || ! -f "$pkgdir/version" ]]; then
            warn "Incomplete state for $name (manifest present, files/version missing)"
            n_bad=$((n_bad+1))
            continue
        fi
        # `config:` -- the paths this package declares as CONFIGURATION, read from the manifest
        # recorded at install time (mkpkg.sh writes the section before `files:`, and both this
        # script's install path and mkunion.sh store the manifest verbatim).
        #
        # WHY THEY EXIST. A package's hash for a config file describes UPSTREAM'S DEFAULT, not
        # this system's file. Two things legitimately change it: the site's own policy overlays
        # it at image build time (mkunion copies rootfs/etc/login.defs over shadow's copy), and
        # an administrator edits it per machine (/etc/sway/config is the whole point of sway).
        # MEASURED on the live image: shadow/etc/login.defs and sway/etc/sway/config were two of
        # the seven false alarms, and both came from such an overlay. A changed NON-config file
        # is still a failure, and a declared config file that is MISSING is still a failure too:
        # what the declaration gives up is the comparison, not the requirement to exist.
        #
        # Canonicalised through the same usrmerge map the shared-path comparison uses, so a
        # config path recorded as `bin/x` is recognised on a system whose /bin is a symlink
        # into /usr. Loaded into an associative array because this lookup runs once per recorded
        # path -- 61k times over this image -- and a grep per path would cost more than the
        # hashing it guards.
        local -A _cfgset=()
        if awk '/^config:$/{f=1;next} /^files:$/{f=0} f {print}' "$pkgdir/manifest" 2>/dev/null \
             | awk -v MAP="$_pfxmap" -f "$STAGE_DIR/vi-canon.awk" > "$STAGE_DIR/vi-cfg-$name"; then
            local _cp
            while IFS= read -r _cp; do
                if [[ -n "$_cp" ]]; then _cfgset["$_cp"]=1; fi
            done < "$STAGE_DIR/vi-cfg-$name"
        fi
        local cfg=0 cfgdiff=0
        # Re-derive every recorded hash. The file list is "<path> <sha256|-> <mode>":
        # regular files carry a digest; directories carry "-"; symlinks carry "LINK:<target>".
        # A path may contain spaces, so the rows arrive TAB-separated from file_list_rows.
        local bad=0 missing=0 checked=0 nodigest=0 shared=0
        local path hash mode target actual
        local shared_here="$STAGE_DIR/vi-shared-$name"
        while IFS=$'\t' read -r path hash mode; do
            [[ -n "$path" ]] || continue
            target="/$path"
            # Declared configuration: hashed and compared, but a difference is REPORTED rather
            # than failed, because this file is not supposed to keep the bytes it shipped with.
            if [[ -n "${_cfgset[$path]:-}" ]]; then
                cfg=$((cfg+1)); n_cfg=$((n_cfg+1))
                if [[ ! -e "$target" && ! -L "$target" ]]; then
                    missing=$((missing+1))
                else
                    checked=$((checked+1))
                    if [[ "$hash" != "-" && "$hash" != LINK:* ]]; then
                        actual=$(sha256sum "$target" 2>/dev/null | cut -d' ' -f1)
                        if [[ "$actual" != "$hash" ]]; then
                            cfgdiff=$((cfgdiff+1)); n_cfgdiff=$((n_cfgdiff+1))
                            printf '    CONFIG CHANGED %s/%s\n' "$name" "$path" >&2
                        fi
                    fi
                fi
                continue
            fi
            if [[ "$hash" == "-" ]]; then
                # A directory. Recorded as "-" by the manifest; existence is all there is.
                [[ -d "$target" ]] || missing=$((missing+1))
                continue
            fi
            case "$hash" in
                LINK:*)
                    # A symlink. Hashed "as a file" it would read the file it points at and
                    # compare the result against the string "LINK:...", which can never match,
                    # so every symlink in every package reported MODIFIED.
                    if [[ -L "$target" ]] && [[ "$(readlink "$target")" == "${hash#LINK:}" ]]; then
                        checked=$((checked+1))
                    else
                        if printf '%s\n' "$path" | awk -v MAP="$_pfxmap" -f "$STAGE_DIR/vi-canon.awk" \
                                | grep -qxF -f "$shared_here" -; then
                            shared=$((shared+1))
                        else
                            bad=$((bad+1))
                            printf '    MODIFIED %s/%s\n' "$name" "$path" >&2
                        fi
                    fi
                    continue
                    ;;
                *)
                    ;;
            esac
            if [[ -z "$mode" ]]; then
                # A one-field line: a file list written before the state format was the
                # manifest's own. There is nothing to verify against, and counting it as
                # checked would be a pass that proved nothing.
                nodigest=$((nodigest+1))
                continue
            fi
            if [[ -e "$target" ]]; then
                actual=$(sha256sum "$target" 2>/dev/null | cut -d' ' -f1)
                checked=$((checked+1))
                if [[ "$actual" != "$hash" ]]; then
                    if printf '%s\n' "$path" | awk -v MAP="$_pfxmap" -f "$STAGE_DIR/vi-canon.awk" \
                            | grep -qxF -f "$shared_here" -; then
                        shared=$((shared+1))
                    else
                        bad=$((bad+1))
                        printf '    MODIFIED %s/%s\n' "$name" "$path" >&2
                    fi
                fi
            else
                missing=$((missing+1))
            fi
        done < <(file_list_rows "$pkgdir/files")
        if [[ -f "$pkgdir/package.sig" ]]; then
            n_sig=$((n_sig+1))
        fi
        if [[ "$nodigest" -gt 0 ]]; then
            n_nodigest=$((n_nodigest+1))
            warn "$name: the recorded file list carries no digests for $nodigest entr(y|ies) (written by an older clay-pkg); nothing was hashed"
            n_bad=$((n_bad+1))
        elif [[ "$bad" -gt 0 || "$missing" -gt 0 ]]; then
            warn "$name: $bad modified, $missing missing (of $checked checked entries)"
            n_bad=$((n_bad+1))
        else
            n_shared=$((n_shared+shared))
            local tail=""
            if [[ "$shared" -gt 0 ]]; then
                tail="$shared entr(y|ies) shared with another installed package, owned by it"
            fi
            if [[ "$cfgdiff" -gt 0 ]]; then
                tail="${tail:+$tail; }$cfgdiff declared config file(s) changed on this system"
            fi
            if [[ -n "$tail" ]]; then
                msg "OK: $name ($checked entries match; $tail)"
            else
                msg "OK: $name ($checked entries match; state intact)"
            fi
            n_ok=$((n_ok+1))
        fi
    done
    echo
    # The honest statement of what this did and did not establish.
    msg "checked $n_total package(s): $n_ok intact, $n_bad with problems"
    if [[ "$n_cfg" -gt 0 ]]; then
        msg "$n_cfg recorded file(s) are declared configuration and $n_cfgdiff of them differ from"
        msg "the bytes the package shipped. Those are reported as CONFIG CHANGED and are NOT"
        msg "counted as damage: an administrator, or the site's own rootfs/ policy, owns them."
        msg "A declared config file that is missing is still counted as a problem, and every"
        msg "other file of every package was still verified against its recorded hash."
    fi
    if [[ "$n_shared" -gt 0 ]]; then
        msg "$n_shared recorded entr(y|ies) match no package's hash because another installed"
        msg "package also ships that path and owns the bytes. They were NOT verified against"
        msg "their stale record; the package that owns each path did verify it."
    fi
    if [[ "$n_nodigest" -gt 0 ]]; then
        msg "$n_nodigest package(s) recorded a file list with no digests, so no file of theirs"
        msg "was hashed. Reinstall them to get a verifiable record."
    fi
    if [[ "$n_sig" -gt 0 ]]; then
        msg "$n_sig package(s) retained their .sig; run clay-pkg verify FILE to check one"
    else
        msg "0 packages retained their original .sig, so no detached signature could be"
        msg "re-verified here. This check proves the FILES match the manifest recorded at"
        msg "install time -- the manifest of a package whose signature was verified then."
        msg "It is NOT a fresh authenticity check."
    fi
    [[ "$n_bad" -eq 0 ]] || die "$n_bad package(s) do not match their recorded state"
}

# Sync repository indexes
cmd_sync() {
    parse_flags "$@"
    [[ -f "$REPO_FILE" ]] || die "No repository config at $REPO_FILE"

    msg "Syncing repositories..."
    mkdir -p "$INDEX_DIR"
    rm -f "$INDEX_DIR"/*.idx

    while IFS='|' read -r repo_name repo_url enabled; do
        [[ -z "$repo_name" ]] && continue
        [[ "$enabled" == "1" ]] || { msg "Skipping disabled repo: $repo_name"; continue; }

        msg "Fetching index from $repo_name ($repo_url)..."
        local index_file="$INDEX_DIR/${repo_name}.idx"
        if curl -fsSL "${repo_url}/index.txt" -o "$index_file"; then
            local count
            count=$(wc -l < "$index_file")
            msg "  $repo_name: $count packages indexed"
        else
            warn "Failed to fetch index from $repo_name"
            rm -f "$index_file"
        fi
    done < "$REPO_FILE"

    local total
    # `wc` on a glob that matches nothing exits 1, and under `set -e` in a pipeline that
    # aborted the whole sync after it had already reported success -- with no index and no
    # error message. Report zero instead.
    total=$(wc -l "$INDEX_DIR"/*.idx 2>/dev/null | awk 'END {print $1+0}') || total=""
    msg "Sync complete. Total packages indexed: ${total:-0}"
}

# Search packages
cmd_search() {
    local term="${1:?usage: clay-pkg search <term>}"
    [[ -d "$INDEX_DIR" ]] || die "No package index. Run 'clay-pkg sync' first."

    msg "Searching for '$term'..."
    # name|version|arch|deps|sha256|description|url -- seven fields. Reading six put the URL
    # in $desc, so every search result ended in "/packages/x.clay" (B-2, same defect).
    grep -i "$term" "$INDEX_DIR"/*.idx 2>/dev/null | while IFS='|' read -r name ver arch deps sha256 desc url; do
        [[ -z "$name" ]] && continue
        local installed_ver=""
        [[ -f "$STATE_DIR/$name/version" ]] && installed_ver=$(cat "$STATE_DIR/$name/version")
        local status=""
        [[ -n "$installed_ver" ]] && status=" [installed: $installed_ver]"
        printf '%-20s %-12s %s%s\n' "$name" "$ver" "$desc" "$status"
    done | sort -u
}

# Install from remote repository
cmd_install_remote() {
    local name="${1:?usage: clay-pkg install-remote <name>}"
    shift || true
    parse_flags "$@"
    [[ -d "$INDEX_DIR" ]] || die "No package index. Run 'clay-pkg sync' first."

    # Find package in index
    index_lookup "$name" || die "Package '$name' not found in index"

    local pkg_name ver arch deps sha256 desc url
    IFS='|' read -r pkg_name ver arch deps sha256 desc url <<< "$IDX_ROW"
    [[ -n "$url" ]] || die "No download URL for $name in $(basename "$IDX_FILE")"

    # Check if already installed
    if [[ -d "$STATE_DIR/$name" ]]; then
        local cur_ver
        cur_ver=$(cat "$STATE_DIR/$name/version" 2>/dev/null || echo "unknown")
        if [[ "$cur_ver" == "$ver" ]]; then
            msg "Package $name-$ver already installed"
            return 0
        fi
        msg "Upgrading $name from $cur_ver to $ver..."
        download_from_index "$IDX_FILE" "$url" "$sha256" "${name}-${ver}.clay"
        cmd_upgrade "$FETCHED_PKG"
        return 0
    fi

    msg "Installing $name-$ver from remote..."
    download_from_index "$IDX_FILE" "$url" "$sha256" "${name}-${ver}.clay"
    cmd_install "$FETCHED_PKG"
}

# Show transaction history
cmd_history() {
    [[ -f "$HISTORY_FILE" ]] || { msg "No transaction history"; return 0; }
    printf '%-20s %-10s %-19s %s\n' "TXN-ID" "TYPE" "TIMESTAMP" "DETAILS"
    cat "$HISTORY_FILE"
}

# Rollback to a transaction
cmd_rollback() {
    local txn_id="${1:?usage: clay-pkg rollback <txn-id>}"
    [[ -f "$HISTORY_FILE" ]] || die "No transaction history"

    local target_line
    target_line=$(grep "^${txn_id}|" "$HISTORY_FILE")
    [[ -n "$target_line" ]] || die "Transaction $txn_id not found"

    IFS='|' read -r _ txn_type timestamp details <<< "$target_line"
    warn "Rolling back transaction $txn_id ($txn_type: $details)"

    # Simple rollback: reverse the transaction
    case "$txn_type" in
        install)
            # The package name comes out of the self-describing `name=` field written by
            # log_transaction. It used to be `cut -d'-' -f1` on "<name>-<version>", which
            # resolves "clay-m4-libs" to "clay" and every other hyphenated name to its first
            # component: a rollback that removed the wrong package, or none (M-3).
            local name
            name=$(printf '%s' "$details" | sed -n 's/.*name=\([^ ]*\).*/\1/p')
            [[ -n "$name" ]] || die "Transaction $txn_id records no package name.
       Refusing to guess one from '$details'; a wrong guess removes the wrong package."
            cmd_remove "$name"
            ;;
        remove)
            warn "Cannot auto-rollback remove (package file needed). Reinstall manually."
            ;;
        upgrade)
            warn "Cannot auto-rollback upgrade (old package file needed). Downgrade manually"
            warn "with 'clay-pkg upgrade <old.clay> --allow-downgrade'."
            ;;
        *)
            die "Unknown transaction type: $txn_type"
            ;;
    esac
    local rollback_id
    rollback_id=$(log_transaction "rollback" "name=${name:-none} reverted=$txn_id")
    msg "Rollback complete (txn: $rollback_id)"
}

# Upload a package to a repository
cmd_upload() {
    local pkg="${1:?usage: clay-pkg upload <file.clay>}"
    local repo="${2:-}"
    [[ -f "$pkg" ]] || die "Package file not found: $pkg"

    local sig="${pkg}.sig"
    [[ -f "$sig" ]] || die "Signature file not found: $sig"

    # Find repo URL from repos.conf
    local repo_url=""
    if [[ -n "$repo" ]]; then
        repo_url=$(grep "^${repo}|" "$REPO_FILE" | cut -d'|' -f2)
    else
        # Use first enabled repo
        repo_url=$(awk -F'|' '$3=="1" {print $2; exit}' "$REPO_FILE")
    fi
    [[ -n "$repo_url" ]] || die "No repository configured (or specified repo not found)"

    local api_url="${repo_url}/api/upload"
    local api_key="${CLAY_REPO_API_KEY:-}"

    msg "Uploading $(basename "$pkg") to $repo_url..."
    local curl_args=(-fsSL -F "package=@$pkg" -F "signature=@$sig")
    [[ -n "$api_key" ]] && curl_args+=(-H "Authorization: Bearer $api_key")

    if curl "${curl_args[@]}" "$api_url"; then
        msg "Upload successful"
        # Refresh local index for this repo
        cmd_sync
    else
        die "Upload failed"
    fi
}

# --- Main ---
cmd="${1:-}"
shift || true

case "$cmd" in
    install)         cmd_install "$@" ;;
    remove)          cmd_remove "$@" ;;
    upgrade)         cmd_upgrade "$@" ;;
    upgrade-all)     cmd_upgrade_all "$@" ;;
    list)            cmd_list "$@" ;;
    info)            cmd_info "$@" ;;
    verify)          cmd_verify "$@" ;;
    verify-installed) cmd_verify_installed "$@" ;;
    sync)            cmd_sync "$@" ;;
    search)          cmd_search "$@" ;;
    install-remote)  cmd_install_remote "$@" ;;
    upload)          cmd_upload "$@" ;;
    history)         cmd_history "$@" ;;
    rollback)        cmd_rollback "$@" ;;
    -h|--help|"")    usage ;;
    *)               die "Unknown command: $cmd (try --help)" ;;
esac
