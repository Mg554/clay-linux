#!/usr/bin/env bash
# Build a bootable CLAY disk image from .clay packages (decision 0004).
#
# No bootloader for the v0.1 milestone: QEMU boots -kernel/-initrd directly
# with root=/dev/vda; the initramfs /init mounts the real root and
# switch_roots into it. Whole-disk ext4 (no partition table yet — partitioning
# arrives with a future GRUB step).
#
# Steps (host + chroot mix):
#   1. topological install order from manifests (deps); fail on cycles.
#   2. verify every file hash while unpacking each package into staging/.
#   3. mke2fs the staging tree into clay.img (unprivileged: mke2fs -d needs
#      no mount, no root) — using the CLAY-built mke2fs inside the chroot.
#   4. report; boot with: bash scripts/run-qemu.sh --installed
#
# Run from any directory: bash scripts/mkunion.sh
set -eu
set -o pipefail
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
pkg_dir="$project_root/packages"
native_dir="$project_root/build/phase2-native"
stage="$native_dir/inst-stage"
img="$native_dir/clay.img"

binds="--ro-bind $project_root/sources /sources --bind $native_dir /build"
clay_run() {
    local out rc=0
    out=$(CLAY_BWRAP_BINDS="$binds" \
        bash "$project_root/scripts/chroot-clay.sh" /bin/sh -c "$1" 2>&1) || rc=$?
    printf '%s\n' "$out"
    return "$rc"
}

shopt -s nullglob
pkgs=( "$pkg_dir"/*.clay )
(( ${#pkgs[@]} > 0 )) || { echo "FAIL mkunion: no packages (run chroot-pkg-all.sh)" >&2; exit 1; }

# --- manifests: name|ver|deps --------------------------------------------------
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
: > "$tmp/pkgs.txt"
for p in "${pkgs[@]}"; do
    tar -xOf "$p" .clay/manifest > "$tmp/manifest" 2>/dev/null \
        || { echo "FAIL mkunion: no manifest in $p" >&2; exit 1; }
    name=$(awk -F': ' '/^name: /{print $2}' "$tmp/manifest")
    deps=$(awk -F': ' '/^depends: /{print $2}' "$tmp/manifest")
    printf '%s|%s|%s\n' "$name" "$p" "$deps" >> "$tmp/pkgs.txt"
done

# --- topological order (deps first; tiny set, simple loop) ----------------------
ordered=" "
remaining=$(cat "$tmp/pkgs.txt")
for _ in $(seq 1 100); do
    [ -n "$remaining" ] || break
    progress=0
    next=""
    while IFS='|' read -r name path deps; do
        [ -n "$name" ] || continue
        ok=1
        for d in ${deps//,/ }; do
            case "$ordered" in *" $d "*) ;; *) ok=0 ;; esac
        done
        if (( ok )); then
            ordered="$ordered$name "
            printf '%s\n' "$path"
            progress=1
        else
            next="$next$name|$path|$deps
"
        fi
    done <<< "$remaining"
    if (( ! progress )); then
        echo "FAIL mkunion: dependency cycle or missing dep among:" >&2
        printf '%s\n' "$remaining" >&2
        exit 1
    fi
    remaining="$next"
done > "$tmp/order.txt"
[ -n "$remaining" ] && { echo "FAIL mkunion: could not order packages" >&2; exit 1; }
[ -s "$tmp/order.txt" ] || { echo "FAIL mkunion: empty install order" >&2; exit 1; }

# --- unpack + verify hashes into staging -----------------------------------------
rm -rf "$stage"
mkdir -p "$stage"
while read -r p; do
    [ -n "$p" ] || continue
    base=$(basename "$p")
    tar -xOf "$p" .clay/manifest > "$tmp/manifest"
    name=$(awk -F': ' '/^name: /{print $2}' "$tmp/manifest")
    echo "== install $base =="
    # payload without the manifest dir, preserving modes/symlinks
    tar -xpf "$p" -C "$stage" --exclude='./.clay' --exclude='.clay'
    # verify: every manifest entry present with matching hash/target/mode class.
    # Manifest line shapes: "<rel> <sha256> <mode>" (file),
    # "<rel> - <mode>" (dir), "<rel> LINK:<target> <mode>" (symlink).
    # (process substitution, not a pipe: the while body must run in this
    # shell so a FAIL exit aborts the script instead of a subshell.)
    while read -r rel hash mode; do
        if [[ "$hash" == LINK:* ]]; then
            link=${hash#LINK:}
            [ "$(readlink "$stage/$rel")" = "$link" ] \
                || { echo "FAIL mkunion: $name symlink $rel" >&2; exit 1; }
        elif [[ "$hash" == "-" ]]; then
            [ -d "$stage/$rel" ] \
                || { echo "FAIL mkunion: $name dir $rel" >&2; exit 1; }
        else
            actual=$(sha256sum "$stage/$rel" | awk '{print $1}')
            [ "$actual" = "$hash" ] \
                || { echo "FAIL mkunion: $name hash $rel" >&2; exit 1; }
        fi
    done < <(awk '/^files:$/{f=1;next} f' "$tmp/manifest")
done < "$tmp/order.txt"

# --- essential non-package content -------------------------------------------------
# /etc as built live (passwd/group/nsswitch/hosts/fstab/resolv/ld.so.conf/profile)
mkdir -p "$stage/etc"
for f in passwd group nsswitch.conf hosts fstab resolv.conf ld.so.conf profile; do
    cp -f "$project_root/rootfs/etc/$f" "$stage/etc/$f"
done

# --- merged-usr: fold top bin/sbin/lib/lib64 into usr/*, then link ------------
# Staged payloads land outside usr/ for real reasons (util-linux sbindir,
# glibc rtlddir loader, busybox applet farm) — but the system is merged-usr
# (bin->usr/bin etc., like the live rootfs). Merge with no-clobber so
# existing usr/ files win (bash usr/bin/sh beats busybox bin/sh; real tools
# beat same-named applets like test/chattr/bzcat — as live). cp -rn skips
# quietly, unlike tar -k which exits nonzero on every skip.
for d in bin sbin lib lib64; do
    if [ -d "$stage/$d" ] && [ ! -L "$stage/$d" ]; then
        mkdir -p "$stage/usr/$d"
        cp -rn "$stage/$d/." "$stage/usr/$d/"
        rm -rf "$stage/$d"
    fi
    ln -sfn "usr/$d" "$stage/$d"
done

# --- FHS skeleton dirs (mount points / homes; empty, like live rootfs) ---------
mkdir -p "$stage"/{dev,proc,sys,tmp,root,mnt,home,opt,run,var}

# --- size + mkfs (CLAY mke2fs, unprivileged file target) ------------------------------
used_mb=$(du -sm "$stage" | awk '{print $1}')
size_mb=$(( used_mb + 512 ))
echo "staging: ${used_mb}MiB -> image ${size_mb}MiB"
rm -f "$img"
clay_run 'export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    mke2fs -q -t ext4 -L CLAYROOT -d /build/inst-stage /build/clay.img '"$size_mb"'M' \
    | tail -3

# --- verify the image ---------------------------------------------------------------
clay_run 'export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    dumpe2fs -h /build/clay.img 2>/dev/null | grep -E "Filesystem volume name|Block count|Inode count"'
ls -la "$img"
echo "PASS: disk image built: $img"
echo "Boot it: bash scripts/run-qemu.sh --installed"
