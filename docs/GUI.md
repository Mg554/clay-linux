# CLAY — GUI Stack Roadmap (Future Phases)

> **Status**: Planning document only. No code changes. Approved for future reference.
> **Target**: Phase 12+ (after Phase 10 installed workflows, Phase 11 hardening/init/network)
> **Philosophy**: Wayland-first, minimal dependencies, QEMU-friendly (virgl), TUI-friendly fallback.

---

## Why Wayland over X11?

| Factor | Wayland (sway/wlroots) | X11 (xorg-server) |
|--------|------------------------|-------------------|
| Dependency count | ~30 packages | ~50+ packages |
| Security model | Native isolation | XSECURITY extension (limited) |
| QEMU/virgl support | Excellent | Good |
| Modern toolkit support | Native GTK4/Qt6 | Via XWayland |
| Input handling | libinput (unified) | xf86-input-* (fragmented) |
| CLAY fit | Minimal, modern | Legacy baggage |

**Decision**: Wayland + **sway** (i3-compatible WM) + **foot** (terminal) as the "Phase 12 minimal GUI".

---

## Phase Breakdown (Proposed)

### Phase 12: Graphics Foundation (~15 packages)
```
Mesa 24.x (OpenGL/Vulkan, dri3, gallium, virgl)
libdrm 2.4.x
libglvnd 1.7.x
wayland 1.22.x
wayland-protocols 1.36.x
seatd 0.8.x (seat management, replaces logind)
libinput 1.24.x
libxkbcommon 1.6.x
pixman 0.43.x
cairo 1.18.x (with glitz/glesv2 backends)
```

**Verification**: `glxinfo -B` shows `virgl` renderer in QEMU; `wayland-info` runs.

---

### Phase 13: Window Manager + Terminal (~10 packages)
```
wlroots 0.17.x (sway's compositor library)
sway 1.9.x (i3-compatible Wayland compositor)
foot 1.18.x (fast, lightweight Wayland terminal)
waybar 0.9.x (status bar, optional but nice)
bemenu / wofi 1.3.x (app launcher)
mako 1.8.x (notification daemon)
```

**Verification**: Boot into sway, open foot, run `nano`, `clay-pkg list`.

---

### Phase 14: Font Rendering + GTK/Qt Base (~12 packages)
```
freetype2 2.13.x (already in base? no - only for build; need runtime)
fontconfig 2.15.x
harfbuzz 8.5.x
fribidi 1.0.x
cairo (already) + pango 1.51.x
gdk-pixbuf 2.42.x
graphene 1.10.x
gtk4 4.14.x (minimal: --disable-printing --disable-cloudprint --disable-tracker --disable-introspection)
adwaita-icon-theme 46.x
```

**Verification**: `gtk4-demo` runs; fonts render correctly in foot.

---

### Phase 15: Core GUI Apps (~8 packages)
```
vim-gtk3 (or gvim built against gtk3)
firefox 128.x ESR (or minimal browser: netsurf/links-g)
thunar 4.18.x (file manager) OR ranger (TUI, already works)
mousepad / geany (light editor)
polkit 124.x (for GUI privilege escalation)
dbus-broker 36.x (system bus, replaces dbus-daemon)
```

**Verification**: Full desktop session: file manager, browser, editor, terminal all functional.

---

### Phase 16+: Polish & Expansion
- **Audio**: pipewire + wireplumber + alsa-lib
- **Printing**: cups + cups-filters
- **Screenshots**: grim + slurp + wl-clipboard
- **Themes**: adwaita, papirus icons, custom CLAY branding
- **Display managers**: greetd + tuigreet (TUI login) or swaylock
- **OEM/Installer**: graphical installer (calamares port?)

---

## Dependency Graph (Critical Path)

```
Phase 10 (pkg workflows)
    ↓
Phase 11 (hardening/init/network)
    ↓
Phase 12: Mesa → libdrm → wayland → libinput → seatd
    ↓
Phase 13: wlroots → sway → foot
    ↓
Phase 14: freetype → fontconfig → harfbuzz → fribidi → pango → gtk4
    ↓
Phase 15: GUI apps (firefox, thunar, etc.)
```

---

## QEMU Integration Notes

| Component | Host Requirement | CLAY Config |
|-----------|------------------|-------------|
| virgl | `qemu-system-x86_64 -device virtio-gpu-pci,virgl=on` | `MESA_LOADER_DRIVER_OVERRIDE=virgl` |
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

## Decision Points (Need Approval Later)

1. **Browser**: Firefox ESR (huge, Rust) vs. Netsurf (small, C, limited JS) vs. None (CLI-only).
2. **Display manager**: greetd+tuigreet (TUI, fits CLAY) vs. swaylock (lock only) vs. none (startx/ sway from tty).
3. **Audio**: PipeWire (modern, complex) vs. ALSA-only (minimal) vs. defer to Phase 17+.
4. **Desktop vs. WM**: sway (tiling WM) vs. full DE (GNOME/KDE — too big). Recommend sway + waybar.
5. **Graphics stack scope**: Virgl-only (QEMU) vs. also support real hardware (amdgpu, i915, nouveau).

---

## Phase 10 Starts Now

> **GUI.md complete**. Proceeding to Phase 10: Installed-system workflows (clay-pkg repo sync, delta upgrades, rollback, search).