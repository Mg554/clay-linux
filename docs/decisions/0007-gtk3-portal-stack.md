# 0007 — GTK3, the gtk portal backend, and `pw-cat`

Status: accepted (Phase 15 Step 2, 111 → 120 packages)
Supersedes nothing. Follows 0005 (unprivileged session) and 0006 (LLVM).

## What the step was for

Three things, in the order they were asked for:

1. **Unblock `pw-cat`.** It has been disabled since Phase 14 Step 2 because
   libsndfile is CMake-only and CLAY had no CMake. Step 1 installed
   `cmake 3.31.8`, so the blocker was gone.
2. **Fix `/tmp`**, which was `0755 root:root` — not a multi-user `/tmp`.
3. **Build `graphene` → `GTK3` → `xdg-desktop-portal-gtk`** so the frontend exports
   `portal.Screenshot`, which it cannot do without a backend implementing
   `org.freedesktop.impl.portal.Access`.

Item 3 turned out to be a longer chain than "one package", and item 3's *goal*
turned out to be distinguishable from its *function*. Both are the substance of
this document.

## The dependency chain, and which links were load-bearing

GTK3's advertised dependency list is misleading in three separate ways, and each
one cost a build attempt.

**`cairo-gobject` is required, and CLAY's cairo could not produce it.** GTK's
`meson.build:397` is a bare `dependency('cairo-gobject', version: cairo_req)` with
no `required:` override. CLAY's cairo was configured `-Dglib=disabled`, so
`cairo-gobject.pc` was never generated and GTK3 could not be configured at all.
The step therefore starts with a **cairo rebuild**, not with GTK3. This is why
Phase 15 Step 1's decision to install LLVM mattered twice: `llvm-config` needed
cmake, and cmake is what let cairo grow the surface GTK needs.

**`atk` and `libepoxy` are required, not optional.** Both appear in GTK's
`meson.build` with a `fallback:` subproject and **no `required:` override**, which
means `required: true` — and a `fallback:` means a missing package does not fail
cleanly, it tries to fetch a wrap:

```
Run-time dependency epoxy found: NO  (tried pkg-config and cmake)
Looking for a fallback subproject for the dependency epoxy
ERROR: Subproject libepoxy is buildable: NO
meson.build:433:17: ERROR: Git program not found, cannot download libepoxy.wrap via git.
```

Reading `required: false` off the *neighbouring* line — which is what a `grep` of
the dependency block naturally shows, since `harfbuzz_dep` on the next line does
say `required: false` — is an easy and total misreading. `graphene` is the only
package GTK3 genuinely adds.

**`atk` must be the 2.x series.** GTK 3.24.51 asks for `atk_req = '>= 2.35.1'`,
and ATK went 1.x → 2.x. Debian still names the source package `atk1.0` while
shipping 2.36.0, which is worth knowing before concluding that no 2.x exists.

**`msgfmt` is required to configure the gtk portal at all.**
`xdg-desktop-portal-gtk`'s `data/meson.build:82` calls
`i18n.merge_file(type: 'desktop', ...)`, which meson resolves to `msgfmt` at
*configure* time, with no option to skip it. The alternative is patching the
translation merge out of every GNOME package that wants a `.desktop` file, which
loses i18n and needs maintaining forever. `msgfmt` is also the single most
commonly absent build tool in a from-scratch distro, so `gettext 0.23.1` is here
to unblock the class of problem, not this instance.

**`gsettings-desktop-schemas` is required by the Settings interface** —
`src/meson.build:35`, again a bare `dependency()`. It is data-only (XML plus a
`glib-compile-schemas` post-install), so it is cheap, and
`org.gnome.desktop.interface` is where an application reads the user's colour
scheme and accent colour from, so it is a real desktop component rather than a
build-time tax. Its presence in the image then turned out to be load-bearing in
the most literal possible sense; see the next section.

Final order, all of it necessary:

```
cairo (rebuild, -Dglib=enabled)  ->  gtk3
graphene                         ->  gtk3
atk, libepoxy                    ->  gtk3
gettext                          ->  xdpportalgtk
gsettings-desktop-schemas        ->  xdpportalgtk
gtk3                             ->  xdpportalgtk
wlr portal + xdpportalgtk        ->  portal.Screenshot exported
grim                             ->  portal.Screenshot actually works
libsndfile                       ->  pipewire's pw-cat / pw-play
```

## The defect that mattered: `gschemas.compiled` was never built

The image shipped **36 GSettings schema XMLs and no compiled cache**. The
`int3` trap that gave it away was in a place no amount of reading would have
suggested:

```
[703] trap int3 ip:7f84ab0d02f3 sp:7ffd4d99f100 error:0 in libglib-2.0.so.0.8400.0
```

`int3` is `g_error()` — GLib does not degrade when a schema is missing, it
aborts. Any process that calls `g_settings_new()` on an *installed* schema dies.
That includes GTK's own `GtkSettings`, which reads `gtk-theme-name`,
`gtk-font-name` and `gtk-application-prefer-dark-theme` from
`org.gnome.desktop.interface`. So it is not a portal problem that happened to
involve GTK: **every GTK application in CLAY was affected**, and the only
symptom was a crash in libglib.

Both `gtk3` and `gsettings-desktop-schemas` declare
`gnome.post_install(glib_compile_schemas: true)`, so the upstream build *does*
compile the cache. It was missing because meson's `gnome` module runs that hook
against **`$meson_build_root`**, while the driver installs with
`DESTDIR="$stage" ninja install`. The hook therefore writes
`build/usr/share/glib-2.0/schemas/gschemas.compiled` and discards it.

This is the same class of defect as the stale `ld.so.cache` from Step 1, for the
same reason, and it is the **second** whole-image index that a staging install
silently skips — the `gnome.post_install` flags for GIO modules and the
icon-theme cache have the same fate. The fix belongs in `mkunion.sh` alongside
the `ldconfig` block, for the same reason: these are whole-image indexes derived
from many packages, not artifacts any single package owns.

Two details of the fix are worth recording:

- **It is compiled with the image's own GLib, through `clay_run`, not the
  host's.** `gschemas.compiled` is a versioned binary format that GLib
  version-checks on load and silently ignores if it does not match, so the host's
  copy would have reproduced the same missing cache with an extra step.
- **The assertion asks GLib, it does not grep.** `glib-compile-schemas
  --dry-run` prints only path-deprecation warnings and never lists schemas, so a
  grep over it passes or fails for reasons unrelated to the question. The check
  is `gsettings list-keys org.gnome.desktop.interface` against the staged cache —
  which is deliberately the same call that was aborting, so a bad cache fails the
  build on a non-zero exit rather than producing a warning nobody reads.

## Loading the gtk backend: `XDG_CURRENT_DESKTOP=sway:gnome`

`xdg-desktop-portal-gtk` would have been installed, running, and completely
ignored. Its `data/gtk.portal.in` says:

```
UseIn=gnome
```

while `wlr.portal` says `UseIn=wlroots;sway;Wayfire;river;phosh;Hyprland;`. The
frontend matches `UseIn` against `$XDG_CURRENT_DESKTOP`, so a session that sets
`XDG_CURRENT_DESKTOP=sway` — which is what CLAY set — loads wlr and never loads
gtk. The failure is entirely silent: the daemon runs, the `.portal` file is
discoverable on paper, and `Screenshot` is still absent.

`find_portal_implementation()` splits the variable on `":"` and iterates
(`src/portal-impl.c:213`), so **`XDG_CURRENT_DESKTOP=sway:gnome`** matches both —
`sway` selects wlr for the interfaces it implements, `gnome` selects gtk for
`Access`. That is the whole mechanism. It is not a workaround; the XDG
specification says the variable is a list.

**There is no `portals.conf` escape hatch in 1.16.0.** Phase 14's notes claimed
one existed. They do not: the frontend has exactly one reference to a portal
directory (`DATADIR "/xdg-desktop-portal/portals"`) and no config-file support at
all. The variable is the only lever, and the earlier note was wrong about the
mechanism while being right that an override was needed.

The gtk backend is exec'd from `50-portals.conf` alongside the wlr one, because it
is a GTK application and needs a Wayland display at startup. Order relative to the
wlr backend does not matter: the frontend reads both `.portal` files when it
starts and builds proxies whether or not the daemons are running yet.

## "The interface exists" is not "the interface works"

The step's stated goal — *enabling* `Screenshot` — is met and verified. But the
distinction is worth stating plainly, because the intermediate state is
indistinguishable from success if you test the wrong thing.

`xdg-desktop-portal` exports `portal.Screenshot` when it has found both an
`Access` and a `Screenshot` implementation (`src/xdg-desktop-portal.c:281-289`).
With the gtk backend supplying `Access`, the frontend now exports **21 portal
interfaces, up from 8** — Screenshot, FileChooser, Settings, Print, Camera, Email,
OpenURI, DynamicLauncher, Trash, Account, Inhibit and Notification alongside the
Phase 14 set. The exported interface is real.

Calling it, though, reached `xdg-desktop-portal-wlr`, whose `Screenshot`
implementation captures the frame by running **`grim`** — and grim was not in the
image. Every call was routed correctly and still failed. So `grim 1.5.0` is here
too, and `grim out.png` now writes a real PNG (verified: 11,826 bytes, magic
`89504e47`) and the portal's own capture lands at `/tmp/out.png`.

**grim 1.5.0, not 0.6.x.** Its GitHub mirror `emersion/grim` is *archived* and the
API reports live tags `v1.5.0 … v1.0`; every `0.6.x`/`v0.6.x` archive URL 404s.
Upstream is gitlab.freedesktop.org/emersion/grim, which is reachable and serves no
Anubis challenge — the wall that stopped `mako` and `bemenu`/`wmenu` in earlier
phases is not in front of this repository. No `wlroots-protocols` package is
needed: grim vendors `wlr-screencopy-unstable-v1.xml` itself, and the other four
protocols come from the already-pinned wayland-protocols 1.49.

## Option-vocabulary traps, collected

Every one of these was verified against the package's own `meson_options.txt` or
`CMakeLists.txt` rather than assumed, and every one is a different vocabulary:

| package | option | type | vocabulary |
|---|---|---|---|
| gtk3 | `colord`, `xinerama` | combo | **`yes`/`no`/`auto`** — *not* `enabled`/`disabled` |
| gtk3 | `introspection` | boolean | `true`/`false` (not `enabled`/`disabled`) |
| gtk3 | `wayland_backend` | boolean | defaults **true**; `x11_backend` also defaults **true** |
| graphene | `introspection` | feature | `enabled`/`disabled`/`auto` — **rejects** `true`/`false` |
| xdpportalgtk | `wallpaper`/`settings`/`appchooser`/`lockdown` | feature | `enabled`/`disabled`/`auto` |
| libepoxy | `x11` | boolean | defaults **true** |
| atk | `introspection` | boolean | defaults **true** |
| libsndfile | `BUILD_SHARED_LIBS` | cmake | defaults **OFF** — a static-only libsndfile |
| libsndfile | `ENABLE_EXTERNAL_LIBS`, `ENABLE_MPEG` | cmake | default **ON**, and CLAY has neither codec set |
| libsndfile | `ENABLE_PACKAGE_CONFIG`, `INSTALL_PKGCONFIG_MODULE` | cmake | must stay **ON** — they produce `sndfile.pc` |

`colord=no` failed configure with a clear message and `disabled` would have
failed the same way. The general lesson, already stated in the packaging rules,
held again: read the option's own declaration.

## Two more things the step fixed

**`/tmp` is now `1777` with the sticky bit, and a tmpfs.** It was `0755 root:root`,
created by `mkunion.sh` with the default umask — a directory only root may write.
Every POSIX program assumes `/tmp` is `1777` with the sticky bit, and CLAY shipped
otherwise. Two defects, one fix: the mode was wrong, and as an ordinary directory
on the read-write root it also *persisted across reboots*, so whatever a crashed
session left was still there next boot, readable by any user. `clay-init` now
mounts it as tmpfs with `mode=1777,nosuid,nodev` — matching what `/dev/shm` already
did in `rc.boot` — and `mkunion.sh` chmods the image's copy to `1777` so the window
between `switch_root` and that mount is not briefly wrong.

**A stray package file had leaked into `rootfs/`.** `chroot-clay.sh` binds the
repo's `rootfs/` as the chroot root (`--bind "$rootfs" /`) and `meson_`
live-installs with `cp -a "$stage/." /`, so every package build writes package
content into the repo tree. That is by design and `/rootfs/` is git-ignored
accordingly (936 ignored entries; 11 hand-written site-policy files are
force-added). But it means package content can land in the one directory the
`verify-repo` check guards — `rootfs/usr/lib/udev/rules.d` — where it would
shadow the package's own copy and mislead the next editor. The pipewire rebuild
put `90-pipewire-alsa.rules` back there, byte-identically. It was removed: the
package owns that file, and it still ships it.

## Verification

12/12 in-guest checks, plus all 24 Phase 14 unprivileged-session checks still
passing, plus `verify-repo` 16/0 and dependency closure over 120 packages.

- `/tmp` is `1777`, sticky, tmpfs, and writable by `clay`
- `pw-cat` and `pw-play` both played a generated 0.2 s WAV through the sink
  (2 stream nodes observed on it), with the gate at `src/tools/meson.build:40`
  satisfied by libsndfile 1.2.2's `sndfile.pc`
- 21 portal interfaces exported (was 8), `Screenshot` among them; both backends
  running; `Settings.ReadAll` answers with a colour scheme; `FileChooser.OpenFile`
  returns a request handle
- `grim` writes a real PNG directly and through the portal
- the gtk portal is a live process with `libgtk-3`, `libgdk-3`, `libcairo`,
  `libgdk_pixbuf`, graphene, atk and epoxy all mapped
- sway maps `kms_swrast_dri.so`, `libEGL_mesa`, `libGLESv2` and `libLLVM-17.so`
  from `/usr/lib` — independent confirmation of Step 1's loader fix at runtime

### On "renders cleanly over llvmpipe"

Worth being precise about where the GL actually is, because it is easy to
misattribute. **The gtk portal process does not map llvmpipe, and should not.**
GTK3 on Wayland renders through cairo into a `wl_shm` buffer; llvmpipe lives in
the *compositor's* gles2 context. Both halves are confirmed above, in different
processes, which is the correct architecture rather than a gap in it.

Rendering is verified as *functional*. It is not verified as *fast*: this is
QEMU with TCG, and llvmpipe performance under emulation was explicitly left to
Step 3. One data point worth recording: the portal dialogs the step adds are
modal and interactive, and no probe here drove one to completion, because there
is no user at the keyboard to click it.
