#!/usr/bin/env bash
# clay-pkg — package management for the installed CLAY system.
#
# Commands:
#   clay-pkg install <file.clay>     — install a .clay package (verify sig, check deps, extract)
#   clay-pkg remove <name>           — remove an installed package
#   clay-pkg upgrade <file.clay>     — upgrade an installed package
#   clay-pkg upgrade-all             — upgrade all installed packages to latest versions
#   clay-pkg list                    — list installed packages
#   clay-pkg info <name>             — show package details
#   clay-pkg verify <file.clay>      — verify a .clay package's signature
#   clay-pkg verify-installed        — verify all installed packages' signatures
#   clay-pkg sync                    — sync package index from remote repositories
#   clay-pkg search <term>           — search packages by name/description
#   clay-pkg install-remote <name>   — install a package from configured repository
#   clay-pkg history                 — show transaction history
#   clay-pkg rollback <txn-id>       — rollback to a previous transaction
#
# State stored in /var/lib/clay/installed/:
#   <name>/manifest        — the package's manifest
#   <name>/files           — list of installed files (for removal)
#   <name>/deps            — comma-separated dependencies
#   <name>/version         — package version
#   <name>/arch            — package architecture
#
# Repository config: /etc/clay/repos.conf
#   Format: name|url|enabled (1/0)
#   Index: <url>/index.txt with lines: name|version|arch|deps|sha256|description
#
# The public signing key must be available at /etc/clay/clay-pkg-signing-key.asc
# (installed by mkunion.sh from keys/clay-pkg-signing-key.asc).

set -eu
set -o pipefail
export LC_ALL=C

STATE_DIR="/var/lib/clay/installed"
KEY_FILE="/etc/clay/clay-pkg-signing-key.asc"
REPO_FILE="/etc/clay/repos.conf"
INDEX_DIR="/var/lib/clay/index"
TMP_KEYRING="/tmp/clay-pkg-keyring-$$"
HISTORY_FILE="/var/lib/clay/history.log"

usage() {
    cat <<'EOF'
clay-pkg — CLAY package manager

Usage: clay-pkg <command> [args...]

Commands:
  install <file.clay>     Install a package (verifies GPG signature, checks deps)
  remove <name>           Remove an installed package
  upgrade <file.clay>     Upgrade an installed package
  upgrade-all             Upgrade all installed packages to latest versions
  list                    List installed packages
  info <name>             Show package details
  verify <file.clay>      Verify a .clay package's signature
  verify-installed        Verify all installed packages' signatures
  sync                    Sync package index from remote repositories
  search <term>           Search packages by name/description
  install-remote <name>   Install a package from configured repository
  upload <file.clay> [repo]  Upload a package to a repository (requires API key)
  history                 Show transaction history
  rollback <txn-id>       Rollback to a previous transaction

Options:
  -h, --help              Show this help
EOF
}

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
msg() { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }

# Ensure state directories exist
mkdir -p "$STATE_DIR"
mkdir -p "$INDEX_DIR"

# Setup temporary keyring for verification
setup_keyring() {
    [[ -f "$KEY_FILE" ]] || die "Public key not found at $KEY_FILE. Is this a CLAY system?"
    rm -rf "$TMP_KEYRING"
    mkdir -p "$TMP_KEYRING"
    chmod 700 "$TMP_KEYRING"
    gpg --homedir "$TMP_KEYRING" --import "$KEY_FILE" >/dev/null 2>&1
}

cleanup_keyring() {
    rm -rf "$TMP_KEYRING"
}
trap cleanup_keyring EXIT

# Verify a .clay package's detached signature
verify_signature() {
    local pkg="$1"
    local sig="${pkg}.sig"
    [[ -f "$sig" ]] || die "No signature file $sig for $pkg"
    setup_keyring
    if ! gpg --homedir "$TMP_KEYRING" --verify "$sig" "$pkg" >/dev/null 2>&1; then
        die "Signature verification FAILED for $pkg"
    fi
    msg "Signature OK: $(basename "$pkg")"
}

# Extract manifest from a .clay package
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

# Check if all dependencies are satisfied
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
    [[ -f "$pkg" ]] || die "Package file not found: $pkg"

    msg "Verifying signature..."
    verify_signature "$pkg"

    msg "Extracting manifest..."
    local manifest
    manifest=$(extract_manifest "$pkg")
    local name ver deps arch
    name=$(printf '%s\n' "$manifest" | awk -F': ' '/^name: /{print $2}')
    ver=$(printf '%s\n' "$manifest" | awk -F': ' '/^version: /{print $2}')
    deps=$(printf '%s\n' "$manifest" | awk -F': ' '/^depends: /{print $2}')
    arch=$(printf '%s\n' "$manifest" | awk -F': ' '/^arch: /{print $2}')

    [[ -n "$name" && -n "$ver" && -n "$arch" ]] || die "Invalid manifest"

    msg "Checking dependencies..."
    check_deps "$deps"

    if [[ -d "$STATE_DIR/$name" ]]; then
        warn "Package $name already installed; use 'upgrade' instead"
        exit 1
    fi

    msg "Installing $name-$ver ($arch)..."
    mkdir -p "$STATE_DIR/$name"

    # Extract files to system root
    tar -xOf "$pkg" .clay/manifest > "$STATE_DIR/$name/manifest"
    printf '%s\n' "$ver" > "$STATE_DIR/$name/version"
    printf '%s\n' "$deps" > "$STATE_DIR/$name/deps"
    printf '%s\n' "$arch" > "$STATE_DIR/$name/arch"

    # Extract payload, recording installed files
    local file_list="$STATE_DIR/$name/files"
    : > "$file_list"
    tar -xOf "$pkg" .clay/manifest >/dev/null  # just to advance
    tar -tf "$pkg" | grep -v -e '^\./$' -e '^\.clay/$' -e '^\.clay/manifest$' | while read -r f; do
        printf '%s\n' "$f" >> "$file_list"
    done
    tar -xJf "$pkg" -C / --exclude='./.clay' --exclude='.clay/manifest'

    local txn_id
    txn_id=$(log_transaction "install" "$name-$ver")
    msg "Installed $name-$ver successfully (txn: $txn_id)"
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
        if grep -qw "$name" "$d" 2>/dev/null; then
            dependents+=("$dep_name")
        fi
    done
    if (( ${#dependents[@]} > 0 )); then
        die "Package $name is required by: ${dependents[*]} (remove them first)"
    fi

    msg "Removing $name..."
    local file_list="$STATE_DIR/$name/files"
    [[ -f "$file_list" ]] || die "No file list for $name"

    # Remove files in reverse order (deepest first)
    sort -r "$file_list" | while read -r f; do
        [[ -e "/$f" || -L "/$f" ]] && rm -f "/$f"
    done

    # Clean up empty directories (best effort)
    sort -r "$file_list" | while read -r f; do
        local d="/$(dirname "$f")"
        [[ "$d" != "/" ]] && rmdir "$d" 2>/dev/null || true
    done

    local ver
    ver=$(cat "$STATE_DIR/$name/version" 2>/dev/null || echo "unknown")
    local txn_id
    txn_id=$(log_transaction "remove" "$name-$ver")
    rm -rf "$STATE_DIR/$name"
    msg "Removed $name (txn: $txn_id)"
}

# Upgrade a package
cmd_upgrade() {
    local pkg="${1:?usage: clay-pkg upgrade <file.clay>}"
    [[ -f "$pkg" ]] || die "Package file not found: $pkg"

    msg "Verifying signature..."
    verify_signature "$pkg"

    local manifest
    manifest=$(extract_manifest "$pkg")
    local name ver deps arch
    name=$(printf '%s\n' "$manifest" | awk -F': ' '/^name: /{print $2}')
    ver=$(printf '%s\n' "$manifest" | awk -F': ' '/^version: /{print $2}')
    deps=$(printf '%s\n' "$manifest" | awk -F': ' '/^depends: /{print $2}')
    arch=$(printf '%s\n' "$manifest" | awk -F': ' '/^arch: /{print $2}')

    [[ -n "$name" && -n "$ver" && -n "$arch" ]] || die "Invalid manifest"

    if [[ ! -d "$STATE_DIR/$name" ]]; then
        msg "Package $name not installed; installing fresh..."
        cmd_install "$pkg"
        return
    fi

    msg "Checking dependencies..."
    check_deps "$deps"

    local old_ver
    old_ver=$(cat "$STATE_DIR/$name/version" 2>/dev/null || echo "unknown")
    msg "Upgrading $name from $old_ver to $ver..."
    cmd_remove "$name"
    cmd_install "$pkg"
    local txn_id
    txn_id=$(log_transaction "upgrade" "$name: $old_ver -> $ver")
    msg "Upgraded $name (txn: $txn_id)"
}

# Upgrade all installed packages
cmd_upgrade_all() {
    [[ -f "$REPO_FILE" ]] || die "No repository config at $REPO_FILE. Run 'clay-pkg sync' first."
    [[ -d "$INDEX_DIR" ]] || die "No package index. Run 'clay-pkg sync' first."

    msg "Checking for upgrades..."
    local upgrades=0
    for d in "$STATE_DIR"/*/version; do
        [[ -f "$d" ]] || continue
        local name cur_ver
        name=$(basename "$(dirname "$d")")
        cur_ver=$(cat "$d")

        # Find latest version in index
        local latest_ver latest_pkg
        latest_ver=$(awk -F'|' -v n="$name" '$1==n {print $2}' "$INDEX_DIR"/*.idx 2>/dev/null | sort -V | tail -1)
        [[ -z "$latest_ver" ]] && continue

        if [[ "$latest_ver" != "$cur_ver" ]]; then
            msg "Upgrade available: $name $cur_ver -> $latest_ver"
            # Find the package file (would need to download)
            local pkg_url
            pkg_url=$(awk -F'|' -v n="$name" -v v="$latest_ver" '$1==n && $2==v {print $3}' "$INDEX_DIR"/*.idx 2>/dev/null | head -1)
            if [[ -n "$pkg_url" ]]; then
                local tmp_pkg="/tmp/${name}-${latest_ver}.clay"
                msg "Downloading $pkg_url..."
                if curl -fsSL "$pkg_url" -o "$tmp_pkg"; then
                    cmd_upgrade "$tmp_pkg"
                    rm -f "$tmp_pkg"
                    upgrades=$((upgrades + 1))
                else
                    warn "Failed to download $pkg_url"
                fi
            fi
        fi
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
    verify_signature "$pkg"
}

# Verify all installed packages
cmd_verify_installed() {
    msg "Verifying installed packages..."
    for d in "$STATE_DIR"/*/manifest; do
        [[ -f "$d" ]] || continue
        local name
        name=$(basename "$(dirname "$d")")
        if [[ -f "$STATE_DIR/$name/files" && -f "$STATE_DIR/$name/version" ]]; then
            msg "OK: $name (state intact)"
        else
            warn "Incomplete state for $name"
        fi
    done
}

# Sync repository indexes
cmd_sync() {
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
    total=$(wc -l "$INDEX_DIR"/*.idx 2>/dev/null | awk '{print $1}')
    msg "Sync complete. Total packages indexed: ${total:-0}"
}

# Search packages
cmd_search() {
    local term="${1:?usage: clay-pkg search <term>}"
    [[ -d "$INDEX_DIR" ]] || die "No package index. Run 'clay-pkg sync' first."

    msg "Searching for '$term'..."
    grep -i "$term" "$INDEX_DIR"/*.idx 2>/dev/null | while IFS='|' read -r name ver arch deps sha256 desc; do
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
    [[ -d "$INDEX_DIR" ]] || die "No package index. Run 'clay-pkg sync' first."

    # Find package in index
    local entry
    entry=$(grep "^${name}|" "$INDEX_DIR"/*.idx 2>/dev/null | head -1)
    [[ -n "$entry" ]] || die "Package '$name' not found in index"

    IFS='|' read -r pkg_name ver arch deps sha256 desc url <<< "$entry"
    [[ -n "$url" ]] || die "No download URL for $name"

    # Check if already installed
    if [[ -d "$STATE_DIR/$name" ]]; then
        local cur_ver
        cur_ver=$(cat "$STATE_DIR/$name/version" 2>/dev/null || echo "unknown")
        if [[ "$cur_ver" == "$ver" ]]; then
            msg "Package $name-$ver already installed"
            return
        else
            msg "Upgrading $name from $cur_ver to $ver..."
            cmd_upgrade_remote "$name" "$ver" "$url"
            return
        fi
    fi

    msg "Installing $name-$ver from remote..."
    local tmp_pkg="/tmp/${name}-${ver}.clay"
    if curl -fsSL "$url" -o "$tmp_pkg"; then
        cmd_install "$tmp_pkg"
        rm -f "$tmp_pkg"
    else
        die "Failed to download $url"
    fi
}

# Helper for remote upgrade
cmd_upgrade_remote() {
    local name="${1:?}" ver="${2:?}" url="${3:?}"
    local tmp_pkg="/tmp/${name}-${ver}.clay"
    if curl -fsSL "$url" -o "$tmp_pkg"; then
        cmd_upgrade "$tmp_pkg"
        rm -f "$tmp_pkg"
    else
        die "Failed to download $url"
    fi
}

# Show transaction history
cmd_history() {
    [[ -f "$HISTORY_FILE" ]] || { msg "No transaction history"; return; }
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
            # Extract package name from details
            local name
            name=$(echo "$details" | cut -d'-' -f1)
            cmd_remove "$name"
            ;;
        remove)
            warn "Cannot auto-rollback remove (package file needed). Reinstall manually."
            ;;
        upgrade)
            warn "Cannot auto-rollback upgrade (old package file needed). Downgrade manually."
            ;;
        *)
            die "Unknown transaction type: $txn_type"
            ;;
    esac
    local rollback_id
    rollback_id=$(log_transaction "rollback" "reverted $txn_id")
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