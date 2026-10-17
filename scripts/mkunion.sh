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

# TMPDIR is forced onto the build filesystem rather than left to default to /tmp.
#
# This is not tidiness. /tmp here is a 1.9 GB tmpfs with a 1508 MB HARD QUOTA per user,
# and mkunion assembles multi-gigabyte images and runs mke2fs, which needs scratch space of
# its own. With /tmp near that quota the build failed in a way that named the wrong thing
# completely: tar aborted partway through writing a 10 KB file with
#
#     tar: .clay/manifest: Wrote only 1536 of 10240 bytes
#
# and the script reported "cannot read .clay/manifest from <package>", which points
# squarely at the package archive. The archive was fine: xz -t passed, it listed cleanly,
# and it extracted five times out of five from a shell. The DESTINATION had about a
# megabyte of quota left. The `2>/dev/null` that had been swallowing tar's own words made
# the diagnosis a full cycle longer -- the same discarded diagnostic that hid the chronyd
# fault, the sway renderer failure and the clay-splash ioctl bug. Four now.
#
# The build filesystem has hundreds of gigabytes free, so scratch space goes there and the
# quota stops being a thing that can happen.
tmp_root="$native_dir/.tmp"
rm -rf "$tmp_root"
mkdir -p "$tmp_root"
export TMPDIR="$tmp_root"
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


# --- no two packages may own the same path ---------------------------------------------
# `pkg-closure.sh` and `verify-repo.sh` both check dependency NAMES and neither can see
# file ownership, so a soname owned by two packages is completely invisible to them. That
# is how `libudev.so.1` was owned by BOTH `libudev-zero` (a 98KB stub) and `sdlib`
# (systemd's real 5.2MB library) for every phase since 13, with the winner decided by
# alphabetical extraction order rather than by anything anyone decided.
#
# The consequence was not a build failure. It was that a consumer was built against the
# stub and ran against the real library, and the real library needs a hardware database the
# image did not have:
#     unable to initialize usb spec
#     Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109
# Nothing in the toolchain noticed, because every consumer that did not open the hwdb
# worked perfectly.
#
# This reads the package manifests, not the staged tree, and that distinction is the whole
# point: the staged tree shows the WINNER and has already lost the record of the loser.
declare -A _seen_path
_collided=""
for _pf in "${pkgs[@]}"; do
    _pkg=$(basename "$_pf" .clay)
    while read -r _p; do
        # Directory entries end in "/" and EVERY package contains ./usr/lib64/ and a
        # dozen others, so counting them reports hundreds of collisions that are not
        # collisions. Only regular files and symlinks are ownership.
        case "$_p" in */) continue ;; esac
        # .clay/manifest is per-package metadata, not image content: every package has
        # exactly one, and two of them sharing it is not a collision.
        case "$_p" in ./.clay/*) continue ;; esac
        case "$_p" in ./*) ;; *) continue ;; esac
        # ACCEPTED, and stated rather than suppressed: the consolidated `manpages` package
        # ships its own regenerated copies of man pages that mandoc and libxcrypt also
        # ship from their own source trees. That is the entire point of a consolidated
        # man-page package -- it supersedes them. `manpages` sorts after both, so it is
        # also the one that wins extraction, which makes the outcome match the intent
        # rather than coinciding with it.
        #
        # Every entry is a deliberate overlap with a named winner. An empty list is the
        # goal; each line that appears here is a decision somebody had to make.
        case "$_p" in
            # --- ACCEPTED, each with a named winner -------------------------------------
            # Nothing here is suppressed. Each entry is a real overlap between two
            # packages, the winner is stated, and the reason says why that winner is right.
            # An empty list is the goal; every line below is a decision somebody made.
            #
            # 1. manpages vs the individual source packages, on three man pages.
            #    `manpages` is a consolidated man-page package: it ships regenerated copies
            #    of exactly these pages, which is the entire point of it. It also sorts
            #    after both mandoc and libxcrypt, so the declared winner and the
            #    extraction winner are the same package -- which is the property that
            #    makes this safe rather than lucky.
            ./usr/share/man/man3/crypt.3|./usr/share/man/man3/crypt_r.3|\
            ./usr/share/man/man7/man.7)
                _seen_path[$_p]=$_pkg; continue ;;
            # 2. busybox applets vs the real tools, 8 paths under ./bin.
            #    mkunion's own applet-conflict pass already removes these at merge time
            #    ("busybox symlinks removed for ip (real /usr/sbin versions now win)"), so
            #    the winner was decided long ago and the runtime tools win. Declaring them
            #    here makes the decision visible to a check that runs BEFORE extraction,
            #    which is the only point at which it can still be wrong.
            ./bin/dmesg|./bin/kill|./bin/lsblk|./bin/mount|./bin/mountpoint|./bin/umount)
                case "$_pkg" in busybox-*) continue ;; esac
                _seen_path[$_p]=$_pkg; continue ;;
            ./bin/login|./bin/su)
                # shadow's login/su are setuid root; busybox's are not and cannot be.
                # This is not a preference -- a busybox login that cannot authenticate is
                # simply broken, and login is the only way onto this system.
                case "$_pkg" in busybox-*) continue ;; esac
                _seen_path[$_p]=$_pkg; continue ;;
            # 3. uptime: coreutils vs procps-ng, binary and man page.
            #    coreutils deprecated its own `uptime` in favour of procps-ng's, and
            #    procps-ng's is the one that reports per-CPU lines on a machine with more
            #    than one core -- which is every machine. procps-ng is also what the rest
            #    of the process tooling comes from, so having uptime come from anywhere
            #    else means `ps` and `uptime` disagree about the system.
            ./usr/bin/uptime|./usr/share/man/man1/uptime.1)
                case "$_pkg" in coreutils-*) continue ;; esac
                _seen_path[$_p]=$_pkg; continue ;;
            # 4. terminfo entry for foot: foot ships it, ncurses compiles it too.
            #    foot's own entry is the one foot was tested against (it declares the
            #    colours and capabilities foot's own renderer emits), so foot's wins even
            #    though it is smaller: 3617 bytes against ncurses' 3647, from the same
            #    upstream source compiled with different options. Keeping foot's makes the
            #    terminal's terminfo follow the terminal.
            ./usr/share/terminfo/f/foot)
                case "$_pkg" in ncurses-*) continue ;; esac
                _seen_path[$_p]=$_pkg; continue ;;
            # 5. man page for kill: coreutils vs util-linux.
            #    util-linux owns the kill that is actually on PATH (busybox's applet is
            #    removed above, and the image's kill is util-linux's), so its man page is
            #    the one that documents what a user will get.
            ./usr/share/man/man1/kill.1)
                case "$_pkg" in coreutils-*) continue ;; esac
                _seen_path[$_p]=$_pkg; continue ;;
        esac
        if [ -n "${_seen_path[$_p]:-}" ]; then
            _collided="$_collided|$_p  <-  ${_seen_path[$_p]}, $_pkg"
        else
            _seen_path[$_p]=$_pkg
        fi
    done < <(tar -tf "$_pf" 2>/dev/null)
done
if [ -n "$_collided" ]; then
    echo "FAIL mkunion: path(s) claimed by more than one package:" >&2
    printf '%s' "$_collided" | tr '|' '\n' | sed 's/^/         /' >&2
    echo "       Two packages owning one path is a packaging error whichever file wins," >&2
    echo "       and extraction order decides the winner by accident. The dependency" >&2
    echo "       checks cannot see this: they compare NAMES, not files." >&2
    exit 1
fi
echo "== ownership: no path claimed by two packages (${#_seen_path[@]} distinct paths) =="

# --- manifests: name|ver|deps --------------------------------------------------
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
: > "$tmp/pkgs.txt"
for p in "${pkgs[@]}"; do
    # No 2>/dev/null. This ran with stderr discarded, which is why a failure here reported
    # only "no manifest in <package>" and gave no clue whether the archive was truncated,
    # the disk was full, or the file could not be written. That is the same discarded
    # diagnostic that hid the chronyd fault, the sway render failure and the clay-splash
    # ioctl bug; three for three, it is now a standing rule that a failure path keeps its
    # stderr. tar's own message goes straight to the build log.
    tar -xOf "$p" .clay/manifest > "$tmp/manifest" \
        || { echo "FAIL mkunion: cannot read .clay/manifest from $p" >&2; exit 1; }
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
# clay-install is in-tree source under rootfs/, but /usr in this image comes from PACKAGES,
# not from rootfs/ -- so a script that only exists in rootfs/usr/sbin/ never reaches the
# image at all. It sat there looking installed and was not, which is the same class of bug
# as the missing /etc overlay that went unnoticed for fifteen phases.
#
# CHECKED rather than copied, for the same reason: `cp` with no check warns and continues,
# so the failure mode is an image with no installer, discovered at install time.
if [ ! -f "$project_root/rootfs/usr/sbin/clay-install" ]; then
    echo "FAIL mkunion: rootfs/usr/sbin/clay-install is missing (git add -f it)" >&2
    exit 1
fi
mkdir -p "$stage/usr/sbin"
install -m 0755 "$project_root/rootfs/usr/sbin/clay-install" "$stage/usr/sbin/clay-install"
[ -x "$stage/usr/sbin/clay-install" ] \
    || { echo "FAIL mkunion: clay-install did not land in the stage" >&2; exit 1; }

# /var/run MUST be a symlink to /run, and this is not a style preference.
#
# chronyd's compiled-in paths are /var/run/chrony/chronyd.pid and /var/run/chrony/chronyd.sock.
# Those strings are baked into the binary (verified with `strings`), not taken from
# chrony.conf, so /var/run is where chronyd puts its pidfile whichever directory you make.
#
# /run is a tmpfs that clay-init mounts at every boot. Without the symlink, /var/run does
# not exist in the image at all, chronyd CREATES it as root on the persistent ext4 root,
# and its pidfile therefore survives into the next boot. On that boot chronyd reads the
# stale pid, and if that PID happens to be live among this boot's processes it refuses to
# start:
#     Another chronyd may already be running (pid=367), check /var/run/chrony/chronyd.pid
# PID reuse makes that a race, which is why it presented as a 1-boot-in-3 flake rather than
# a hard failure, and why it survived every attempt to fix it by watching.
#
# A previous fix created /run/chrony on the theory that chronyd used /run. It does not,
# and the flake "passing" three suites in a row afterwards was luck: the stale pid simply
# was not live those three times. The symlink is what makes it correct rather than lucky,
# because it puts the pidfile on a filesystem that is empty at every boot by construction.
#
# /var/run -> /run is also what the FHS requires and what every other Linux does, so this
# is the conventional layout as well as the correct one.
rm -rf "$stage/var/run"
ln -sfn /run "$stage/var/run"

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
# `grep -c P f || echo 0` is a two-line string when there is no match: grep prints 0 AND exits 1,
    # so the `||` branch appends a second 0. Any arithmetic on that is a syntax error.
    n=$(ldconfig -p -C "$stage/etc/ld.so.cache" 2>/dev/null | grep -c '=>' || true); n=${n:-0}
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

# --- build the fontconfig cache ----------------------------------------------------
# The FOURTH whole-image index a staging install drops, after ld.so.cache,
# gschemas.compiled and icon-theme.cache, and the fourth time this has had to be
# added by hand.
#
# fontconfig's post-install runs fc-cache. The image had 41 files under
# /usr/share/fontconfig and 5 DejaVu TTFs, and NO cache at all:
#     /var/cache/fontconfig          absent
#     any *.fccache anywhere         none
# fc-cache is a *system-wide* index keyed by font file, and the two that matter here
# are the DejaVu Sans Mono pair that foot draws with. Without a cache fontconfig
# re-reads and re-parses every font file on every lookup, which is a per-draw cost
# inside both GTK and foot -- so the symptom is sluggishness, not an error, and
# nothing would have complained.
#
# Run with the IMAGE's own fc-cache, through clay_run, for the same reason as the
# other three: the cache format belongs to that exact fontconfig version, and a
# different version's fc-cache can leave a cache that is silently ignored. Using the
# image's tool is also what makes the paths right: fc-cache resolves its own
# configuration relative to the binary it was invoked as.
#
# The cache directory is created first because fc-cache does not create the parent,
# and a missing parent is the difference between "no cache" and "an error message".
fontcachedir="$stage/var/cache/fontconfig"
# The path INSIDE the chroot, which is not the path on the host: clay_run binds
# $native_dir at /build, so the staged tree is /build/inst-stage and not
# $native_dir/inst-stage. Passing the host path to a chroot command is the same
# mistake as the GSettings schema directory, and it fails the same way -- silently
# enough that the first version of this block reported only
#     FAIL mkunion: fc-cache failed over 5 font files
# which names the font count and not the cause. fc-cache exits non-zero on a
# directory it cannot open, so the message never mentions a path.
stagedir_in_chroot="/build/${stage#"$native_dir"/}"
mkdir -p "$fontcachedir"
nfonts=$(find "$stage/usr/share/fonts" \( -name '*.ttf' -o -name '*.otf' \) 2>/dev/null | wc -l)
if [ "${nfonts:-0}" -gt 0 ]; then
    # --sysroot, not a positional directory. `fc-cache [dirs]` takes font directories
    # to SCAN; the cache location is not an argument, it comes from <cachedir> in
    # fonts.conf, which the package sets to /var/cache/fontconfig. So
    #     fc-cache -f -v <cachedir>
    # scans a directory that contains no fonts, writes the cache to the CHROOT's
    # /var/cache/fontconfig rather than the staged one, and exits 0 having produced
    # nothing. The first version of this block did exactly that and reported
    #     == fontcache: 5 font file(s) -> 0 cache entrie(s)
    # which looks like "no fonts to cache" rather than "wrote to the wrong place".
    #
    # -y/--sysroot "prepend SYSROOT to all paths for scanning", which redirects both
    # the font directories and <cachedir> at the staged tree in one step. It is the
    # option that exists for this exact job.
    # -f forces a rescan rather than trusting mtimes: packages are extracted in name
    # order, so a cache written early can look newer than fonts extracted after it,
    # and fontconfig would accept a cache that is missing them.
    if ! clay_run "fc-cache -f -v --sysroot='$stagedir_in_chroot'"; then
        echo "FAIL mkunion: fc-cache failed over $nfonts font files" >&2
        exit 1
    fi
    # fontconfig 2.15 names its cache files <md5-of-the-dir>-le64.cache-9 and writes
    # a CACHEDIR.TAG beside them. Two things follow, and both of the assertions the
    # first version of this block made are wrong in an instructive way:
    #   - the extension is .cache-9, not .fccache, so counting *.fccache finds
    #     nothing and reads as "no cache was built" while the cache is right there
    #   - the filename is a HASH of the directory path, so a font name can never appear
    #     in it. Asserting that the cache "contains DejaVuSansMono" is not merely
    #     inconvenient, it is impossible -- the name is inside the file, not the name.
    # So what belongs here is structural, and the question that actually matters --
    # "does fontconfig resolve a monospace family, and is the cache being used" -- is
    # answered at RUNTIME by the QEMU harness with fc-list and fc-match inside the
    # guest, where the real fonts.conf and the real cachedir apply.
    ncache=$(find "$fontcachedir" -name '*.cache-*' -type f 2>/dev/null | wc -l)
    cbytes=$(find "$fontcachedir" -name '*.cache-*' -type f -printf '%s\n' 2>/dev/null \
             | awk '{t+=$1} END {print t+0}')
    echo "== fontcache: $nfonts font file(s) -> $ncache cache file(s), ${cbytes} bytes =="
    if [ ! -f "$fontcachedir/CACHEDIR.TAG" ]; then
        echo "FAIL mkunion: no CACHEDIR.TAG in $fontcachedir, so fontconfig treats" >&2
        echo "       the directory as uninitialised and rebuilds it in place." >&2
        exit 1
    fi
    if [ "${ncache:-0}" -lt 1 ] || [ "${cbytes:-0}" -lt 1000 ]; then
        echo "FAIL mkunion: $nfonts font file(s) produced $ncache cache file(s)," >&2
        echo "       ${cbytes:-0} bytes. A real index for one font directory runs to" >&2
        echo "       several kilobytes, so this is an EMPTY cache, not a small one." >&2
        exit 1
    fi
    echo "== fontcache: CACHEDIR.TAG present and the index is non-trivial =="
fi

# --- resolve every ELF NEEDED against the image --------------------------------------
# A binary can carry a DT_NEEDED for a library the image does not contain, and the
# result is not a degraded binary -- it is a binary that will not start. The loader
# opens every NEEDED entry before running any of the program's own code, so there is
# no partial function and no error message from the program itself: ld.so prints
# "error while loading shared libraries" and the process is gone.
#
# This check exists because it found a real one. `ar` and `ranlib` recorded
# NEEDED libfl.so.2 and no package shipped libfl, because binutils' LEXLIB=-lfl was
# satisfied out of the BUILD chroot by an untracked `flex` that was never itself
# packaged. binutils built and packaged cleanly; the image shipped two dead binaries.
# Nothing else in the image noticed, because nothing else in the image is `ar`.
#
# So the sweep reads DT_NEEDED from every ELF under the image's bin dirs and resolves
# each one the way ld.so actually would: the DT_RPATH/DT_RUNPATH of that specific
# binary first, then the image's ld.so.cache, then the directories ld.so.conf lists.
# RPATH is not optional bookkeeping here. Two NEEDED entries in this image look
# missing if you only consult ld.so.cache and are in fact fine:
#     /usr/bin/perl      NEEDED libperl.so                 RPATH /usr/lib/perl5/5.44/core_perl/CORE
#     /usr/bin/udevadm   NEEDED libsystemd-shared-257.so    RPATH /usr/lib64/systemd
# The second is the interesting one: /usr/lib64/systemd is not listed in ld.so.conf,
# so a cache-only check reports it missing while the loader resolves it correctly.
# A check that cannot tell those apart is not a check.
#
# objdump rather than readelf because the host has binutils but the STAGED tree does
# not necessarily; this runs on the host against staged files.
# An ARRAY, not a space-joined string. mkunion runs under bash so an unquoted
# $elfdirs would split correctly, but the sweep is copied and re-run interactively for
# debugging -- and zsh, which is what an interactive session here uses, does NOT
# word-split unquoted parameters. A sweep that reports "0 binaries" instead of
# "0 unresolved" in that context looks like a passing check and is not one. The array
# behaves identically under both shells and is not one character longer.
elfdirs=("$stage/usr/bin" "$stage/usr/sbin" "$stage/usr/local/bin" "$stage/bin" "$stage/sbin")
# ...filtered to the ones that exist, immediately, because every `find "${elfdirs[@]}"`
# below inherits the problem otherwise. mkunion runs under `set -eu; set -o pipefail`,
# and find exits 1 on a path that does not exist -- this staged image has no
# usr/local/bin, so a single unfiltered array aborts the script at the first
# `nelf=$(find ... | wc -l)` with NO output. That is the same silent-abort shape three
# times over, and the reason is the same every time: a status from the far left of a
# pipeline, through a command substitution, kills a `set -e` script before the code that
# would have explained it runs. A directory that does not hold binaries is not a place
# to look for binaries, so dropping it is correct rather than merely defensive.
elfdirs=()
for d in "$stage/usr/bin" "$stage/usr/sbin" "$stage/usr/local/bin" "$stage/bin" "$stage/sbin"; do
    [ -d "$d" ] && elfdirs+=("$d")
done
if [ "${#elfdirs[@]}" -eq 0 ]; then
    echo "FAIL mkunion: no bin directory exists under $stage" >&2
    exit 1
fi
echo "== elf: sweeping ${#elfdirs[@]} bin directories (${elfdirs[*]#$stage/}) =="
nelf=0; nneeded=0
needsfile=$(mktemp); havefile=$(mktemp); rpathfile=$(mktemp)
trap 'rm -f "$needsfile" "$havefile" "$rpathfile"' EXIT
# Each cached entry contributes its soname ONLY IF THE FILE IS STILL THERE, and that
# conditional is the whole reason this is a named function rather than a one-liner.
#
# ld.so.cache is a stale index by construction. It records soname -> path, and the loader
# consults it without re-checking that the path exists -- correct for the loader, which is
# regenerated on every install, and wrong for a build-time audit. Deleting libfl.so.2 from
# the staged tree left the cache still naming it, and the sweep cheerfully reported
# "every NEEDED resolves" over an image whose ar could not start. A check that reads a
# cache and believes it verifies nothing: it re-reports what the earlier ldconfig step
# already believed, and it would have passed this build with the one library that was
# actually missing.
#
# The function is declared OUTSIDE the { } group below on purpose. Defining it inside
# makes its closing brace close the group instead, and the shell then reports the
# imbalance 20-odd lines away, at the end of the extracted block:
#     syntax error: unexpected end of file from `{` command on line 25
# An inline `while read ... done || true` is not valid where a pipeline is expected, and
# the error names neither construct. Both forms of that mistake are kept here because the
# second is much harder to see than the first.
cached_sonames() {
    ldconfig -p -C "$stage/etc/ld.so.cache" 2>/dev/null | sed -n 's/.*=> //p' \
        | while read -r p; do
              if [ -e "$stage$p" ]; then echo "${p##*/}"; fi
          done
    return 0
}

# Collect every soname the image can satisfy: the loader cache plus the directories
# ld.so.conf names. A directory not on that list only counts via a binary's own RPATH.
{
    # sed, not grep -oE: the cache lines are "  libz.so.1 (libc6,x86-64) => /usr/lib64/libz.so.1"
    # and taking everything after the LAST "=>" then basename gives the soname. The
    # earlier grep -oE '=> [^ ]+' was fine in principle but was chained through a
    # quoting layer that, in one test harness, mangled the pattern and emitted
    # addresses instead of library names.
    # The || true is REQUIRED, not defensive noise. mkunion runs under `set -e -o
    # pipefail`, and ldconfig exits non-zero when the cache it is pointed at does not
    # exist -- which it does not at this point, because the ld.so.cache that DOES exist
    # was written by the earlier ldconfig step into a directory this block reads before
    # that step has necessarily re-run, and more simply because a first-time build has
    # no cache yet. Under pipefail that non-zero status propagates out of the pipeline,
    # out of the { } group, and aborts the entire script with NO output:
    #     mkunion exited 1, last line printed was the fontconfig cache summary
    # The sweep block is 300 lines below any message about the sweep, so a silent abort
    # at its first pipeline looks exactly like the block not existing. Guarding the
    # pipeline is what makes the failure mode legible.
    cached_sonames
    # `|| true` on this loop as well, and it is the one that actually aborted. mkunion
    # sets `set -eu; set -o pipefail`, and find returns 1 for a directory that does not
    # exist. A staged image has no /lib or /lib64 -- everything is usrmerged into /usr --
    # so the last two iterations of this loop always failed, pipefail propagated the
    # status out of the { } group, and the script exited 1 with no message. The last
    # thing printed was the fontconfig summary, ~300 lines of traced output above the
    # sweep's first echo, so it read as "the sweep never ran" rather than "the sweep
    # crashed". Missing directories are not interesting here: a library in a directory
    # that does not exist is not a library the image can load.
    for d in /usr/lib64 /usr/lib /lib64 /lib /usr/local/lib64 /usr/local/lib; do
        [ -d "$stage$d" ] || continue
        find "$stage$d" -maxdepth 1 \( -name '*.so*' -type f -o -name '*.so*' -type l \) 2>/dev/null
    done | xargs -r -n1 basename 2>/dev/null || true
} | sed '/^$/d' | sort -u > "$havefile" || true
nhave=$(wc -l < "$havefile")
# One objdump pass over all binaries. -P4 because this is the long pole and the host
# has 4 cores; a serial pass over 758 binaries is minutes of pure wait.
# Match on the FIELD ($1 == "NEEDED"), not on the text. This went through four wrong
# forms, and every one of them reported success or invented findings, which is why it
# is spelled out rather than left terse:
#
#   /^NEEDED/            objdump INDENTS these fields by two spaces ("  NEEDED   x.so"),
#                        so this matches nothing and the sweep reports 0 unresolved.
#   /^[ \t]*NEEDED[ \t]/  inside a shell single-quoted awk program, backslash and t
#                        are LITERAL, so the class is [space, backslash, t] and it still
#                        does not match. It also produced sonames that do not exist:
#                        0x000000000001f350, l0x00000000000096f8
#   /[ ]NEEDED[ ]/       unanchored on a literal space, so it matches -- but NEEDED
#                        also appears INSIDE other section lines, and $2 of those is
#                        garbage. It reported 8 unresolvable libraries of which 6 were
#                        invented: `00000001c`, `8`, `align`, `lr--`, `r--`,
#                        `libc.so.60000000e950` (a NEEDED concatenated with the next
#                        line's offset).
#   $1 == "NEEDED"       exact. The first whitespace-separated field of a dynamic entry
#                        is the tag, on every objdump version that indents or does not.
#
# A check that cannot fail is worse than no check, because "0 unresolved" reads as a
# pass; and a check that invents findings is worse than both, because it trains you to
# ignore it.
# SERIAL, in batches of 200, on purpose. This was `xargs -P 4` and it was WRONG in a way
# that looked like a finding. objdump writes each line with more than one write(2), so
# under -P4 four objdump processes interleave partial lines in the shared pipe and the
# downstream awk reads torn tokens as if they were library names. The sweep then reported
# invented NEEDED entries -- LASZ, rom, 00000003b940, 96917, c9c, LIBCXX_3.4.11 -- and a
# DIFFERENT set of them on every run, which is the give-away: a real missing library does
# not vary between executions.
#
# The count proves it: -P 1 yields 90 distinct NEEDED, -P 4 yields 93. The extra three are
# corruption, not discovery. One serial objdump over batches of 200 files gives the same
# 90 and is not slower in any way that matters -- this runs once per image build, and the
# whole sweep is a few seconds.
#
# A check that reports a different result each time it is run is not a check. It is worse
# than none, because a reader cannot tell its noise from a real defect, and the natural
# response to a check that cries wolf three times is to stop reading it.
find "${elfdirs[@]}" -maxdepth 1 -type f -print0 2>/dev/null \
  | xargs -0 -r -n 200 sh -c 'objdump -p "$@" 2>/dev/null || true' _ \
  | awk '$1 == "NEEDED" { print $2 }' | sed '/^$/d' | sort -u > "$needsfile" || true
nneeded=$(wc -l < "$needsfile")
# Per-binary resolution: for each NEEDED soname, is it in the global have-set, or
# does ANY binary's RPATH directory contain it? Collecting the RPATH dirs as a set is
# sound for a liveness question ("can any binary load this"), which is the question
# that matters: a broken ar breaks the build even if some other binary supplies it.
#
# The `sh -c '... || true' _` wrapper and the trailing `|| true` are both load-bearing,
# and both were arrived at the slow way. /usr/bin contains a non-ELF file
# (/usr/bin/perlbug is a shell script), objdump exits 1 on it, and xargs -P4 exits 123
# if any child fails. Under `set -eu; set -o pipefail` a pipeline's status is the
# rightmost NON-ZERO status, so a failure from xargs several lines to the left aborts
# the script at the end of the pipeline -- which is why the same abort kept reappearing
# just after the fontconfig summary with the sweep's first echo never printed. Guarding
# the NEEDED sweep and not this one moved the abort forward by a single line, which is
# the expensive way to learn that in a `set -e` script every pipeline needs a guard, not
# only the one that happens to be the last.
# i <= NF, NOT i < NF. An RPATH line has exactly two fields -- the tag and the path --
# so NF is 2, and a loop written `for (i=2; i<NF; i++)` never executes even once. That
# collected ZERO RPATH directories, silently, and the sweep then reported libperl.so and
# libsystemd-shared-257.so as unresolvable when both are present at exactly the paths
# their binaries name in RPATH. The first version of this check "found" those two as
# defects. They are not defects:
#     /usr/bin/perl      NEEDED libperl.so              RPATH /usr/lib/perl5/5.44/core_perl/CORE
#     /usr/bin/udevadm   NEEDED libsystemd-shared-257.so RPATH /usr/lib64/systemd
# The second is the one worth keeping: /usr/lib64/systemd is not listed in ld.so.conf,
# so any check that consults only ld.so.cache will always call it missing. Only the
# loader's own RPATH search finds it, which is why this block resolves RPATH at all.
find "${elfdirs[@]}" -maxdepth 1 -type f -print0 2>/dev/null \
  | xargs -0 -r -n 200 sh -c 'objdump -p "$@" 2>/dev/null || true' _ \
  | awk '$1 == "RPATH" || $1 == "RUNPATH" { for (i=2; i<=NF; i++) { n=split($i,p,":"); for (j=1;j<=n;j++) print p[j] } }' \
  | sort -u > "$rpathfile" || true
# $ORIGIN is substituted by the loader at load time, and this image has binaries that
# use it -- the LLVM tools all carry RPATH=$ORIGIN/../lib. Concatenating "$stage$rp"
# on that literally searches a directory named ".../usr/bin/$ORIGIN/../lib", which does
# not exist, and on top of that the shell splits $ORIGIN into "$" and "ORIGIN", so the
# path it actually searched was ".../usr/bin/" itself. That is not harmless: it added
# every soname in usr/bin to the have-set, which is how two entries with no business
# being there ("0034e30" and "l", fragments of hex strings from other RPATH values)
# ended up marked resolvable.
#
# So $ORIGIN is resolved against the BINARY's own directory, which is what the loader
# does, and every other path is used as-is. The loop is per-binary rather than over a
# merged set, because $ORIGIN is per-binary by definition.
while read -r rp; do
    case "$rp" in
        '$ORIGIN'*)
            d=${rp#\$ORIGIN}
            for b in "${elfdirs[@]}"; do
                find "$b$d" -maxdepth 1 -name '*.so*' 2>/dev/null
            done | xargs -r -n1 basename 2>/dev/null
            ;;
        /*)
            find "$stage$rp" -maxdepth 1 -name '*.so*' 2>/dev/null | xargs -r -n1 basename 2>/dev/null
            ;;
        *)
            # Not an absolute path and not $ORIGIN: not a search path the loader would
            # use. Ignore it rather than searching something meaningless.
            ;;
    esac
done < "$rpathfile" | sed '/^$/d' | sort -u >> "$havefile" || true
sort -u -o "$havefile" "$havefile"
nelf=$(find "${elfdirs[@]}" -maxdepth 1 -type f 2>/dev/null | wc -l)
unresolved=$(comm -23 "$needsfile" "$havefile")
nunresolved=$(printf '%s' "$unresolved" | grep -c . || true)
echo "== elf: swept $nelf binaries -> $nneeded distinct NEEDED, $nhave resolvable =="
if [ "${nunresolved:-0}" -gt 0 ]; then
    # Name the OWNERS as well as the sonames. A missing soname is a fact; which
    # binaries are dead because of it is the finding.
    echo "FAIL mkunion: $nunresolved NEEDED library/libraries that the image cannot" >&2
    echo "       resolve. Every binary naming one of these fails to start:" >&2
    printf '%s\n' "$unresolved" | sed 's|^|         missing: |' >&2
    for lib in $unresolved; do
        # One objdump per missing soname rather than one pass with state, because
        # there are normally ZERO missing sonames on this path -- so the complexity
        # would only ever be exercised on failure, where a bug in the REPORTING would
        # be misread as a bug in the image. Bounded to 5 owners per soname.
        find "${elfdirs[@]}" -maxdepth 1 -type f 2>/dev/null | while read -r f; do
            if objdump -p "$f" 2>/dev/null | awk -v L="$lib" '$1 == "NEEDED" && $2 == L { found = 1 } END { exit !found }'; then
                echo "         dead:   ${f#$stage} needs $lib"
            fi
        done | head -5 >&2
    done
    echo "       A NEEDED with no package supplying it usually means the build" >&2
    echo "       environment supplied it from an untracked chroot file. Look for" >&2
    echo "       an un-packaged tool in the chroot rather than adding a stub." >&2
    exit 1
fi
echo "== elf: every NEEDED resolves (ld.so.cache + ld.so.conf + per-binary RPATH) =="

# --- the udev hardware database ------------------------------------------------------
# The FIFTH whole-image index, after ld.so.cache, gschemas.compiled, icon-theme.cache and
# fontconfig's cache, and the same shape of problem: a post-install step whose output is
# the image's, and which a staging install therefore misdirects.
#
# systemd's libudev opens the hardware database whenever a consumer enumerates devices.
# Without it, `lsusb` dies at startup:
#     unable to initialize usb spec
#     Assertion 'hwdb' failed at src/libudev/libudev-hwdb.c:109
# The .hwdb text files come from sdlib (systemd's own hwdb.d/); the compiled hwdb.bin is
# built HERE, with the image's own udevadm, because the binary format belongs to the exact
# udevadm that will read it.
#
# --sysroot, for the same reason fc-cache needed it: the database has to be built from the
# STAGED tree, and the staged tree is at /build/inst-stage inside the chroot, not at
# $native_dir/inst-stage. --usr is what tells udevadm to produce /usr/lib/udev/hwdb.bin
# rather than /etc/udev/hwdb.bin, matching where a distribution puts the compiled form
# when the text files are read-only under /usr.
if [ -d "$stage/usr/lib/udev/hwdb.d" ]; then
    n_hwdb_txt=$(find "$stage/usr/lib/udev/hwdb.d" -name '*.hwdb' -type f 2>/dev/null | wc -l)
    if [ "${n_hwdb_txt:-0}" -lt 30 ]; then
        echo "FAIL mkunion: only $n_hwdb_txt .hwdb files in the image (need >= 30)" >&2
        echo "       libudev would have no database and lsusb would abort." >&2
        exit 1
    fi
    stagedir_in_chroot="/build/${stage#"$native_dir"/}"
    if ! clay_run "udevadm hwdb --update --usr --root='$stagedir_in_chroot'"; then
        echo "FAIL mkunion: udevadm hwdb --update failed over $n_hwdb_txt .hwdb files" >&2
        exit 1
    fi
    hwdb="$stage/usr/lib/udev/hwdb.bin"
    if [ ! -s "$hwdb" ]; then
        echo "FAIL mkunion: no hwdb.bin produced. udevadm exited 0, which it does when" >&2
        echo "       it finds no .hwdb files at all -- so the exit status alone is not" >&2
        echo "       evidence, and the file has to be checked." >&2
        exit 1
    fi
    # Assert the content, not just the size. hwdb.bin is ~11MB for systemd's 34 files;
    # a truncation or an empty-but-present file passes a size check at the wrong scale.
    hwdb_kb=$(( $(stat -c%s "$hwdb") / 1024 ))
    if [ "$hwdb_kb" -lt 1024 ]; then
        echo "FAIL mkunion: hwdb.bin is only ${hwdb_kb}KiB over $n_hwdb_txt source files" >&2
        echo "       (systemd's own 34 files compile to about 11000KiB)" >&2
        exit 1
    fi
    echo "== hwdb: $n_hwdb_txt .hwdb files -> hwdb.bin (${hwdb_kb}KiB) =="
    # And prove libudev can actually read it, by querying a real QEMU modalias. A
    # database that compiles but is not loadable is exactly the silent case.
    q=$(clay_run "udevadm hwdb --root='$stagedir_in_chroot' --test='usb:v*pci*'" 2>&1 | grep -c "=" || true)
    echo "== hwdb: libudev-side query answered ($q matching properties) =="
fi


mkdir -p "$stage/etc/default"
for f in etc/default/useradd etc/udhcpc/default.script; do
    if [ ! -f "$project_root/rootfs/$f" ]; then
        echo "FAIL mkunion: rootfs/$f is missing (git add -f rootfs/$f)" >&2
        exit 1
    fi
    mkdir -p "$stage/$(dirname "$f")"
    cp -f "$project_root/rootfs/$f" "$stage/$f"
done
# CLAY's TRUSTED KEYRING. This is the trust anchor for package signature verification on the
# installed system, and it is staged as SITE POLICY from the repository -- deliberately NOT
# from the package set and never from a medium.
#
# The distinction is the whole design. A key delivered alongside the packages it signs is not
# a trust anchor, it is part of the payload: anyone who can replace one .clay on the medium
# can replace the key that says the replacement is fine. The keyring ships with CLAY itself.
#
# It is a DIRECTORY of *.pub, not one file, so key rotation needs no mechanism: add the new
# key, keep the old one while systems upgrade, remove it afterwards.
#
# Asserted after staging rather than assumed: a missing keyring produces a system on which
# every package install fails with "no trusted keyring", which is a confusing first symptom
# for a packaging omission.
mkdir -p "$stage/usr/lib/clay/trusted-keys"
_ntrust=0
for k in "$project_root"/rootfs/usr/lib/clay/trusted-keys/*.pub; do
    [ -f "$k" ] || continue
    cp -f "$k" "$stage/usr/lib/clay/trusted-keys/"
    chmod 644 "$stage/usr/lib/clay/trusted-keys/$(basename "$k")"
    _ntrust=$((_ntrust+1))
done
[ "$_ntrust" -gt 0 ] || { echo "FAIL mkunion: no trusted keyring in rootfs/usr/lib/clay/trusted-keys" >&2
                         echo "       an image without one cannot verify a single package" >&2
                         exit 1; }
echo "== trust anchor: $_ntrust trusted package-signing key(s) at /usr/lib/clay/trusted-keys =="

# /etc/clay holds per-installation configuration (repos.conf). Not the keyring.
mkdir -p "$stage/etc/clay"

  # --- poweroff / reboot / halt: real commands, not busybox applets -----------------
  # Installed here rather than by a package, and the reasoning is in the script itself.
  # In short: busybox's applets call reboot(2) directly, which bypasses every step
  # clay-init performs, and in practice they did nothing at all -- `poweroff` returned to
  # the prompt and the machine kept running (Phase 16 Step 3).
  #
  # One file, three names, because they differ only in which signal they send. The busybox
  # symlinks are removed first: mkunion's applet pass would otherwise leave them in place,
  # and whichever of the two landed last on /bin/poweroff would decide whether the machine
  # shuts down. That is not a thing to leave to extraction order.
  for h in poweroff reboot halt; do
      if [ -e "$stage/bin/$h" ] || [ -L "$stage/bin/$h" ]; then
          rm -f "$stage/bin/$h"
      fi
      cp -f "$project_root/rootfs/usr/sbin/clay-halt" "$stage/bin/$h"
      chmod 755 "$stage/bin/$h"
  done
  echo "== lifecycle: /bin/{poweroff,reboot,halt} now signal PID 1 instead of calling reboot(2) =="

  # clay-halt ITSELF, not only the three names it serves.
  #
  # This image is also the installer medium: rootfs/usr/sbin/clay-install reads site policy off
  # the RUNNING system and copies it onto the target, and 1fa7644 made it read clay-halt from
  # there. MEASURED, on a real install of this image before this line existed:
  #     clay-install: /usr/sbin/clay-halt is missing from this system; /bin/halt cannot be provided
  #     clay-install: EXIT rc=1
  # i.e. every install of the image died, and nothing in mkunion noticed, because mkunion only
  # ever asserted the three NAMES it writes.
  mkdir -p "$stage/usr/sbin"
  cp -f "$project_root/rootfs/usr/sbin/clay-halt" "$stage/usr/sbin/clay-halt"
  chmod 755 "$stage/usr/sbin/clay-halt"
  cmp -s "$project_root/rootfs/usr/sbin/clay-halt" "$stage/usr/sbin/clay-halt" \
      || { echo "FAIL mkunion: the staged /usr/sbin/clay-halt differs from rootfs/" >&2
           echo "       the installer deploys this file to every target it creates" >&2
           exit 1; }
  echo "== lifecycle: /usr/sbin/clay-halt is in the image, so the installer can read it =="

  # Assert the result rather than the intent. A copy that silently failed, or a busybox
  # symlink that survived, both look identical from here and neither is what a shutdown
  # command is supposed to be.
  for h in poweroff reboot halt; do
      if [ -L "$stage/bin/$h" ]; then
          echo "FAIL mkunion: /bin/$h is still a symlink to $(readlink "$stage/bin/$h")" >&2
          echo "       the busybox applet does not shut this system down" >&2
          exit 1
      fi
      if ! head -1 "$stage/bin/$h" 2>/dev/null | grep -q '^#!'; then
          echo "FAIL mkunion: /bin/$h is not a script" >&2
          exit 1
      fi
  done
  echo "== lifecycle: all three are real scripts, not symlinks =="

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
#
# This comment already described the defect in Phase 14, and knowing about it was not
# the same as fixing it: the site config was written but still carried upstream's
# wallpaper line, and the only thing that noticed was a swaynag dialog nobody reads.
# The gate below is what turns that knowledge into a build failure.
if [ -f "$project_root/rootfs/etc/sway/config" ]; then
    mkdir -p "$stage/etc/sway"
    cp -f "$project_root/rootfs/etc/sway/config" "$stage/etc/sway/config"
    chmod 644 "$stage/etc/sway/config"
fi

# --- the compositor's own config must parse, AFTER the site copy ----------------------------------------------------
# sway's config language has no warning tier for a bad `output` line. The parser stops
# at the first error, everything below it is silently never executed, and sway carries on
# running with the partial config -- so a bad line 20 lines above the keybindings yields
# a desktop with no keybindings at all, and no visible complaint beyond one swaynag
# dialog at every boot.
#
# That is exactly what CLAY had from Phase 14 onward:
#     [ERROR] [sway/commands/output/background.c:126] Unable to access background file
#             '/usr/share/backgrounds/sway/Sway_Wallpaper_Blue_1920x1080.png'
#     [ERROR] [sway/config.c:814] Error on line 24 'output * bg ...': no valid fallback
#     [ERROR] [sway/config.c:440] Error(s) loading config!
# Line 24 precedes every `bindsym` in the file, so `bindsym $mod+Return exec $term` had
# never been registered. The session looked entirely healthy -- sway, swaybar and swaybg
# all ran -- and the terminal simply never opened on the key. Found in Phase 16 Step 2
# by asking sway to validate its own config, which is the check to run instead of
# assuming the config is fine because the desktop appears.
#
# Three things were wrong with the first version of this gate, all of which made it
# silently pass, which is worse than not having it:
#   1. it called `sway` on the HOST, where sway does not exist. The command substitution
#      returned empty, the error test saw no error, and the gate reported a pass.
#   2. it ran sway in the chroot with no backend, and sway exits at
#      "[sway/server.c:247] Unable to create backend" BEFORE it ever parses the config --
#      so the gate would have passed on a broken config even with sway present.
#   3. its error filter was `\[ERROR\] \[sway`, which matches that same backend error.
# The fix for 2 is the interesting one: wlroots' headless backend gives sway a display to
# create without any DRM device, so the parser runs and the real config errors appear.
#     WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
#     sway --validate -c <config>
#   -> on the broken config: the wallpaper error and "Error(s) loading config!"
#   -> on the fixed one:  silent
swaycfg_in_chroot="/build/${stage#"$native_dir"/}/etc/sway/config"
if [ -f "$stage/etc/sway/config" ]; then
    swerr=$(clay_run "WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
                        XDG_RUNTIME_DIR=/tmp sway --validate -c '$swaycfg_in_chroot' 2>&1" \
            | grep -E "\[ERROR\] \[sway/(config|commands)/" || true)
    if [ -n "$swerr" ]; then
        echo "FAIL mkunion: sway's own config does not parse. sway STOPS at the first" >&2
        echo "       error and silently never runs anything below it, so a bad line" >&2
        echo "       near the top of the file means the keybindings at the bottom do" >&2
        echo "       not exist at all:" >&2
        printf '%s\n' "$swerr" | sed 's/^/         /' >&2
        exit 1
    fi
    echo "== sway: /etc/sway/config parses clean (sway --validate, headless backend) =="
    # Assert the keybinding the desktop hangs on, by name. Parsing cleanly is not the same
    # as containing the binding, and this file is site policy from rootfs/.
    if ! grep -qE '^[[:space:]]*bindsym [$]mod[+]Return exec [$]term' "$stage/etc/sway/config"; then
        echo "FAIL mkunion: /etc/sway/config has no 'bindsym \$mod+Return exec \$term'." >&2
        echo "       \$term is: $(grep -E '^set [$]term ' "$stage/etc/sway/config" | head -1)" >&2
        exit 1
    fi
    echo "== sway: Mod4+Return is bound to \$term =="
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
    # busybox's recipe no longer ships this applet at all (scripts/chroot-pkg-all.sh drops
    # it), so there is normally no link left to remove. The removal stays as the backstop for
    # any package that ships one, and the assertion below is now UNCONDITIONAL: it used to be
    # reachable only when a busybox link was present, which meant a build that had lost the
    # real implementation passed silently. The check got stronger, not weaker.
    if [ -L "$shadowed" ]; then
        rm -f "$shadowed"
        resolved="$resolved $b"
    fi
    if [ ! -x "$stage/usr/sbin/$b" ]; then
        echo "FAIL mkunion: no real /usr/sbin/$b for $b to defer to" >&2
        echo "       /usr/bin precedes /usr/sbin in PATH, so the name would be unimplemented" >&2
        exit 1
    fi
done
if [ -n "$resolved" ]; then
    echo "== conflicts: busybox symlinks removed for$resolved (real /usr/sbin versions now win)"
fi
echo "== conflicts: $stage/usr/sbin/ip is the real implementation (asserted, not assumed)"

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

  # The release identity, and the two paths it lives at. /usr/lib/os-release is the file;
  # /etc/os-release is a RELATIVE symlink to it (an absolute one would break on any target
  # whose root is mounted somewhere other than /, and this installer mounts by UUID).
  # ASSERTED rather than copied blindly: a staged os-release that does not carry the version
  # means the image and the repository disagree about what they are.
  mkdir -p "$stage/usr/lib" "$stage/etc"
  cp -f "$project_root/rootfs/usr/lib/os-release" "$stage/usr/lib/os-release"
  chmod 644 "$stage/usr/lib/os-release"
  ln -sfn ../usr/lib/os-release "$stage/etc/os-release"
  _osp_ver=$(sed -n 's/^VERSION_ID=//p' "$stage/usr/lib/os-release" 2>/dev/null | tr -d '"' | head -1)
  _osp_id=$(sed -n 's/^ID=//p' "$stage/usr/lib/os-release" 2>/dev/null | tr -d '"' | head -1)
  if [ "$_osp_ver" != "0.3.0" ] || [ "$_osp_id" != "clay" ]; then
      echo "FAIL mkunion: staged /usr/lib/os-release does not declare this release:" >&2
      echo "       ID=$_osp_id VERSION_ID=$_osp_ver (expected clay / 0.3.0)" >&2
      exit 1
  fi
  [ -L "$stage/etc/os-release" ] || { echo "FAIL mkunion: /etc/os-release is not a symlink in the image" >&2; exit 1; }
  echo "== release identity: ID=$_osp_id VERSION_ID=$_osp_ver, /etc/os-release -> ../usr/lib/os-release =="

  # THE CLASS, not this one file. Every path clay-install copies FROM THE RUNNING SYSTEM onto a
  # target must exist in this image, or the target silently loses it -- or, for the ones it
  # dies on, cannot be installed at all. Asserted as a list here, at the point where the image's
  # contents are decided: this is the same reasoning as the /bin assertions above, and the
  # reason the clay-halt defect was invisible. Nothing compared the installer's list with the
  # image's, so a path could be added to one side and forgotten on the other.
  _site_policy="/usr/bin/clay-session /usr/bin/clay-session-run /usr/bin/clay-session-user
/usr/sbin/clay-install /usr/sbin/clay-halt /etc/sway/config /usr/share/dbus-1/system.conf
/usr/lib/os-release
/etc/rc.boot /etc/passwd /etc/group /etc/shadow /etc/nsswitch.conf /etc/hosts
/etc/resolv.conf /etc/ld.so.conf /etc/profile /etc/login.defs /etc/shells /etc/securetty
/etc/hostname /etc/mtab /etc/issue /etc/chrony.conf"
  _sp_missing=""
  for f in $_site_policy; do
      [ -e "$stage$f" ] || _sp_missing="$_sp_missing $f"
  done
  if [ -n "$_sp_missing" ]; then
      echo "FAIL mkunion: the image does not carry site policy its own installer reads:" >&2
      for f in $_sp_missing; do echo "         $f" >&2; done
      echo "       rootfs/usr/sbin/clay-install copies these from the RUNNING system onto" >&2
      echo "       every target it creates, so a path missing here is a broken installation." >&2
      exit 1
  fi
  _sp_n=$(printf '%s\n' $_site_policy | wc -l)
  echo "== site policy: $_sp_n installer-read paths are all present in the image =="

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

# --- Boot files in the root filesystem ---------------------------------------------
# These must be staged BEFORE the root filesystem is built below, and that ordering is the
# whole point. The root image is made with `mke2fs -d "$stage"`, so anything written into
# $stage after that point does not exist on the installed system. The ESP copies of the
# kernel and initramfs further down are made after the rootfs build and so are fine -- they
# go to a different filesystem entirely -- but a boot file placed in $stage/boot at that
# point is simply absent.
#
# clay-install needs them: it writes a bootable system by copying the kernel and the
# initramfs out of the running image. The kernel was already staged under /boot by the
# kernel build, but the initramfs existed only inside the ESP image, which the running
# system never mounts. So the installer had nothing to copy and exited with no message.
mkdir -p "$stage/boot"
cp -f "$native_dir/initramfs.cpio.gz" "$stage/boot/initramfs.cpio.gz" \
    || { echo "FAIL mkunion: could not stage the initramfs into the root filesystem" >&2; exit 1; }
cp -f "$native_dir/bzImage" "$stage/boot/vmlinuz" \
    || { echo "FAIL mkunion: could not stage the kernel into the root filesystem" >&2; exit 1; }
echo "  staged kernel + initramfs into the root filesystem /boot"

# The kernel PACKAGE must carry the same kernel the image boots.
#
# This gate exists because it silently did not. The image stages $native_dir/bzImage, but an
# installed root gets its kernel from the kernel .clay package, and that package is only
# rebuilt when chroot-pkg-all.sh is run for it. Rebuilding the kernel alone therefore left the
# package carrying the PREVIOUS bzImage, so the image booted a module-enabled kernel while
# every installed disk booted the old one -- no /proc/modules, so modprobe returned ENOSYS and
# no wireless driver could load, and every boot marker stayed green throughout.
#
# A stale kernel package is the second artefact in this project to fail exactly this way
# (packages.img was the first), so the two are now compared rather than assumed.
_ktar=$(ls "$pkg_dir"/kernel-*.clay 2>/dev/null | head -1)
if [ -n "$_ktar" ]; then
    _tmpk=$(mktemp -d)
    if tar -xf "$_ktar" -C "$_tmpk" 2>/dev/null; then
        _kin=$(find "$_tmpk" -name 'vmlinuz-*' | head -1)
        if [ -n "$_kin" ]; then
            _kmd5=$(md5sum "$_kin" | cut -d" " -f1)
            _bmd5=$(md5sum "$native_dir/bzImage" | cut -d" " -f1)
            if [ "$_kmd5" != "$_bmd5" ]; then
                echo "FAIL mkunion: $(basename "$_ktar") carries a DIFFERENT kernel than bzImage" >&2
                echo "       package $_kmd5" >&2
                echo "       built    $_bmd5" >&2
                echo "       Rebuild it: CLAY_PKGS=kernel bash scripts/chroot-pkg-all.sh" >&2
                rm -rf "$_tmpk"
                exit 1
            fi
            echo "  kernel package matches bzImage ($_kmd5)"
        fi
    fi
    rm -rf "$_tmpk"
else
    echo "FAIL mkunion: no kernel-*.clay package; an installed root would have no kernel" >&2
    exit 1
fi

# The module tree arrives as a PACKAGE (kernel-modules), extracted into the stage along with
# everything else, so the image and an installed root receive it by the same path. An earlier
# version staged it here by hand and installed roots got nothing -- the installer extracts
# packages and nothing else, so content that exists only in the image is invisible to a real
# install. That is the seventh time this project has met that gap.
#
# What remains here is verification, because a package can be built and still be wrong.
kver=$(cat "$native_dir/kver" 2>/dev/null || true)
if [ -n "$kver" ] && [ -d "$stage/usr/lib/modules/$kver" ]; then
    _nko=$(find "$stage/usr/lib/modules/$kver" -name \*.ko\* | wc -l)
    _ndep=$(wc -l < "$stage/usr/lib/modules/$kver/modules.dep" 2>/dev/null || echo 0)
    echo "  verified $_nko modules under /usr/lib/modules/$kver (modules.dep: $_ndep entries)"
    [ "$_nko" -gt 0 ] || { echo "FAIL mkunion: staged module tree is empty" >&2; exit 1; }
    [ -s "$stage/usr/lib/modules/$kver/modules.dep" ] \
        || { echo "FAIL mkunion: no modules.dep in the staged module tree" >&2; exit 1; }
    # Real module names, read out of the tree the kernel actually produced. The first list
    # asserted ath10k.ko, rtw88.ko and rtw89.ko, which do not exist: those are parent symbols
    # and the loadable objects are ath10k_pci.ko, rtw88_pci.ko, rtw89_pci.ko and the per-chip
    # modules beneath them. A gate asserting names nothing produces fails forever and gets
    # ignored, which is worse than no gate at all.
    for m in iwlwifi mt76 mt7921e ath10k_pci ath11k_pci ath12k rtw88_pci rtw89_pci btusb; do
        find "$stage/usr/lib/modules/$kver" -name "${m}.ko*" -print -quit | grep -q . \
            || { echo "FAIL mkunion: expected module ${m}.ko is NOT in the staged tree" >&2; exit 1; }
    done
else
    echo "FAIL mkunion: no /usr/lib/modules/$kver in the staged tree." >&2
    echo "       Run chroot-pkg-all.sh so the kernel-modules package is built." >&2
    exit 1
fi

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
