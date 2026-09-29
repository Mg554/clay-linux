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
    while IFS= read -r line; do
        # The manifest is "<rel> <hash> <mode>", but <rel> may itself contain
        # spaces (e.g. setuptools' vendored "Lorem ipsum.txt"), which breaks a
        # naive 3-field read. Parse from the RIGHT instead: mode is the last
        # field and hash is the one before it; everything left over is the path.
        mode=${line##* }
        rest=${line% *}
        hash=${rest##* }
        rel=${rest% *}
        if [ "$rel" = "$line" ] || [ "$rest" = "$line" ]; then
            echo "FAIL mkunion: $name malformed manifest line: $line" >&2
            exit 1
        fi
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
            # re-apply the recorded mode: tar -xpf as an unprivileged user
            # strips setuid/setgid (shadow's bin/login, bin/su, passwd,
            # chage, gpasswd are 4755), so chmod every regular file back to
            # its manifest mode. Owner chmod works without privileges.
            chmod "$mode" "$stage/$rel" 2>/dev/null \
                || true
        fi
    done < <(awk '/^files:$/{f=1;next} f' "$tmp/manifest")
    
    # --- clay-pkg installed state seeding (per package, during install) -----------
    # Extract manifest metadata and file list for clay-pkg state tracking.
    ver=$(awk -F': ' '/^version: /{print $2}' "$tmp/manifest")
    arch=$(awk -F': ' '/^arch: /{print $2}' "$tmp/manifest")
    deps=$(awk -F': ' '/^depends: /{print $2}' "$tmp/manifest")
    mkdir -p "$stage/var/lib/clay/installed/$name"
    awk '/^files:$/{f=1;next} f' "$tmp/manifest" > "$stage/var/lib/clay/installed/$name/files"
    printf '%s\n' "$ver" > "$stage/var/lib/clay/installed/$name/version"
    printf '%s\n' "$arch" > "$stage/var/lib/clay/installed/$name/arch"
    printf '%s\n' "$deps" > "$stage/var/lib/clay/installed/$name/deps"
    cp -f "$tmp/manifest" "$stage/var/lib/clay/installed/$name/manifest"

done < "$tmp/order.txt"

# --- essential non-package content -------------------------------------------------
# /etc as built live (generated by init-etc.sh: passwd/group/nsswitch/hosts/
# fstab/resolv/ld.so.conf/profile + hostname/rc.boot/udhcpc for boot+net).
mkdir -p "$stage/etc"
# Each file is CHECKED, because the absence of this check is why an entire missing
# /etc overlay could go unnoticed for fifteen phases. /rootfs/ is git-ignored by
# design (it is the chroot root), so these files must be force-added to be in the
# repo, and until Phase 16 Step 1 NONE of them were: only the handful force-added
# in Phase 14 existed in git. A fresh clone of this repository could not have
# produced a bootable image.
#
# `cp -Pf` with no check warns and continues, so the failure mode was an image with
# no /etc/passwd and no rc.boot rather than a build error -- and the only symptom
# would be an unbootable disk, discovered at boot, with nothing in the build log
# pointing at the cause. So a missing overlay file is now fatal.
n_etc=0
for f in passwd group shadow nsswitch.conf hosts fstab resolv.conf ld.so.conf \
         profile login.defs shells securetty hostname rc.boot mtab issue \
         chrony.conf; do
    if [ ! -f "$project_root/rootfs/etc/$f" ]; then
        echo "FAIL mkunion: rootfs/etc/$f is missing from the working tree." >&2
        echo "       /rootfs/ is git-ignored, so this file must be force-added" >&2
        echo "       (git add -f rootfs/etc/$f) or the image will boot without it." >&2
        exit 1
    fi
    cp -Pf "$project_root/rootfs/etc/$f" "$stage/etc/$f"
    n_etc=$((n_etc + 1))
done
echo "== /etc overlay: $n_etc site-policy files copied from rootfs/ =="

# --- regenerate the dynamic linker cache ------------------------------------------
# The image MUST ship a current /etc/ld.so.cache, and until Phase 15 Step 1 it did
# not: mkunion never ran ldconfig, so the cache that ended up in the image was a
# stale leftover with 29 entries -- not even libdrm or libEGL. Everything in
# /usr/lib64 still worked, because that path is in the loader's compiled-in default
# list, which is why the staleness went unnoticed for thirteen phases.
#
# LLVM is what exposed it. LLVM installs to $prefix/lib rather than /usr/lib64 --
# not by misconfiguration but because LLVM's llvm-shlib target bakes
# DESTINATION "${CMAKE_INSTALL_PREFIX}/lib" into its install rule and ignores
# CMAKE_INSTALL_LIBDIR entirely -- and /usr/lib is NOT in that default list, even
# though /etc/ld.so.conf lists it. So libLLVM-17.so was present, correct, and
# unloadable:
#     NEEDED             libLLVM-17.so
#     libLLVM-17.so => not found
# which reaches all the way back and breaks the GL stack, because kms_swrast_dri.so
# links it. The symptom reads as a broken Mesa, not as a stale cache.
#
# Placed HERE, immediately after the /etc overlay, and not after the package loop,
# because no package ships ld.so.conf -- it is site policy from rootfs/. An earlier
# version ran directly after the package loop and aborted with "no .../etc/ld.so.conf
# to build a linker cache from", which is the correct behaviour for a missing input
# but the wrong place to go looking for one.
#
# ldconfig -r "$stage" rebuilds the cache for the STAGED tree rather than for the
# build host, which is the only way to produce a cache that describes the image.
if [ ! -f "$stage/etc/ld.so.conf" ]; then
    echo "FAIL mkunion: no $stage/etc/ld.so.conf to build a linker cache from" >&2
    exit 1
fi
ldconfig -r "$stage" >/dev/null 2>&1 || true
n=$(ldconfig -p -C "$stage/etc/ld.so.cache" 2>/dev/null | grep -c '=>' || echo 0)
echo "== ldconfig: regenerated $stage/etc/ld.so.cache (${n} entries) =="
# An empty or near-empty cache is a silent, total breakage of dynamic linking whose
# only symptom is a session that never starts. So assert it is populated, and that a
# library known to be installed really is in it.
if [ "${n:-0}" -lt 50 ]; then
    echo "FAIL mkunion: ld.so.cache has only $n entries after ldconfig" >&2
    exit 1
fi
if ! ldconfig -p -C "$stage/etc/ld.so.cache" 2>/dev/null | grep -q 'libLLVM-17\.so'; then
    echo "FAIL mkunion: libLLVM-17.so absent from the regenerated cache" >&2
    exit 1
fi

# --- compile the GSettings schema cache ------------------------------------------
# The same class of defect as ld.so.cache above, from the same cause, and found the
# same way: a whole-image index that every package's build believes it produced.
#
# GTK3 and gsettings-desktop-schemas ship 36 schema XMLs between them, and
# org.gnome.desktop.interface among them -- the schema GTK's own GtkSettings reads
# gtk-theme-name, gtk-font-name and gtk-application-prefer-dark-theme from. The
# image had every one of those XMLs and NO gschemas.compiled.
#
# Both packages declare gnome.post_install(glib_compile_schemas: true), so the
# upstream build does compile the cache. It is not in the image because meson's
# gnome module runs that hook against $meson_build_root -- the BUILD tree -- while
# the driver installs with DESTDIR="$stage" ninja install. The hook therefore writes
# build/usr/share/glib-2.0/schemas/gschemas.compiled and throws it away. Same for
# the gio modules and the icon-theme cache the other post_install flags generate:
# every whole-image index is silently skipped by a staging install. (Icon themes are
# not affected yet -- no package ships an index.theme -- but the failure mode is
# already established and this is where it would be fixed.)
#
# The symptom is a GLib FATAL error, not a graceful degradation: a process calling
# g_settings_new() on an installed schema finds no compiled cache, and GLib aborts
# with g_error() -- an int3 trap. It took down xdg-desktop-portal-gtk on its very
# first run:
#     [703] trap int3 ip:7f84ab0d02f3 ... in libglib-2.0.so.0.8400.0
# which reads as a segfault in GLib and says nothing whatsoever about a missing
# index. Nothing softens it: a GSettings read is how an application learns the user's
# colour scheme, so there is no "avoid GSettings" workaround and every GTK
# application is affected, not just the portal.
#
# Compiled with the IMAGE's glib, not the host's: gschemas.compiled is a binary
# format that GLib version-checks on load and silently ignores if it does not match,
# so using the host's copy would reproduce the same missing cache with an extra step.
# $stage is bind-mounted at /build inside the chroot, hence the odd-looking path.
schemadir_in_stage="/build/${stage#"$native_dir"/}/usr/share/glib-2.0/schemas"
nxml=$(find "$stage/usr/share/glib-2.0/schemas" -name '*.xml' 2>/dev/null | wc -l)
if [ "${nxml:-0}" -gt 0 ]; then
    if ! clay_run "glib-compile-schemas '$schemadir_in_stage'"; then
        echo "FAIL mkunion: glib-compile-schemas failed over $nxml schema XMLs" >&2
        exit 1
    fi
    # Assert against the STAGED path, not the chroot path: that is the tree that
    # becomes the image, and the chroot path is only where the tool was pointed.
    if [ ! -s "$stage/usr/share/glib-2.0/schemas/gschemas.compiled" ]; then
        echo "FAIL mkunion: $nxml schema XMLs but no gschemas.compiled was produced" >&2
        exit 1
    fi
    echo "== gschemas: compiled $nxml schema XMLs -> gschemas.compiled ($(stat -c%s "$stage/usr/share/glib-2.0/schemas/gschemas.compiled") bytes) =="
    # A file that exists is not the same as a cache GLib can read: gschemas.compiled
    # is a versioned binary format, and glib-compile-schemas does not fail when the
    # tree it is pointed at is the wrong one. So the assertion is a real read through
    # the image's own GLib of the one schema whose absence is fatal for every GTK
    # application -- not a grep over --dry-run, which only prints path deprecation
    # warnings and never lists schemas at all.
    #
    # This is deliberately the same call that was aborting before: gsettings
    # list-keys does g_settings_new() internally, so a bad or absent cache kills the
    # process with g_error() rather than returning an error, and the check fails on
    # the non-zero exit instead of on a message someone has to read.
    keys=$(clay_run "GSETTINGS_SCHEMA_DIR='$schemadir_in_stage' gsettings list-keys org.gnome.desktop.interface" || true)
    if [ -z "${keys//$'\n'/}" ] || printf '%s' "$keys" | grep -qiE 'trap int3|GLib-|not installed|aborted'; then
        echo "FAIL mkunion: the image's GLib cannot read org.gnome.desktop.interface" >&2
        echo "  gsettings said: ${keys:-<nothing>}" >&2
        exit 1
    fi
    echo "== gschemas: image GLib reads org.gnome.desktop.interface ($(printf '%s\n' "$keys" | grep -c .) keys) =="
fi

# --- build the icon theme caches ------------------------------------------------
# The third whole-image index, and the one the comment above predicted. It arrives by
# a different route than the GSettings cache, which is worth recording: this is NOT a
# bug in meson's gnome.post_install. adwaita-icon-theme knows exactly what it is
# doing and says so --
#     meson.add_install_script(gtk_update_icon_cache, '-qtf', ..., skip_if_destdir: true)
# -- it declines to build the cache when DESTDIR is set, because a staging install
# would otherwise write a cache containing the *build* tree's icon list. That is
# correct upstream behaviour and it produces the same outcome for CLAY: no cache.
#
# Consequence without this block: every icon lookup falls back to scanning directory
# trees. That is the exact slowness icon caches exist to prevent, and it is a
# per-render cost inside GTK, so it shows up as sluggishness rather than as an error --
# which is why nothing would have complained.
#
# Run with the IMAGE's own gtk-update-icon-cache, through clay_run, for the same
# reason as the schema compile: the cache format is a private binary format owned by
# that exact GTK version, and a cache written by a different GTK is rejected or
# ignored. CLAY's image has /usr/bin/gtk-update-icon-cache from gtk3 (3.24.x ships it
# unsuffixed; the -3.0 name is a later rename) and no gtk4-update-icon-cache, which
# is also why adwaita-icon-theme has to be built after gtk3 at all -- its
# find_program() tries the gtk4 name first and requires one of the two to exist.
#
#   -q  quiet
#   -t  ignore the theme's index.theme mtime
#   -f  FORCE, even if a cache appears current
# -f matters here rather than being cargo cult: a package may ship a stale cache, and
# without it a cache whose mtime is newer than the icons would be accepted and never
# rebuilt. Rebuilding unconditionally is cheap (well under a second for adwaita) and
# removes the question.
n_themes=0
for d in "$stage"/usr/share/icons/*/; do
    [ -d "$d" ] || continue
    [ -f "$d/index.theme" ] || continue          # not a theme, e.g. an empty hicolor
    t=${d%/}
    tname=$(basename "$t")
    if ! clay_run "gtk-update-icon-cache -qtf '/build/${t#"$native_dir"/}'"; then
        echo "FAIL mkunion: gtk-update-icon-cache failed on theme $tname" >&2
        exit 1
    fi
    if [ ! -s "$t/icon-theme.cache" ]; then
        echo "FAIL mkunion: theme $tname has no icon-theme.cache after updating" >&2
        exit 1
    fi
    echo "== iconcache: $tname -> icon-theme.cache ($(stat -c%s "$t/icon-theme.cache") bytes)"
    n_themes=$((n_themes + 1))
done
# Adwaita is the theme every GTK application falls back to, so a missing cache there
# is a whole-session performance problem rather than a cosmetic one. Assert it by name
# rather than trusting the loop to have covered it.
if [ ! -s "$stage/usr/share/icons/Adwaita/icon-theme.cache" ]; then
    echo "FAIL mkunion: /usr/share/icons/Adwaita has no icon-theme.cache ($n_themes theme(s) updated)" >&2
    exit 1
fi
echo "== iconcache: $n_themes theme(s) cached, Adwaita included =="

mkdir -p "$stage/etc/default"
for f in etc/default/useradd etc/udhcpc/default.script; do
    if [ ! -f "$project_root/rootfs/$f" ]; then
        echo "FAIL mkunion: rootfs/$f is missing (git add -f rootfs/$f)" >&2
        exit 1
    fi
    mkdir -p "$stage/$(dirname "$f")"
    cp -f "$project_root/rootfs/$f" "$stage/$f"
done
# clay-pkg public signing key (for on-box package verification)
mkdir -p "$stage/etc/clay"
cp -f "$project_root/keys/clay-pkg-signing-key.asc" "$stage/etc/clay/clay-pkg-signing-key.asc"
# clay-pkg repository configuration
cp -f "$project_root/rootfs/etc/clay/repos.conf" "$stage/etc/clay/repos.conf"

# --- Phase 13 Wayland session ---------------------------------------------------
# The session pieces are not in any .clay package: they are per-machine
# configuration and a launcher script, and neither belongs in a relocatable
# package. Copy them from rootfs/ like the /etc files above.
#
# clay-session is the entry point a .desktop Exec= line (or a getty on tty2)
# would call. It is NOT a package file, so it must be installed with mode 755 --
# cp -f alone would not set it, and an unexecutable session launcher is the kind
# of thing that only shows up as "session does not start".
if [ -f "$project_root/rootfs/usr/bin/clay-session" ]; then
    mkdir -p "$stage/usr/bin"
    install -m 755 "$project_root/rootfs/usr/bin/clay-session" \
        "$stage/usr/bin/clay-session"
fi
# clay-session-run is the tty1 supervisor clay-init execs to start the session
# at boot. Installed with the same reasoning (site policy, not a package) and
# the same mode requirement: clay-init gates on access(X_OK), so a non-
# executable supervisor means the session silently never starts.
if [ -f "$project_root/rootfs/usr/bin/clay-session-run" ]; then
    mkdir -p "$stage/usr/bin"
    install -m 755 "$project_root/rootfs/usr/bin/clay-session-run" \
        "$stage/usr/bin/clay-session-run"
fi
# clay-session-user is the unprivileged half of the session (Phase 14 Step 3).
# clay-session re-execs it through setpriv, so it must be installed and
# EXECUTABLE by the session user, not just present -- an unexecutable target
# makes the privilege drop fail and the session never start.
if [ -f "$project_root/rootfs/usr/bin/clay-session-user" ]; then
    mkdir -p "$stage/usr/bin"
    install -m 755 "$project_root/rootfs/usr/bin/clay-session-user" \
        "$stage/usr/bin/clay-session-user"
fi

# CLAY's udev rules. Site policy, not a package: the group names here must match
# the /etc/group that init-etc.sh writes, and a distro that changes one has to
# change the other. 70- so it sorts after 50-udev-default.rules (which sets the
# base permissions) and before 78-sound-card.rules, which tags the audio card
# for PipeWire's SOUND_INITIALIZED check -- order matters, 78- must still see
# these nodes.
if [ -d "$project_root/rootfs/usr/lib/udev/rules.d" ]; then
    mkdir -p "$stage/usr/lib/udev/rules.d"
    for r in "$project_root/rootfs/usr/lib/udev/rules.d/"*.rules; do
        [ -e "$r" ] || continue
        install -m 644 "$r" "$stage/usr/lib/udev/rules.d/$(basename "$r")"
    done
fi
mkdir -p "$stage/etc/sway/config.d"
# The sway config `include`s /etc/sway/config.d/*, and sway fails to parse a
# config whose include glob matches nothing -- so ship the empty directory.
if [ -d "$project_root/rootfs/etc/sway/config.d" ]; then
    cp -a "$project_root/rootfs/etc/sway/config.d/." "$stage/etc/sway/config.d/" 2>/dev/null || :
fi
# Site config overrides the sway package's own /etc/sway/config. This is not
# redundant: the package installs upstream's default verbatim, and upstream
# assumes the wallpaper artwork is present. CLAY builds sway with
# -Ddefault-wallpaper=false (no multi-MB binary asset in Phase 12/13), so the
# packaged config points `output * bg` at a file that is not in the image.
# Same relationship as /etc/rc.boot and /etc/fstab: packages provide the
# machinery, rootfs/ provides the site policy.
if [ -f "$project_root/rootfs/etc/sway/config" ]; then
    mkdir -p "$stage/etc/sway"
    cp -f "$project_root/rootfs/etc/sway/config" "$stage/etc/sway/config"
    chmod 644 "$stage/etc/sway/config"
fi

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
        # -p: cp strips setuid/setgid unless told to preserve; shadow's
        # bin/login + bin/su are 4755 and MUST keep it through the fold.
        cp -rnp "$stage/$d/." "$stage/usr/$d/"
        rm -rf "$stage/$d"
    fi
    ln -sfn "usr/$d" "$stage/$d"
done

# --- resolve applet-name conflicts in favour of the real implementation ----------
# busybox installs /usr/bin/<applet> -> busybox for everything it can do, and
# /usr/bin precedes /usr/sbin in the session's PATH, so any better implementation in
# /usr/sbin is shadowed by a symlink that points at busybox. `ip` was the live case:
# `ip -V` reported "BusyBox v1.38.0" while iproute2 7.2.0 sat in the image, so ip
# monitor, ip -j and every other iproute2-only feature had been unavailable since Phase
# 2 without anything failing.
#
# This has to run HERE, after every package is extracted, not in a package's own block:
# packages are extracted in name order, busybox before iproute2, so a rule applied
# during iproute2's build would be undone when busybox is extracted afterwards.
#
# The list is ONE NAME, and deliberately explicit rather than a loop over "whatever
# iproute2 installed". iproute2 7.x ships `ip` and `tc` but has DROPPED `route` in
# favour of `ip route`, so route is NOT in this list and busybox keeps it: there is no
# better implementation to defer to. Same for ifconfig (net-tools, deprecated rather
# than replaced), ping and traceroute (iputils and traceroute, neither built) and
# arping.
#
# PLACEMENT IS LOAD-BEARING: this runs immediately after the usrmerge fold above, not
# with the other whole-image fixups further up. busybox's package ships its applets as
# ./bin/<applet>, and they only become /usr/bin/<applet> when that fold copies them, so
# a check placed before it finds no /usr/bin/ip to remove and silently does nothing --
# which is exactly what the first attempt at this did.
resolved=""
for b in ip; do
    shadowed="$stage/usr/bin/$b"
    [ -L "$shadowed" ] || continue
    real="$stage/usr/sbin/$b"
    if [ ! -x "$real" ]; then
        echo "FAIL mkunion: $b is a busybox symlink but no real /usr/sbin/$b exists" >&2
        exit 1
    fi
    rm -f "$shadowed"
    resolved="$resolved $b"
done
if [ -n "$resolved" ]; then
    echo "== conflicts: busybox symlinks removed for$resolved (real /usr/sbin versions now win)"
fi

# --- FHS skeleton dirs (mount points / homes; empty, like live rootfs) ---------
mkdir -p "$stage"/{dev,proc,sys,tmp,root,mnt,home,opt,run,var}
# /tmp is 1777 with the sticky bit, not the 0755 that mkdir's default umask gives.
# It was 0755 until Phase 15 Step 2, which is not a multi-user /tmp: only root
# could write, and every POSIX program that assumes otherwise fails in its own
# confusing way. clay-init mounts a tmpfs over it at boot (like /run and
# /dev/shm), but the image's copy is what is actually there between switch_root
# and that mount, so it must be right too.
chmod 1777 "$stage/tmp"
# Account home dirs are part of the seeded state (init-etc.sh creates them
# in rootfs/, like /etc): copy the whole /home template in. Phase 8's seeded
# clay user lives at /home/clay (root-owned in the image; rc.boot re-assigns
# it to uid/gid 1000 at boot).
if [ -d "$project_root/rootfs/home" ]; then
    cp -a "$project_root/rootfs/home/." "$stage/home/"
fi

# --- man-db index (mandoc) -----------------------------------------------------
# Apropos/whatis read mandoc.db from each man dir; the db must be built over the
# FINAL union tree (per-package dbs would embed build-time paths). makewhatis is
# a symlink to mandoc; run it inside the chroot against the staged /usr/share/man.
if [ -x "$stage/usr/sbin/makewhatis" ] && [ -d "$stage/usr/share/man" ]; then
    echo "== building mandoc.db over union man tree =="
    if ! clay_run 'cd /build && ./inst-stage/usr/sbin/makewhatis ./inst-stage/usr/share/man > makewhatis.log 2>&1'; then
        echo "FAIL mkunion: makewhatis indexing failed" >&2
        cat "$native_dir/makewhatis.log" >&2
        exit 1
    fi
fi

# --- UTF-8 locale (glibc) ------------------------------------------------------
# CLAY ships glibc's locale *source* data (/usr/share/i18n) but no compiled
# locale, so /usr/lib/locale is empty and setlocale() can only ever return the
# built-in "C" locale. That is not a cosmetic gap: a graphical session needs a
# real UTF-8 locale. foot refuses to start without one --
#   err: main.c:519: 'C' is not a UTF-8 locale, and failed to find a fallback
# -- and the same applies to any client that converts between UTF-8 and wide
# chars, i.e. all of pango/cairo's text handling.
#
# Compiled here rather than at boot: localedef takes seconds, and a distro image
# is expected to have its locales baked in. --prefix redirects the output tree
# so this writes into the staging root instead of the build chroot's own /usr.
# en_US.UTF-8 is the near-universal desktop default and is what xkbcommon looks
# for when resolving a Compose (dead-key) table.
for loc in en_US.UTF-8 C.UTF-8; do
    if [ -x "$stage/usr/bin/localedef" ] && [ -d "$stage/usr/share/i18n/locales" ]; then
        echo "== generating locale $loc =="
        charmap=${loc#*.}; [ "$charmap" = "$loc" ] && charmap=UTF-8
        src=${loc%%.*}
        # localedef writes to glibc's compiled-in LOCALEDIR, which for CLAY is
        # $libdir/locale = /usr/lib64/locale (merged-usr, libdir=/usr/lib64).
        # The directory is not shipped by any package, so create it or
        # localedef fails with "cannot create temporary file".
        mkdir -p "$stage/usr/lib64/locale"
        if ! clay_run "cd /build && ./inst-stage/usr/bin/localedef \
                --prefix=/build/inst-stage \
                -i '$src' -f '$charmap' '$loc' > localedef-$loc.log 2>&1"; then
            echo "FAIL mkunion: localedef $loc failed" >&2
            cat "$native_dir/localedef-$loc.log" >&2
            exit 1
        fi
    fi
done

# --- Phase 14 D-Bus: the bus configuration is site policy ---------------------
# dbus-broker-launch reads dbus-daemon-format XML, and the *policy* inside it is
# exactly the kind of thing that must not live in a relocatable package: it is
# what decides who may talk to the bus. So it ships from rootfs/ like rc.boot,
# and lands where the launcher's default search looks for it.
if [ -d "$project_root/rootfs/usr/share/dbus-1" ]; then
    mkdir -p "$stage/usr/share/dbus-1"
    cp -f "$project_root/rootfs/usr/share/dbus-1/"*.conf "$stage/usr/share/dbus-1/"
    chmod 644 "$stage/usr/share/dbus-1/"*.conf
fi

# --- size + partitioning + GRUB (Phase 7: GPT + BIOS/UEFI dual-boot) --------------------
# Strategy: build ESP and root filesystems as separate files, then combine
# into final GPT image. Avoids host loop device dependency.
# Partition layout:
#   /dev/vda1: ESP (FAT32, 200MB) — GRUB EFI + kernels for UEFI boot
#   /dev/vda2: Root (ext4, rest)   — CLAY rootfs with clay-init
used_mb=$(du -sm "$stage" | awk '{print $1}')
esp_mb=200
overhead_mb=512
size_mb=$(( used_mb + esp_mb + overhead_mb ))
echo "staging: ${used_mb}MiB + ESP ${esp_mb}MiB -> image ${size_mb}MiB"

# --- Build root filesystem (ext4) ---
root_fs="$native_dir/rootfs.ext4"
# Root partition size in MiB: total - ESP - 1MiB (GPT header) - alignment
# Image: size_mb MiB, ESP: esp_mb MiB at 1MiB offset
# Root starts at (1 + esp_mb) MiB, so root_size = size_mb - 1 - esp_mb
# Reduce by 2MiB to account for filesystem metadata overhead
root_size_mb=$(( size_mb - 1 - esp_mb - 2 ))
echo "rootfs size: ${root_size_mb}MiB"
rm -f "$root_fs"
clay_run 'export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    mke2fs -q -t ext4 -L CLAYROOT -d /build/inst-stage /build/rootfs.ext4 '"$root_size_mb"'M' \
    | tail -3

# --- Build ESP filesystem (FAT32) ---
esp_fs="$native_dir/esp.fat32"
esp_sectors=$(( esp_mb * 1024 * 1024 / 512 ))  # 200MiB = 409600 sectors
rm -f "$esp_fs"
# Create FAT32 image (-C creates the file)
mkfs.fat -C -F32 -n ESP -S 512 -s 1 "$esp_fs" $esp_sectors >/dev/null

# Create EFI directory structure and install GRUB UEFI using mtools (no loop
# needed). mtools does NOT create parent dirs: phase 7's mcopy here raced on
# a non-existent /EFI/BOOT and was swallowed by `|| true`; mmd first, so the
# removable-media layout /EFI/BOOT/BOOTX64.EFI really lands on the ESP.
mmd -i "$esp_fs" ::/EFI 2>/dev/null || true
mmd -i "$esp_fs" ::/EFI/BOOT 2>/dev/null || true
mcopy -i "$esp_fs" -s "$stage/usr/lib/grub/x86_64-efi" "::/EFI/BOOT"
# 'make install' ships GRUB modules but NOT the .efi app: grub-install
# synthesizes it on the target, which needs a block device (blocked here —
# no loop). grub-mkimage is host-safe (no device: it embeds the needed
# modules into the app itself). Build BOOTX64.EFI, then copy it onto the
# ESP at the removable-media path the firmware probes first.
if ! clay_run 'cd /build \
        && ./inst-stage/usr/bin/grub-mkimage -d ./inst-stage/usr/lib/grub/x86_64-efi \
           -O x86_64-efi -o ./esp-bootx64.efi -p /EFI/BOOT \
           normal linux linux16 loadenv configfile search search_fs_uuid \
           test sleep echo cat ls reboot halt part_gpt part_msdos fat ext2 \
           serial terminal terminfo > esp-mkimage.log 2>&1'; then
    echo "FAIL mkunion: grub-mkimage (UEFI app) failed — see esp-mkimage.log" >&2
    exit 1
fi
mcopy -i "$esp_fs" "$native_dir/esp-bootx64.efi" "::/EFI/BOOT/BOOTX64.EFI"
# Copy kernel + initramfs to ESP for UEFI direct boot
mcopy -i "$esp_fs" "$native_dir/bzImage" "::/vmlinuz" 2>/dev/null || true
mcopy -i "$esp_fs" "$native_dir/initramfs.cpio.gz" "::/initramfs.cpio.gz" 2>/dev/null || true

# Deterministic GRUB config for the removable-media path (/EFI/BOOT/grub.cfg).
# Phase 7 shipped grub-mkconfig, but mkconfig requires root + /etc/grub.d
# templates the stage lacks; a static cfg matching the ACTUAL image layout
# (kernels+initramfs on the ESP, root on vda2) is truthful and reproducible.
# Explicit (hd0,gpt1) paths keep it correct whether GRUB loads the ESP-local
# copy or the rootfs /boot/grub/grub.cfg.
mkcfg="$native_dir/esp-grub.cfg"
cat > "$mkcfg" <<'GRUB_CFG'
set timeout=5
set default=0
set root='hd0,gpt1'
# console stays on the serial line (QEMU -serial); put GRUB there too
serial --unit=0 --speed=115200
terminal_input serial
terminal_output serial
menuentry "CLAY Linux" {
    linux (hd0,gpt1)/vmlinuz root=/dev/vda2 console=ttyS0 panic=-1
    initrd (hd0,gpt1)/initramfs.cpio.gz
}
GRUB_CFG
mcopy -i "$esp_fs" "$mkcfg" "::/EFI/BOOT/"
mmove -i "$esp_fs" "::/EFI/BOOT/esp-grub.cfg" "::/EFI/BOOT/grub.cfg"
mkdir -p "$stage/boot/grub"
cp -f "$mkcfg" "$stage/boot/grub/grub.cfg"

# --- Build final GPT image by combining partition images ---
rm -f "$img"
truncate -s "${size_mb}M" "$img"

# Partition with GPT using sfdisk
sfdisk "$img" <<SFDISK_SCRIPT
label: gpt
unit: sectors
sector-size: 512

1 : start=2048, size=${esp_sectors}, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI System Partition"
2 : type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="CLAY Root"
SFDISK_SCRIPT

# Write ESP partition (starts at sector 2048 = 1MiB offset)
esp_offset=$(( 2048 * 512 ))  # 1MiB
dd if="$esp_fs" of="$img" bs=512 seek=2048 conv=notrunc status=none

# Write root partition (starts after ESP)
root_start=$(( 2048 + esp_sectors ))
dd if="$root_fs" of="$img" bs=512 seek=$root_start conv=notrunc status=none

# Install GRUB BIOS (i386-pc) to MBR of the final image
# KNOWN LIMITATION (Phase 7): grub-install --target=i386-pc wants a real
# block device (it opens /dev/sdb1 for the BIOS boot partition) and this
# container has no loop support (CONFIG_BLK_DEV_LOOP=m, no CAP_SYS_MODULE),
# so MBR boot code cannot be written here. The image is UEFI-bootable and
# QEMU boots it via -kernel/-initrd; BIOS/MBR boot stays a documented gap.
# The failure is non-fatal ON PURPOSE: the partition images already landed
# in $img (dd above), and we still want grub-mkconfig to produce the UEFI
# boot's grub.cfg further down.
if ! "$stage/usr/sbin/grub-install" \
    --target=i386-pc \
    --boot-directory="$stage/boot" \
    --no-nvram \
    "$img" 2>&1 | tail -3; then
    echo "WARN: BIOS grub-install failed (no loop device; documented Phase 7 limitation)" >&2
fi

# Generate grub.cfg in staging tree
# (REPLACED by the deterministic ESP grub.cfg above: grub-mkconfig needs root
# and /etc/grub.d templates that this stage doesn't carry.)

# Cleanup temp files
rm -f "$root_fs" "$esp_fs"

# --- verify the image ---------------------------------------------------------------
ls -la "$img"
echo "PASS: disk image built: $img (GPT: ESP + Root; GRUB UEFI on ESP; BIOS/MBR blocked - no loop device)"
echo "Boot it: bash scripts/run-qemu.sh --installed"
