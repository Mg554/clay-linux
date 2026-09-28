# 0008 — A compiler that was not a compiler, the icon stack, and what llvmpipe costs

Status: accepted (Phase 15 Step 3, 120 → 126 packages; Phase 15 closed)
Follows 0007 (GTK3, the gtk portal backend, `pw-cat`).

The step was asked for as three tidy items: ship `mpc` so GCC works, add an icon
theme, and measure rendering. Two of the three turned out to be understated, and
the measurements turned out to be measuring the emulator. The details matter more
than the deliverables, so they lead.

## "Ship `mpc`" would not have fixed GCC

The ask was one package. `cc1` was missing **three**:

```
libgmp.so.10   MISSING      libmpc.so.3   MISSING      libmpfr.so.6   MISSING
```

Read from the binary's own `DT_NEEDED`, because the error names only one of them:

```
cc1: error while loading shared libraries: libmpc.so.3: cannot open shared object file
```

`libmpc` is first alphabetically among the three, so it reads like the whole answer.
`mpc` is a C++ library *built on* GMP and MPFR, so the chain is `gmp` → `mpfr` → `mpc`
and installing the named one still leaves `cc1` unable to load — and would leave
`libmpc.so.3` itself failing on its own dependencies. The sonames are not free
either: gmp 6.3.0 gives `libgmp.so.10`, mpfr 4.2.2 gives `libmpfr.so.6`, mpc gives
`libmpc.so.3`, and those are exactly what `cc1` already records.

### Three build systems in one chain, and no autotools at all

`autoconf`, `automake`, `autoreconf` and `libtoolize` are **all absent** from the
chroot, so a tarball without a pre-generated `configure` is simply unbuildable. That
made the helper choice per-package rather than uniform:

- **gmp 6.3.0** — autotools, and it **cannot be built out-of-tree**. GMP's build
  system requires the build directory to be the source directory, so the driver's
  `auto()` (which builds in `build/`) cannot be used. Written out longhand.
- **mpfr 4.2.2** — autotools, VPATH-capable, so `auto()` fits.
- **mpc 1.3.1, not 0.35** — 0.35 migrated to Meson, and its `meson.build:78` requests
  `libmpdclient` **unconditionally**, with a wrap fallback and no option to disable
  it, so CLAY would have had to link a Music Player Daemon client library into a C
  compiler's bignum layer, and there is no git in the chroot to fetch the wrap. The
  same call that chose cmake 3.31.8 over 4.x: **take the version that builds
  cleanly.** 1.3.1 is autotools with a `configure`, mentions `libmpdclient` nowhere,
  and its `-version-info 6:1:3` still yields `libmpc.so.3`. mpc is a GNU package and
  is not in Debian's pool, which only carries the Meson-era 0.33–0.35.

## The image had a working compiler that could compile almost nothing

With all three libraries present, the next layer appeared:

```
/usr/include/bits/local_lim.h:38:10: fatal error: linux/limits.h: No such file or directory
   38 | #include <linux/limits.h>
```

`linux/limits.h` belongs to the **kernel's UAPI surface**, not to glibc, and the
image shipped no UAPI headers at all. So `gcc` was present, version-correct, able to
compile `int main(void){return 0;}` — and unable to compile anything that reaches
`<limits.h>`, which is `gmp.h`, most of stdio-adjacent headers, and the whole of GTK.
That is how it survived fifteen phases: "compiles a hello world" is not the same
claim as "compiles a program".

`kernelheaders` fixes it, and it is the one package in this project with **no source
pin**: the UAPI headers *are* the kernel ABI, so a version skew is a
silent-wrong-constant bug rather than a build failure. Generating them from
`linux-6.12.110`'s own tree — the same source that produces `vmlinuz-6.12.110` —
makes that impossible by construction and adds no pin, since
`linux-6.12.110.tar.xz` is already pinned. There is deliberately **no row in the pin
table**: that table is for downloaded sources whose sha256 can be verified, there is
nothing to download, and `fetch-sources.sh` correctly rejects a placeholder
(`FAIL kernelheaders bad pinned sha256`).

It also cannot use `make headers_install`, which is the obvious command:

```
INSTALL /tmp/hdrtest/usr/include
/bin/sh: line 1: rsync: command not found
make[1]: *** [Makefile:1317: headers_install] Error 127
```

`headers_install` is two steps and only the second needs rsync. `make headers`
populates the objtree's `usr/include` from `include/uapi` and `arch/x86/include/uapi`
through `scripts/Makefile.headersinst`, which uses only `install` and `mkdir`; the
rsync is purely the copy-out. So the block runs the correct half and does the copy
with `find -name '*.h' -exec cp --parents`, which is precisely what the rsync
expressed — every header, structure preserved, and no non-header file dragged along
by a directory copy. 1,000 headers result, and `linux/limits.h` is asserted by name
rather than by count, because 900 headers can be present and still be the wrong 900.

## The build chroot was hiding all of it

This is the transferable finding, and it is worth more than the packages.

The chroot compiled every one of these programs, so for a long time the toolchain
looked fine. The reason: **786 kernel UAPI headers had accumulated in
`rootfs/usr/include/linux/` across earlier phases**, where nobody could see them.
The whole of `/rootfs/` is git-ignored by design (it is the chroot root —
`chroot-clay.sh` does `--bind "$rootfs" /` — and `meson_` live-installs with
`cp -a "$stage/." /`), and `verify-repo` guards only two directories under it. The
image is assembled purely from packages, so it never had them.

**A build environment that is a strict superset of the shipped image will hide
exactly this class of defect**, and it hides it convincingly: the chroot says yes,
the image says no, and the image is what users get.

A second stray was found the same way. The chroot's `cc1` had been working for
phases on a hand-dropped **mpc 1.4.1 in `/usr/lib`**, dated two phases before this
step, which was quietly satisfying the loader while mpfr and mpc were merely staged
and packed. `auto()` live-installs only under `CLAY_LIVE`, so removing the stray
exposed that the chroot's own compiler could not start at all. The real fix is two
`CLAY_LIVE` settings so the chroot matches the image, rather than depending on a file
nobody was tracking. (Bootstrapping out of that deadlock needed the already-built
packages extracted by hand once; the driver settings are what make it reproducible.)

## The icon stack is two packages, and only a running GTK program notices

`adwaita-icon-theme` 51.0 is straightforward, with one hard ordering constraint it
enforces itself:

```meson
gtk_update_icon_cache = find_program('gtk4-update-icon-cache', 'gtk-update-icon-cache', required: true)
meson.add_install_script(gtk_update_icon_cache, '-qtf', ..., skip_if_destdir: true)
```

`find_program` tries **gtk4's** tool before gtk3's and requires one of them, which is
the real reason this package must be built after gtk3. The tarball has no
`meson_options.txt` at all, so it takes no flags.

`skip_if_destdir: true` means the icon cache is **not** built during a staging
install. That is upstream being deliberate rather than buggy, and it is a different
mechanism from Step 2's `gnome.post_install` (which wrote to the wrong tree) — but
the consequence is the same, so `mkunion.sh` now runs `gtk-update-icon-cache -qtf`
over every theme in the staged tree, with the image's own GTK3 tool, and asserts
Adwaita's cache by name. **That is the third whole-image index** a staging install
drops, after `ld.so.cache` and `gschemas.compiled`. Without it every icon lookup
scans directories — a per-render cost inside GTK, so it appears as sluggishness
rather than as an error, and nothing would have complained.

Then `hicolor-icon-theme 0.18`, because **Adwaita alone is not an icon stack**. Its
`index.theme` says `Inherits=AdwaitaLegacy,hicolor`, and when a lookup walks out of
Adwaita into an empty `hicolor`, GTK 3.24 says exactly which piece is missing:

```
Gtk-WARNING **: Could not find the icon 'emblem-ok'. The 'hicolor' theme was not
found either, perhaps you need to install it.
```

`hicolor` was split out of `adwaita-icon-theme` years ago. The image already had
`/usr/share/icons/hicolor/` containing a stray `48x48/` and **no `index.theme`** —
the specific state that produces that message rather than a clean "no such theme".
Without a GTK program to run this is invisible: 4 of the 6 probe icons resolved
anyway, so nothing looked broken.

## What the measurements were actually measuring

The two "Illegal instruction" failures that blocked the benchmark were **not the
image's fault**, and finding that out changed the test rig.

QEMU was being invoked with **no `-cpu` at all**, so it used its default `qemu64`
model, which reports itself as `QEMU Virtual CPU version 2.5+` — a Pentium-era
baseline. On it:

- GMP 6.3's mpn assembly **SIGILL**ed, and
- **GCC 15.3.0 itself trapped while optimizing a single line of C**:

  ```
  gtkbench.c:103:9: internal compiler error: Illegal instruction
  103 |   cairo_set_source_rgb (cr, (i % 60) / 60.0, (i % 30) / 30.0, 0.5);
  0x21283f0 internal_error(char const*, ...)
  ```

  i.e. `cc1` crashing inside `diagnostic-global-context.cc` on a double division.

The decisive test was to build the **identical source with the identical compiler**
in the chroot on the host CPU: it builds cleanly at `-O0` through `-O3`. So this was
the emulator, not the distro. The host is itself modest — an Intel i5-3437U
(Ivy Bridge, 2012), no AVX2/BMI2/FMA/ADX — which is why it never showed up natively.

`-cpu max` is now passed explicitly, which also avoids the failure mode where a model
advertises a feature TCG does not actually implement.

**Caveat that has to travel with the numbers: every QEMU measurement taken before
this change was made on a 2.5+ virtual CPU, so it is not representative of real
hardware and is not comparable with anything measured after.**

## What llvmpipe under TCG actually costs

A GTK3 program built from source in-guest, drawing 60 filled arcs plus text at
800×600, presenting each frame through the compositor:

| measurement | value |
|---|---|
| 1000 frames | 25.29 ms/frame — **39.5 fps**, 25.3 s total |
| 200 frames (first run, cold) | 40.83 ms/frame — 24.5 fps |
| warm map, 20 main-loop iterations | 82.3 ms |
| `grim` full-frame capture | ~0.93 s, five runs 0.78–0.97 s |
| sway CPU during the 1000-frame run | 357 ticks = **3.57 s CPU over 27.9 s wall** |
| `portal.Settings.ReadAll` round trip | 242–602 ms |

Read honestly, these say three things.

**Rendering works and is usable.** 39.5 fps sustained for a full-screen window doing
real cairo work, with the compositor spending about 13% of one core, under pure
emulation with no GPU at all. That is far better than "it draws, slowly".

**Cold is much slower than warm** — 24.5 fps for 200 frames against 39.5 for 1000.
That gap is JIT warm-up (LLVM compiling pipeline variants) and shm pool growth, not a
steady-state difference, which is why a short benchmark understates the system.

**Nothing here is a claim about llvmpipe's performance on real hardware.** It is a
claim that the stack is correct and functional under emulation, which is what
`WLR_RENDERER=gles2` had only ever been asserted to be. It is a TCG number on a
`2.5+`-then-`max` virtual CPU.

`gles2` therefore stays the default, and no change was needed: `clay-session-user`
already read `export WLR_RENDERER=${WLR_RENDERER:-gles2}` from Step 1, and this
step's job was to test the condition attached to that default rather than to re-set
it. The condition holds.

## Two bugs of my own worth recording, because the compiler caught both

They are here because a working toolchain is exactly what makes them visible.

**Over-unreffing a borrowed pointer.** `gtk_widget_get_settings()` returns a
*borrowed* reference. Unreffing it dropped the last reference while GTK still owned
the object, and the next call into the settings machinery freed it again:
`free(): double free detected in tcache 2`.

**Freeing a `const char *` that the object owns.** `gtk_icon_info_get_filename()`
returns a `const char *` belonging to the `GtkIconInfo`. GCC said so *before the
line ever ran* — `warning: initialization discards 'const' qualifier` — and the fix
was to stop freeing it. The rule in both cases: borrowed const data, owned GObject.
Reading the warnings instead of scrolling past them is the entire fix.

## Verification

- **16/16** Phase 15 Step 3 in-guest checks
- **24/24** Phase 14 unprivileged-session checks, no regression from 6 new packages
- **12/12** Phase 15 Step 2 checks re-confirmed; 23 portal interface blocks intact
- dependency closure over **126 packages**, `verify-repo` **16/0**,
  `fetch-sources` **129 verified / 0 failed**
- 126 packages, 126 signatures

## Known and deliberately not fixed

- **`emblem-ok` and `gtk-go-next` do not resolve.** Adwaita 51.0 ships no
  `AdwaitaLegacy` (0 files) and those are legacy icon names; `hicolor` holds 3
  icons by design, being a fallback rather than a theme. Cosmetic, and CLAY has no
  pre-GNOME-45 application to want them.
- **`locolor` has no `index.theme`** (2 icon files, a stray directory). `mkunion`
  correctly skips directories without one, so it is cached nowhere. Harmless.
- **No performance figure here is comparable to Phase 15 Steps 1–2** — see the CPU
  caveat above.
- **`gcc` is still absent from the chroot's `$PATH` in the harness's own probe
  invocations** and `/usr/bin/time` output is unreliable over the serial pipe; the
  checks work around it rather than fixing the harness, which is disposable tooling.
