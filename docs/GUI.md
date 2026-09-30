# CLAY — GUI Stack Roadmap (Future Phases)

> **Status**: Planning document only. No code changes. Approved for future reference.
> **Target**: Phase 12+ (after Phase 10 installed workflows, Phase 11 hardening/init/network)
> **Philosophy**: Wayland-first, minimal dependencies, QEMU-friendly (software rendering, no host GPU passthrough needed), TUI-friendly fallback.

---

## Why Wayland over X11?

| Factor | Wayland (sway/wlroots) | X11 (xorg-server) |
|--------|------------------------|-------------------|
| Dependency count | ~30 packages | ~50+ packages |
| Security model | Native isolation | XSECURITY extension (limited) |
| QEMU support | Excellent (swrast, no host GPU config) | Good |
| Modern toolkit support | Native GTK4/Qt6 | Via XWayland |
| Input handling | libinput (unified) | xf86-input-* (fragmented) |
| CLAY fit | Minimal, modern | Legacy baggage |

**Decision**: Wayland + **sway** (i3-compatible WM) + **foot** (terminal) as the "Phase 12 minimal GUI".

---

## Phase Breakdown (Proposed)

### Phase 12: Graphics Foundation (22 packages) — SHIPPED 2026-09-25
```
meson 1.12.1 + ninja 1.13.2 + libffi 3.8.0 + expat 2.8.5   (build system)
mako 1.4.3 + packaging 26.3 + setuptools 84.0.0
pyyaml 6.0.3 + pygments 2.21.0 + markupsafe 3.0.3           (Mesa python deps)
libdrm 2.4.134
wayland 1.26.0 + wayland-protocols 1.49
pixman 0.46.4 + cairo 1.18.6
libudev-zero 1.0.5 + libevdev 1.13.7 + libinput 1.32.0
libxkbcommon 1.13.2 + seatd 0.9.3
libglvnd 1.7.0
Mesa 23.3.6  (gallium swrast, EGL+GBM+Wayland; no GLX/X11/Vulkan/LLVM)
```

**Deviations from the original plan:**
- Mesa is **23.3.6, not 24.x**. 24.x/25.x/26.x all failed against glibc 2.44;
  23.3.6 builds with a local patch (`sources/mesa-glibc238-threads.patch`) that
  teaches `meson.build` to use glibc's native C11 `<threads.h>` instead of the
  bundled shim that collides with `once_flag`/`call_once`.
- `wayland-protocols` is pinned as `waylandprotocols` — the pin parser only
  accepts `[a-z0-9]+`, same convention as `utillinux`.
- cairo is configured with **freetype/fontconfig disabled**, so it cannot
  render text yet. This is the main Phase 13 coupling (see below).
- **`virgl` is configured but does not produce a driver.** Mesa's Meson accepts
  `gallium-drivers=virgl,swrast` and reports `Drivers: virgl swrast`, but
  `virgl_dri.so` links against **virglrenderer**, a separate project that ships
  neither library nor headers inside the Mesa tarball. It was never pinned or
  built, so the installed `dri/` contains only `swrast_dri.so`,
  `kms_swrast_dri.so` and `virtio_gpu_dri.so`. For headless QEMU this is the
  better outcome anyway: swrast needs no host `virgl=on` and renders
  deterministically. Enabling real virgl means adding virglrenderer as a Phase
  13/18 dependency plus host graphics support.
- udev is not in this phase: `libudev-zero` supplies a `libudev.so` shim so
  libinput links, but no daemon is shipped. Decide between udev, eudev, or
  keeping the shim before Phase 13.

**Verification**: `eglinfo` in a Wayland or surfaceless session reports the `swrast` renderer; `wayland-info` runs. `glxinfo` is **not** usable — Mesa is built with `-Dglx=disabled` and there is no X11.

---

### Phase 13: Text Stack & First Wayland Session (~12 packages) — APPROVED
> **Reordered from the original plan.** The font stack moved *forward* from
> Phase 14, because the session targets cannot link without it: `foot` requires
> freetype + fontconfig, and sway's status bar requires pango. The original
> Phase 13 was not buildable as written.
```
cairo (REBUILD: -Dfreetype=enabled -Dfontconfig=enabled)
freetype 2.13.x
fontconfig 2.15.x
harfbuzz 8.5.x
fribidi 1.0.x
pango 1.51.x
dejavu-fonts                  (font data — without this, foot renders tofu)
wlroots 0.17.x                (GLES2 via Mesa's swrast, DRM backend)
sway 1.9.x                    (built-in swaybar; waybar not required)
foot 1.18.x
mako 1.8.x
bemenu 1.3.x                  (C, fewer deps than wofi)
+ session-launch script       (XDG_RUNTIME_DIR / XDG_SESSION_TYPE / LIBSEAT_BACKEND)
```

**cairo must be rebuilt first.** It is currently staged with
`-Dfreetype=disabled -Dfontconfig=disabled`, so it cannot render text at all.
pango links cairo; building pango against the current cairo would link cleanly
and then draw nothing. Rebuild cairo in place — do not ship two cairo versions.

**dejavu-fonts is not optional.** freetype and fontconfig are just rasterisers;
with no font file on disk `foot` renders tofu boxes, which is routinely
misdiagnosed as a foot bug rather than a missing-asset bug. DejaVu Sans Mono
is the minimum viable default.

**waybar dropped** in favour of sway's built-in `swaybar` — one less package and
no extra dependency surface for identical function.

**session-launch script is new scope.** A Wayland compositor needs
`XDG_RUNTIME_DIR` (mode 0700), `XDG_SESSION_TYPE=wayland` and `LIBSEAT_BACKEND`
set. None of this plumbing exists in CLAY today. Without it sway will fail to
find its socket or fail to create a runtime dir.

**Optional kernel tweak**: `CONFIG_DRM_FBDEV_EMULATION` is not currently set.
Without it, exiting sway can leave the VT console blank and force a reboot.
Worth enabling in the Phase 13 kernel window.

**Verification**: Boot into a sway session in QEMU
(`-device virtio-gpu-pci`; no host `virgl=on` required since swrast renders in software), open
foot, run `nano`, `clay-pkg list`, and confirm glyphs render (not tofu).

---

### Phase 14: D-Bus, Portals & Audio (~11 packages)
```
dbus-broker 36.x              (session bus — REQUIRED, see rationale)
pipewire 1.2.x
wireplumber 0.5.x
alsa-lib 1.2.x                (as pipewire's ALSA plugin, not standalone)
xdg-desktop-portal 1.18.x
xdg-desktop-portal-wlr 1.3.x
grim 1.3.x
slurp 1.1.x
wl-clipboard 0.2.x
wlsunset 1.1.x
```

**Status: complete in three steps** (100 → 108 packages, 112 source pins). See
`docs/decisions/0005-unprivileged-session.md` for Step 3.

| step | what it added | notes |
|---|---|---|
| 1 — D-Bus | `clay-busd`, `dbus-broker`, `sdlib`, and the `c-util` chain systemd insists on | 95 pkgs; `sources/dbus-broker-optional-journal.patch` makes the journald log optional |
| 2 — Audio | `pipewire`, `wireplumber`, `alsa-lib`, `lua`, `udev` | 100 pkgs; `-Dsession-managers=[]` so PipeWire does not bundle WirePlumber |
| 3 — Unprivileged | `xdg-desktop-portal{,-wlr}`, `inih`, `bubblewrap`, `fuse3`, `gdk-pixbuf`, `json-glib`, `clay-privdrop` | sway runs as `clay`, not root; `CONFIG_FUSE_FS` added to the kernel |

Two deviations from the list above, both deliberate and both documented in
`0005`:

- **`grim` and `slurp` are still absent.** Both need `libpng` for encoding, and
  they are held for the same reason as `pw-cat`: they are only meaningful once
  there is a screenshot toolchain to drive, and Phase 15 brings GTK.
- **`wl-clipboard` and `wlsunset` are still absent.** Same reasoning, and the
  portal stack now covers the D-Bus use cases they would have duplicated.

**Deferred to Phase 15, and why:**

- `xdg-desktop-portal-gtk` (+ `gtk3`, `graphene`). Required for
  `portal.Screenshot`: `xdg-desktop-portal` exports that interface only if a
  backend also implements `org.freedesktop.impl.portal.Access` — the permission
  prompt — and only the gtk/kde/gnome portals do. `ScreenCast` needs no `Access`
  backend and already works. This is a missing feature, not a bug, so the `if`
  was not patched: a desktop needs *someone* to ask the user, and faking it would
  be worse than having no screenshot portal.
- `mako` still needs sd-bus, and its only remaining path is `basu`.
- ~~`pw-cat` still needs CMake-only `libsndfile`, i.e. CMake.~~ **DONE in Phase 15
  Step 2** — cmake arrived with LLVM, and `pw-cat`/`pw-play` now play a generated
  WAV through the sink.

**Why D-Bus leads this phase**: PipeWire's entire IPC model is
`org.freedesktop.PipeWire` on the session bus — without a bus, pipewire and
wireplumber build but expose no sinks. D-Bus is also a hard dependency of
polkit, xdg-desktop-portal, the GTK settings daemon, and iwd. It was missing
from the original plan entirely; it is now the phase anchor.

`pulsemixer` was dropped from this phase — it is a GTK app and cannot be built
before Phase 15. `pavucontrol` (Phase 15) replaces it. `alsa-lib` is shipped
only to back pipewire's ALSA plugin, not as an independent runtime package.

**QEMU requirement**: the current run script has **no audio device**. Add
`-device intel-hda -device hda-duplex`, otherwise pipewire starts with zero
sinks and the verification is meaningless.

**Known no-ops**: `brightnessctl`/`wlsunset` are harmless but inert — QEMU's
virtio-gpu exposes no `/sys/class/backlight`. Do not count them as functional.

**Verification**: `wpctl status` lists sinks inside a seatd session; `pw-cli`
round-trips; `grim out.png` writes a real screenshot.

---

### Phase 15: GTK3 Base & Media — **COMPLETE** (126 packages)
```
pcre2 10.4x
glib 2.8x
gobject-introspection 1.8x    (2-stage bootstrap — see below)
graphene 1.10x
gdk-pixbuf 2.42x              (-Dx11-backend=false)
atk 1.34x
libepoxy 0.6x
gtk+3 4.x                     (-Dwayland-backend=true -Dx11-backend=false)
gsettings-desktop-schemas 4xx
adwaita-icon-theme 46.x
imv 3.x                       (image viewer)
ffmpeg 7.x
libass 0.17x
mpv 0.38x                     (--disable-x11)
pavucontrol 22.x              (audio mixer, GTK)
```

**Step 1 — LLVM: DONE (110 → 111 packages).** Rationale in
`docs/decisions/0006-llvm.md`. `openssl 3.5.7` → `cmake 3.31.8` → `llvm 17.0.6` →
`mesa -Dllvm=enabled -Dshared-llvm=enabled`. The session now runs
`WLR_RENDERER=gles2` (llvmpipe) instead of pixman, cold-booting to
`CLAY-SESSION-READY` with all 24 Phase 14 unprivileged-session checks still passing.

Three things that were open before this step and are now settled:

- **The GL path works** — but only with no `MESA_LOADER_DRIVER_OVERRIDE`. Forcing
  `kms_swrast_dri.so` segfaults the GLES2 renderer; letting the loader choose works.
  The Phase 13 comment claiming llvmpipe was absent reached the right conclusion
  and named the wrong cause, and the override it installed is what kept a
  segfault alive.
- **`pw-cat` is unblocked.** cmake exists, so CMake-only `libsndfile` is buildable.
- **`/etc/ld.so.cache` is now regenerated** by `mkunion.sh`. It shipped stale with
  29 entries for thirteen phases, unnoticed because everything in `/usr/lib64`
  resolves through the loader's compiled-in defaults. LLVM installs to `/usr/lib`
  and exposed it.

**Step 3 — the toolchain, the icon stack, and what llvmpipe costs: DONE (120 →
126 packages). Phase 15 COMPLETE.** Rationale in
`docs/decisions/0008-toolchain-icons-rendering.md`. `gmp` → `mpfr` → `mpc`,
`kernelheaders`, `adwaita-icon-theme`, `hicolor-icon-theme`.

The step was asked for as "ship `mpc` so GCC works", and `cc1` was in fact missing
**three** libraries — `libgmp.so.10`, `libmpc.so.3` and `libmpfr.so.6` — because the
loader names only the first alphabetically and that reads like the whole answer.
Installing `mpc` alone would have left `cc1` just as broken.

With those present, the next layer appeared, and it is the real finding:

```
/usr/include/bits/local_lim.h:38:10: fatal error: linux/limits.h: No such file or directory
```

**The image had no Linux UAPI headers at all.** `linux/limits.h` is the kernel's, not
glibc's, and it arrives transitively from `gmp.h` and from all of GTK. So the image
had a working compiler that could compile `int main(void){return 0;}` and nothing
else — which is how it survived fifteen phases. `kernelheaders` fixes it, generated
from CLAY's own `linux-6.12.110` tree rather than a downloaded `linux-headers`
tarball, because the UAPI headers *are* the kernel ABI and a version skew is a
silent-wrong-constant bug. It uses `make headers` plus `find`/`cp` rather than
`make headers_install`, because only the copy-out half of the latter needs rsync,
which CLAY does not have.

**The build chroot compiled all of it, and that is what hid the bug.** 786 kernel
UAPI headers had accumulated in `rootfs/usr/include/linux/` across earlier phases,
where nobody could see them — the whole of `/rootfs/` is git-ignored because it *is*
the chroot root, and `verify-repo` guards two directories under it. A build
environment that is a strict superset of the shipped image will hide exactly this
class of defect, and it hides it convincingly. A second stray was removed for the
same reason: a hand-dropped mpc 1.4.1 in `/usr/lib` had been quietly keeping the
chroot's own `cc1` alive for two phases. `CLAY_LIVE` for `mpfr` and `mpc` is the
real fix.

**The icon stack is two packages.** `adwaita-icon-theme`'s `index.theme` says
`Inherits=AdwaitaLegacy,hicolor`, and `hicolor` was split out of it years ago; with
it missing, GTK 3.24 reports precisely which piece is absent. Both themes' caches
are now built by `mkunion.sh` — the **third** whole-image index a staging install
drops, after `ld.so.cache` and `gschemas.compiled`. `adwaita` enforces its own
ordering by requiring `gtk-update-icon-cache`, which CLAY gets from gtk3.

**`mpc 1.3.1`, not 0.35.** 0.35 moved to Meson and requests `libmpdclient`
*unconditionally*, with a wrap fallback and no way to disable it — a Music Player
Daemon client library dragged into a C compiler's bignum layer, with no git in the
chroot to fetch the wrap. The same call that chose cmake 3.31.8 over 4.x: take the
version that builds cleanly. 1.3.1 is autotools, mentions `libmpdclient` nowhere,
and still yields `libmpc.so.3`.

**The two "Illegal instruction" failures were the emulator.** QEMU was invoked with
no `-cpu`, so it used `qemu64` ("2.5+", a Pentium-era baseline). GMP's mpn assembly
SIGILLed there, and so did **GCC 15.3.0 itself**, which trapped inside its optimizer
on one line of C. The identical source built cleanly at `-O0` through `-O3` in the
chroot on the host CPU, so this was never the image. `-cpu max` is now passed
explicitly. **Every QEMU measurement taken before this was made on a 2.5+ virtual
CPU and is not comparable with anything measured after.**

What llvmpipe costs under TCG, from a GTK3 program built in-guest and drawing 60
filled arcs plus text at 800×600:

| measurement | value |
|---|---|
| 1000 frames | **39.5 fps** (25.29 ms/frame) |
| 200 frames, cold | 24.5 fps (40.83 ms/frame) |
| sway CPU during 1000 frames | 3.57 s CPU over 27.9 s wall (~13% of one core) |
| `grim` full-frame capture | ~0.93 s |
| `portal.Settings.ReadAll` | 242–602 ms |

So rendering is **usable, not merely present**, and the cold/warm gap (24.5 → 39.5
fps) is LLVM JIT warm-up rather than a steady-state difference. None of it is a claim
about real hardware — it is a claim that the stack is correct under emulation, which
is all `WLR_RENDERER=gles2` had ever been asserted to be. **`gles2` remains the
default and no change was needed**: `clay-session-user` already read
`${WLR_RENDERER:-gles2}` from Step 1, and this step tested the condition attached to
that default rather than re-setting it. The condition holds.

Two bugs of my own, recorded because a working toolchain is what made them visible:
over-unreffing `gtk_widget_get_settings()` (a *borrowed* reference, giving
`double free detected in tcache 2`) and `g_free()`-ing the `const char *` from
`gtk_icon_info_get_filename()`, which GCC had already warned about with
`-Wdiscarded-qualifiers`. In both cases the rule is the same: borrowed const data,
owned GObject.

**Verification**: 16/16 Step 3, 24/24 Phase 14 regression, 12/12 Step 2 re-confirmed
with 23 portal interfaces intact, dependency closure over 126 packages,
`verify-repo` 16/0, `fetch-sources` 129 verified / 0 failed, 126 packages and 126
signatures.

**Step 2 — GTK3, the gtk portal backend, and `pw-cat`: DONE (111 → 120
packages).** Rationale in `docs/decisions/0007-gtk3-portal-stack.md`.
`cairo` (rebuild, `-Dglib=enabled`) → `graphene` → `atk` → `libepoxy` →
`gtk3 3.24.51` → `gsettings-desktop-schemas` → `xdg-desktop-portal-gtk 1.15.3`,
plus `gettext` for `msgfmt`, `libsndfile` for `pw-cat`, and `grim` so
`portal.Screenshot` can actually capture. The frontend now exports **21 portal
interfaces, up from 8** — `Screenshot`, `FileChooser`, `Settings`, `Print`,
`Camera`, `Email`, `OpenURI`, `DynamicLauncher`, `Trash` and more — and `grim`
writes a real PNG both directly and through the portal.

Four findings worth keeping:

- **`atk` and `libepoxy` are hard GTK3 dependencies, not optional ones.** Both are
  declared with a `fallback:` subproject and no `required:` override, so they are
  `required: true` and a missing one makes Meson try to fetch a wrap and fail with
  `Git program not found`. `atk` must be the **2.x** series (`>= 2.35.1`) even
  though Debian still names the source package `atk1.0`.
- **`cairo-gobject` is required**, so the step begins with a cairo rebuild:
  CLAY's cairo was `-Dglib=disabled` and never produced `cairo-gobject.pc`.
- **The image shipped 36 GSettings schemas and no `gschemas.compiled`.** This is a
  GLib *fatal* error, not a degradation — every GTK application aborts inside
  `libglib` on its first settings read. Cause: Meson's `gnome.post_install`
  compiles that cache against `$meson_build_root`, while the driver installs with
  `DESTDIR="$stage"`, so it lands in the build tree and is discarded. Fixed in
  `mkunion.sh` beside the `ldconfig` block, compiled with the image's own GLib —
  the same class as the Step 1 linker cache, and the second whole-image index a
  staging install silently skips (GIO modules and the icon-theme cache share the
  fate).
- **The gtk portal declares `UseIn=gnome`**, so `XDG_CURRENT_DESKTOP=sway` loads
  wlr and silently ignores it. The frontend splits that variable on `:` and
  iterates, so **`XDG_CURRENT_DESKTOP=sway:gnome`** loads both. There is no
  `portals.conf` override in xdg-desktop-portal 1.16.0 — Phase 14's note claiming
  one existed was wrong about the mechanism and right about the need.

`pw-cat` and `pw-play` are unblocked: PipeWire's gate is
`get_option('pw-cat').allowed() and sndfile_dep.found()` with
`dependency('sndfile', version: '>= 1.0.20')`, satisfied by libsndfile 1.2.2's
`sndfile.pc`. Both play a generated WAV through the sink.

`/tmp` is now `1777` with the sticky bit **and a tmpfs** — it was `0755 root:root`,
and it also persisted across reboots, so `/dev/shm` in `rc.boot` was the precedent
for both halves of that fix.

**Not done in this step**, deliberately: `adwaita-icon-theme` (needs
`gtk-update-icon-cache` from gtk3, so it follows), `mpv`/`ffmpeg`/`libass` (a
multi-hour sub-phase), `polkit` (still root-only by decision), and any performance
judgement — llvmpipe under TCG is Step 3.

**Bootstrap trap**: `gobject-introspection` needs glib, and glib's GIR files
need introspection. Build glib **without** GIR first, then `g-ir-scanner`, then
regenerate the GIR files. This is a genuine two-stage build, not a single
Meson invocation. (The original roadmap flagged this as a "challenge" but
scheduled it in no phase; it is now explicit here.)

**Ordering correction**: `adwaita-icon-theme` needs `gtk-update-icon-cache`
from gtk3, so it must be built **after** gtk+3, not before.

**mpv is a sub-phase, not an app**: it pulls ffmpeg (multi-hour) and libass
(freetype+harfbuzz). Budget accordingly.

**X11 containment**: GTK3 is the most common accidental source of Xlib
linkage. Enforce `-Dx11-backend=false` on **both** gtk3 and gdk-pixbuf or X11
gets pulled in transitively, defeating the Wayland-only goal.

**Polkit**: dropped from this phase. Without it no GUI app can request a
password for anything (mounting USB, network changes). Decision: stay
root-only and document it as deliberate, or add `polkit` + `pkttyagent` (TUI
agent avoids a GTK-agent circular dependency). Revisit after Phase 15.

**Verification**: `gtk3-demo` runs under sway; `mpv` plays a clip via the
swrast/GLES2 path; `pavucontrol` shows the pipewire sinks from Phase 14.

---

### Phase 16: Networking & Lightweight Web (~3 packages)
```
iwd  (preferred)  or  wpa_supplicant
dnsmasq                        (DNS + optional DHCP + local names)
NetSurf  (or a prebuilt Firefox binary package)
```

  **Step 2 — terminal, fonts, process monitor. COMPLETE.** `foot` 1.28.0, `htop` 3.5.3,
  and the autotools chain htop needs (`autoconf` 2.73, `automake` 1.19), plus `flex`
  2.6.4 and `bison` 3.8.2 — the last two were in the chroot as untracked accumulation and
  are now packages, which is what supplies `libfl.so.2` to `ar`. `ncurses` is built
  **twice**: narrow for `bash`, `ncursesw` for `htop`, because ncurses 6.x emits no
  `libncurses.la` rule at all under `--enable-widec`, so widening the existing package
  would have produced an image with no shell. `fontconfig` gained `-Dtools=enabled`, which
  is the whole of `fc-cache`/`fc-list`/`fc-match`; with it off the image had the
  fontconfig *library* that pango links and not one of its programs. 139 packages,
  141 pins.

  Four defects surfaced by *running* the terminal rather than by reading the config, all
  of them now build or boot gates — see `docs/decisions/0010`:

  - `/dev/ptmx` was 0620 root:tty, so no unprivileged process could open a PTY and **no
    terminal emulator could ever start**, while the compositor, panel and session bus all
    looked perfectly healthy.
  - `sway`'s config had an error on line 24 (a wallpaper CLAY does not ship), and sway
    *stops at the first error* — so every keybinding below it, `Mod4+Return` included,
    had never been registered. `mkunion.sh` now runs `sway --validate` on the staged
    config, using wlroots' headless backend so the parser actually runs.
  - `ar` and `ranlib` recorded `NEEDED libfl.so.2` with no package supplying it, so both
    were dead binaries. `mkunion.sh` now resolves every ELF `DT_NEEDED` in the image
    against the loader cache, `ld.so.conf`, and each binary's own `RPATH`.
  - the compositor's renderer init races under llvmpipe, failing roughly one boot in three
    with `Failed to create renderer`. `clay-session-user` now retries 4× and captures
    sway's stderr to the session log, which is what made the cause visible at all.

  **Verification**: foot starts in the unprivileged session, maps a toplevel the
  compositor reports as `app_id: foot`, and allocates a PTY; htop links `libncursesw`
  and `libtinfow` (never the narrow ones), draws a full-screen interface under a real pty;
  `curl` fetches over a real socket. 34/34, with the Phase 15 regression at 24/24 and
  Phase 16 Step 1 unchanged at 25/27 — the two remaining there are the known `libudev`
  collision behind `lspci`/`lsusb`, untouched by this step.

**DHCP: `udhcpc` → `dhcpcd` (Step 1 reversed this note, and here is the
accounting).** This note originally said keep `udhcpc` and not add `dhcpcd`,
because two clients would contend for `eth0` and `udhcpc` was already built and
verified. Step 1 switched to `dhcpcd` anyway, so the tradeoff is recorded rather
than quietly overwritten:

- *The contention argument does not apply*, and is now verified rather than
  assumed: there is exactly one client, `udhccd` is running and `udhcpc` is not.
  The old `udhcpc` line and its lease script are gone from `rc.boot`.
- *`udhcpc` really was inadequate*, which the note did not weigh: a busybox applet
  behind a symlink, one shot, no lease persistence, no pidfile, no control
  socket, no hooks. It cannot report or reconfigure anything.
- *`udhccd` cost more than it saved.* It took three debugging rounds to get right,
  and each presented as something it was not: `chronyd -q` blocking the whole
  boot, `-T 2` making dhcpcd look for an interface named `2`, and `-b` leaving
  dhcpcd in rc.boot's process group so it took a SIGHUP and released the lease it
  had just obtained. `udhcpc -q` had none of these failure modes and worked.
- So this is a **real** change and a **defensible** one — a proper client daemon
  instead of an applet — but it is not free, and the note that said otherwise was
  not being silly. The details are in `docs/decisions/0009-networking-utilities-time.md`.

**Step 1 — DHCP, utilities, and time: DONE (126 → 133 packages).** Rationale in
`docs/decisions/0009-networking-utilities-time.md`. `cacerts`, `dhcpcd`, `libusb`,
`usbutils`, `pciutils`, `curl`, `chrony`.

Two of the four items were understated, and one of them sixfold:

- **CLAY had no CA bundle at all** — no `/etc/ssl/certs`, no
  `ca-certificates.crt`, nothing. curl built and linked against OpenSSL and would
  have failed *every* TLS request, so the user reaches for `-k` and it reads as
  "TLS is broken" rather than "there is nothing to trust". It comes from
  **curl.se**, which publishes a sha256 for the file that matches the download,
  so its provenance is verifiable like every other pin. 121 roots, installed at
  the path OpenSSL and curl both probe by default. curl's own tarball has not
  shipped a `cacert.pem` since 2019.
- **`/usr/bin/cc` did not exist**, so any build system that defaults to `cc`
  rather than merely falling back to it failed. That is `pciutils`' Makefile
  (`CC=cc` in its non-cross branch) and `dhcpcd`'s configure. It is fixed at the
  source — `cc` is now a symlink to `gcc` in the gcc package — because a
  compiler without `cc` is a compiler with a trap in it. gcc also now
  live-installs into the chroot; it was the one block that did not, so the
  chroot's compiler had been an untracked accumulation in `rootfs/` rather than
  the gcc package.
- **busybox was shadowing iproute2.** `/usr/bin/ip` → busybox, and `/usr/bin`
  precedes `/usr/sbin`, so the real `ip` was unreachable. Found with `ip -V`,
  the cheapest possible probe. Thirteen phases without it.
- **`lspci` and `lsusb` both abort in `libudev-hwdb.c:109`, and the cause is not
  this step's code**: **two packages ship `libudev.so`**, and `sdlib`'s full
  systemd libudev overwrites the deliberate `libudev-zero` shim during extraction
  (name order: `libudev-zero` before `sdlib`). The image proves it —
  `libudev.so.1 → libudev.so.1.7.10`, and `libudev.pc` reports 257. With no udev
  database anywhere in the image, systemd's libudev asserts instead of returning
  NULL. Not fixed here: which `libudev` is canonical is a real packaging
  decision, and the alternative is shipping `hwdata`.

**Verified: 25/27** in-guest checks, the 2 failures being that one shared
`libudev` cause reported as failures rather than redefined to pass. Plus **24/24**
Phase 15 regression, closure over 133 packages, `verify-repo` 16/0,
`fetch-sources` 136 verified / 0 failed.

**Deliberately not verifiable here**: TLS verification and a real NTP sync.
QEMU's user-mode network relays nothing to the public internet, so there is no
TLS peer to present a certificate and no NTP server to answer. What is verified
is that curl is OpenSSL-backed, that OpenSSL can *parse* the 121-certificate
store, and that chronyd serves a `local stratum 10` reference (observed
`7F7F0101`, zero offsets) instead of sitting at "Not synchronised". Asserting a
handshake or a network sync here would be asserting something false.

**The D-Bus half of the ask is not met and is not claimed.** Neither dhcpcd nor
chrony speaks D-Bus. What CLAY does expose over the session bus is
`org.freedesktop.portal.NetworkMonitor` from the Phase 15 portal stack, and
`NetworkMonitor.GetStatus` answers. Interface configuration stays root-and-script,
consistent with how CLAY runs everything else.

**Browser decision — Firefox-from-source is out of scope here.** It requires a
Rust toolchain (absent from CLAY entirely), `cbindgen`, a matching clang, a
`mach bootstrap` submodule vendoring, and an 8–16 GB link step against a
~3.7 GiB chroot. NetSurf (C) is the build-from-source answer; a signed
prebuilt Firefox tarball is the pragmatic one. Either is defensible — the
undefensible option is silently discovering the memory wall mid-build.

**No wireless driver in the current kernel**: no `iwlwifi`, `ath*`, `rtw*`, or
`mt76` — only `virtio-net`, `e1000`, `e1000e`. Wired QEMU is fine; any promise
of Wi-Fi requires enabling a driver in-kernel first.

**Verification**: `iwctl` sees a device (post-kernel-change), `dnsmasq` answers
`dig`, browser renders a Wayland page.

---


  ---
  
  ### Phase 16 Step 3: diagnostics, media, lifecycle, freeze — **PHASE 16 COMPLETE**
  
  ```
  libudev collision   ->  resolved (libudev-zero removed, sdlib is sole owner)
  udev hardware db    ->  systemd's own 34 .hwdb, compiled to hwdb.bin (11MB)
  ownership check     ->  new gate; 12 overlaps declared with winners
  poweroff/reboot/halt->  real scripts signalling PID 1
  clean unmount       ->  clay-init stops writers, detaches, remounts / ro
  bootloader          ->  GRUB 2.14, UEFI firmware boot from raw media, 6/6
  ```
  
  The freeze found five defects, four of which had been decided by accident for many
  phases: two packages owning `libudev.so.1` since Phase 13, `ncurses`/`ncursesw`
  claiming 3830 identical paths since Step 2, three shutdown commands that did nothing at
  all, and a `sync()`-then-`reboot` that left ext4 dirty on every boot. It also found the
  cause of the PTY reversion that 0010 could only defend against — rc.boot's devpts mount
  was a silent no-op, so the mode option was being discarded. All of it is in
  `docs/decisions/0011`.
  
  **Final state.** `verify-repo.sh` 18/18, `pkg-closure.sh` 138 packages,
  `fetch-sources.sh` 141 pins, `verify-signing.sh` 148/148, 7 build gates in `mkunion.sh`
  each verified non-vacuous by breaking it on purpose. Guest suites: Step 1 27/27,
  Step 2 34/34, Phase 15 regression 24/24. The release artefact is a GPT disk image with a
  UEFI ESP, booted from real OVMF firmware: GRUB 2.14 → `clay-init` as PID 1 → real root on
  `/dev/vda2` → network → login.
  
  **Open, and not fixed here.** `chronyd` fails to start on roughly one boot in three;
  `rc.boot` reports it honestly as `CLAY-CHRONY-FAIL` and the suite fails 2/27 when it
  happens, so it is visible rather than silent, but it is unfixed. A standalone ISO is not
  what CLAY produces and is not a verification of anything -- the root is ext4 on a
  partition, and booting one needs the initramfs to loop-mount a filesystem-in-a-file,
  which nothing in the boot path does. `xorriso` is on the host if that is wanted next.
  **Both items are closed in Step 4 below**, except that the ISO builds and is verified
  complete but does not yet boot.
  
  ### Phase 16 Step 4: chronyd rundir, and a CD image — **COMPLETE, WITH ONE OPEN ITEM**

  ```
  chronyd 1-in-3   ->  fixed: /run/chrony is a tmpfs path, so rc.boot creates it
  chronyd stderr  ->  no longer discarded; CLAY-CHRONY-ERR printed on failure
  chrony.conf     ->  its "UDP is unreachable" claim was false; corrected with the data
  ISO root mount  ->  initramfs loop-mounts a rootfs image (CLAY-ROOT-ISO-OK)
  mkiso.sh        ->  CD image from the same gated inst-stage, 5 build gates
  verify-iso.sh   ->  boots it; currently FAILS, and the failure is bisected
  ```

  **chronyd.** `/run` is a tmpfs that `clay-init` mounts at every boot, so `/run/chrony` --
  where `chronyd.sock` lives and `chronyc` is answered -- does not exist when the daemon
  starts, and nothing in the image can recreate it. `rc.boot` now creates it. Because the
  symptom was a 1-in-3 flake, the fix was verified by repetition rather than by one green
  run: **Step 1 27/27 on three consecutive cold boots.**

  The configuration file had explained the failure as slirp not relaying UDP, which is
  false -- `chronyc sources` reports three live NTP servers at reach 37 with one selected.
  A wrong explanation of a real fault is worse than none, because it points at the wrong
  subsystem; it is corrected in place with the measurement.

  **The ISO.** `mkiso.sh` builds a 4 GB CD image from the same `inst-stage` that
  `mkunion.sh` gates, so the two media carry the same 138 packages. Its gates cover the new
  boot path -- the three kernel features the loop mount needs, the initramfs applets it
  calls, and the five files a boot reads, read back off the finished medium. `verify-uefi.sh`
  still boots 6/6, because the disk partition is tried before the loop mount.

  It does not boot. The firmware returns `EFI_NOT_FOUND` for the El Torito image, and the
  cause bisects to GRUB's `BOOTX64.EFI` over El Torito specifically: the same binary boots
  from a FAT ESP (6/6), edk2's own ISO boots on the same firmware, and edk2's shell binary
  placed in this ISO boots it too. CLAY's El Torito record is the same shape as edk2's.
  Root cause not found, so `verify-iso.sh` stays the gate and stays red.

  Two claims were removed from `mkiso.sh` because they were false: that the image is a GPT
  hybrid bootable by `dd` to a stick (`-isohybrid-gpt-basdat` writes neither an MBR nor a
  GPT on this xorriso), and that it boots legacy BIOS (GRUB 2.14 links `kernel.img` with
  `.text` at `0x9074`, which `grub-mkimage` rejects). `clay.img` is UEFI-only as well --
  GPT, ESP, all-zero MBR -- so the two media now match rather than one being quietly worse.
  Full bisection in `docs/decisions/0012`.

  **Open, and not fixed here.** The ISO does not boot. Everything else in Step 4 is closed.

### Phase 17: Kernel Rebuild & Live ISO (~6 packages)
```
Kernel config: CONFIG_SQUASHFS=y + CONFIG_OVERLAY_FS=y   (rebuild — blocking)
squashfs-tools 4.x
xorriso 1.3.x
grub-mkrescue
efibootmgr
clay-install
```

**Blocking kernel finding**: the shipped 6.12.110 config has
`# CONFIG_SQUASHFS is not set` and `# CONFIG_OVERLAY_FS is not set`. A
squashfs rootfs **cannot be mounted** without the first, and a live ISO needs
the second (or unionfs — `scripts/mkunion.sh` already exists) for a writable
layer. Phase 17 must open with a kernel rebuild, not treat it as an
afterthought.

**Missing tooling, all confirmed absent**: `mksquashfile`, `xorriso`,
`grub-mkrescue`, `efibootmgr`. `scripts/mkunion.sh` is the existing
disk-image builder to extend.

**Stay with GRUB.** Phases 7–9 already built, signed, and boot-verified it.
Limine is prettier but means redoing the whole boot-signing story for no
functional gain.

**Decide the delivery model explicitly** — the two obvious requirements are in
tension. A monolithic squashfs image largely obsoletes the `.clay` package
manager, while a package-first ISO makes squashfs pointless. Recommended:
**squashfs image + a read-only local `.clay` repo** for post-install additions.

**Secure Boot**: state plainly whether UEFI Secure Boot signing is in scope. It
is a separate mini-project (sbsign/mokutil + shim + enrolled CA) and is
usually out of scope for a v0.x release.

**Verification**: ISO boots in QEMU (`-cdrom`), squashfs mounts, overlay is
writable, `clay-install` partitions + installs to a second disk and that
target boots.

---

### Phase 18: Optional / Stretch (approved scope, not scheduled)
```
Rust toolchain bootstrap  (rustc + cargo + LLVM match)
Firefox source build       (requires the above + a large-RAM build host)
Xwayland opt-in layer      (xorgproto, libX11/libXext/libXfixes,
                            xcb-util-*, xwayland)
```

Each is a **separate project**, not a bullet. Firefox-from-source in particular
needs a build host that does not fit the current ~3.7 GiB chroot.

---

## Dependency Graph (Critical Path — v2, approved)

```
Phase 12: Mesa → libdrm → wayland → libinput → seatd
    ↓
Phase 13: cairo(rebuild) → freetype → fontconfig → harfbuzz → fribidi
          → pango → dejavu-fonts → wlroots → sway → foot/mako/bemenu
    ↓
Phase 14: dbus-broker → pipewire → wireplumber → portals → grim/slurp
    ↓
Phase 15: pcre2 → glib → g-ir(bootstrap) → gtk+3 → apps
    ↓
Phase 16: iwd → dnsmasq → NetSurf
    ↓
Phase 17: kernel(SQUASHFS+OVERLAY) → ISO tooling → clay-install
    ↓
Phase 18 (stretch): Rust → Firefox · Xwayland
```

**Cross-phase prerequisites that are easy to miss:**
- `dejavu-fonts` is in Phase 13, not a later phase. Without a font file,
  freetype+fontconfig render nothing and `foot` shows tofu — which is
  routinely misdiagnosed as a foot bug.
- A **session-launch script** is in Phase 13. A Wayland compositor needs
  `XDG_RUNTIME_DIR` (mode 0700), `XDG_SESSION_TYPE=wayland`, and
  `LIBSEAT_BACKEND` set. **Shipped** as `rootfs/usr/bin/clay-session`, installed
  by `mkunion.sh` (not a package — it is site policy, like `rc.boot`).
  `clay-session-run` is its tty1 supervisor: it waits for `rc.boot`'s mounts,
  reports `CLAY-SESSION-READY` / `CLAY-SESSION-NOT-READY` on **both** consoles,
  and drops to a shell if the session cannot start. `clay-init` execs it on
  **tty1**, deliberately leaving the `ttyS0` getty alone so a broken compositor
  always has a text-mode recovery console. `clay.autostart=0` and
  `clay.session=ttyN` on the kernel command line are the documented overrides.
- **`spawn_console()` in PID 1 must keep its `setsid()` + `TIOCSCTTY`.** Not
  cosmetic: `login` opens `/dev/tty` to read the password, which resolves
  through the controlling terminal. Without it every login fails as
  `Login incorrect` with no `Password:` prompt — a symptom that points at
  authentication rather than at terminals. The same function must also not be
  refactored into a shared argv helper; doing so makes agetty exit `1`
  silently. Both traps were hit and are recorded in the code.
- **`/dev/pts` and `/dev/shm` must be mounted by `rc.boot`, not by `clay-init`.**
  This is not a style preference. `rc.boot` re-mounts devtmpfs on `/dev`, so a
  devpts superblock created earlier registers its `ptmx` device against a `/dev`
  that is no longer mounted: `/proc/mounts` lists devpts, `/dev/ptmx` exists, and
  every `openpt()` still fails with `ENXIO`. wlroots also needs `/dev/shm` for
  the dmabuf format table and **segfaults** without it. Boot-tested, not
  theorised — see the README's Phase 13 notes.
- **A UTF-8 locale must be compiled into the image.** glibc's locale *source*
  ships but nothing compiles it, so only `C` exists and foot refuses to start
  (`'C' is not a UTF-8 locale`). `mkunion.sh` runs `localedef` for
  `en_US.UTF-8` and `C.UTF-8` into `/usr/lib64/locale` (CLAY's `libdir`, **not**
  `/usr/lib/locale`).
- `xkeyboard-config` must be pinned even though **no build rule references it**.
  It is pure data with no headers and no `.pc` consumers, so nothing in the
  dependency graph drags it in — and sway cannot compile a keymap without it.
- `CONFIG_DRM_FBDEV_EMULATION` is **not set** in the current kernel. Without
  it, exiting sway can leave the VT console blank and force a reboot. Worth
  enabling in the Phase 13 kernel window.
- There is **no PAM and no getty** — `rc.boot` execs straight to a root shell.
  greetd/swaylock/polkit/non-root sessions are therefore all off the table
  unless PAM is added deliberately. Currently undecided; keep it explicit.
- **Renderer choice is forced by the Mesa build, not by preference.** With
  `-Dllvm=disabled` there is no llvmpipe, only softpipe, and wlroots 0.19's
  GLES2 renderer segfaults on it. The session therefore runs on `pixman`. This
  is the one Phase 13 item whose "right" answer (GLES2) is currently
  unreachable, and it is a Phase 14/15 item to revisit when Mesa gains llvmpipe.

---

## QEMU Integration Notes

| Component | Host Requirement | CLAY Config |
|-----------|------------------|-------------|
| renderer | `qemu-system-x86_64 -device virtio-gpu-pci` (no `virgl=on` needed) | swrast; `eglinfo` to confirm |
| KMS | `-device virtio-gpu-pci` | Kernel `CONFIG_DRM_VIRTIO_GPU=y` |
| seatd | N/A | `seatd` daemon started by init |
| Input | `-device virtio-input-host-pci` (passthrough) or tablet | libinput auto-detects |

---

## Source Pins (Preliminary — for versions.md later)

| Package | Version | Upstream | Notes |
|---------|---------|----------|-------|
| Mesa | 24.1.x | mesa.freedesktop.org | GPG signed |
| libdrm | 2.4.x | freedesktop.org | |
| wayland | 1.22.x | wayland.freedesktop.org | |
| wayland-protocols | 1.36.x | wayland.freedesktop.org | |
| seatd | 0.8.x | git.sr.ht/~kennylevinsen/seatd | |
| libinput | 1.24.x | freedesktop.org | |
| libxkbcommon | 1.6.x | freedesktop.org | |
| wlroots | 0.17.x | gitlab.freedesktop.org/wlroots/wlroots | |
| sway | 1.9.x | github.com/swaywm/sway | |
| foot | 1.18.x | codeberg.org/dnkl/foot | |
| freetype2 | 2.13.x | savannah.gnu.org | GPG signed |
| fontconfig | 2.15.x | freedesktop.org | |
| harfbuzz | 8.5.x | github.com/harfbuzz/harfbuzz | |
| fribidi | 1.0.x | github.com/fribidi/fribidi | |
| pango | 1.51.x | gitlab.gnome.org/GNOME/pango | |
| gtk4 | 4.14.x | gitlab.gnome.org/GTK/gtk | |

**Total new pins**: ~35–40 packages (on top of current 43).

---

## Build Challenges (Anticipated)

1. **Meson build system** — new to CLAY (current: autotools + cmake). Need `meson` + `ninja` + `pkgconf` (already have).
2. **Rust** — firefox needs rustc/cargo. Option: defer browser, use `netsurf` (C) or `links-g` (X11).
3. **GObject introspection** — circular: glib → gobject-introspection → meson → glib. Need bootstrap.
4. **Circular deps**: freetype ↔ harfbuzz, cairo ↔ freetype, glib ↔ pcre2. Need careful staging.
4. **Systemd/logind replacement** — `seatd` + `elogind` (or keep seatd + polkit) for seat management.
5. **DBus** — `dbus-broker` (modern) or `dbus-daemon`. Needed for polkit, desktop portals.
6. **Kernel config** — `CONFIG_DRM_VIRTIO_GPU`, `CONFIG_DRM_FBDEV_EMULATION`, `CONFIG_FB_VIRTUAL`.

---

## Decision Points — RESOLVED

| Decision | Resolution | Phase |
|---|---|---|
| Browser | NetSurf (source) or prebuilt Firefox binary; source Firefox deferred | 16 / 18 |
| Display manager | None — sway started from a TTY; no PAM, no greetd | 13 |
| Audio | PipeWire + wireplumber; ALSA only as a plugin | 14 |
| WM vs. DE | sway (tiling WM) with built-in swaybar; no DE | 13 |
| Graphics scope | **swrast** for QEMU; virgl deferred (needs virglrenderer); real HW deferred | 12 |
| D-Bus | dbus-broker, and it anchors Phase 14 | 14 |
| Bootloader | Stay with GRUB (already built + verified in Phases 7–9) | 17 |
| Secure Boot | Out of scope for v0.x | 17 |
| X11 fallback | None; 100% Wayland-native through Phase 15 | 18 |
| PAM / auth | Undecided — stay root-only unless non-root sessions are needed | — |

## Status

> **Roadmap v2 approved 2026-09-25.** Phases 13–17 are the agreed plan;
> Phase 18 is approved in scope but not scheduled. Phase 12 is shipping now.
> This document supersedes the original Phase 13–16 plan; the rejected
> gtk4 / Xwayland-first / Firefox-in-Phase-15 outlines are gone.
