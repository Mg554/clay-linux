# Decision 0004 — Phase 4 packaging: `.clay` format, runtime set, no bootloader

- Status: **Accepted** (2026-09-20)
- Replaces: nothing (first Phase 4 decision)
- Related: `0003-phase2-method.md` (double-build), `docs/versions.md` (pins)

## Context

Phase 2 leaves a live `rootfs/` built by direct installs — no per-package
file lists, no reinstall path, no installer input. Phase 4 must turn the
source pins into installable units and the rootfs into a bootable disk
image, staying minimal and reproducible (README Rules 6, 12).

## Options considered

| Option | Verdict |
|--------|---------|
| Adopt an existing manager (rpm/dpkg/opkg build) | Rejected: bootstrapping someone else's manager + its host deps dwarfs the distro at this stage. |
| Full-featured own manager (repos, solvers, scripts) | Rejected for now: a solver is a project of its own. Defer past v0.1. |
| **Minimal own format (tar + manifest + checksums)** | **Chosen.** Matches the approved tar-based milestone, implementable in bash, verifiable by hand. |
| GRUB as bootloader now | Rejected for now: new package + new failure modes. QEMU `-kernel` direct boot reaches the same milestone. Revisit when bare metal matters. |
| Package all 37 sources | Rejected: build-only tools (gmp/mpfr/mpc, bison, flex…) are not runtime deliverables. |
| **Runtime set (~20 packages)** | **Chosen.** Everything in `rootfs/` minus pure build-time deps. |

## Decision

1. **Format `.clay`**: xz-compressed tar containing `./.clay/manifest`
   (`name`, `version`, `arch`, `depends`, optional `config`, per-file `path sha256 mode`) plus
   the payload at DESTDIR-relative paths. Built by `scripts/mkpkg.sh` from
   a staged install dir. No install scripts in v0.1 (files + manifest only).
   The optional `config:` section lists, one per line and **before** `files:`, the paths a
   recipe declares as configuration rather than payload (`etc/login.defs` for shadow,
   `etc/sway/config` for sway). Those files are expected to differ from the bytes the package
   shipped (the site's `rootfs/` policy overlays them at image build time, and an
   administrator edits them per machine), so `clay-pkg verify-installed` reports a change as
   `CONFIG CHANGED` instead of failing. mkpkg.sh refuses a declaration naming anything the
   package does not ship as a regular file, and a declared config file that is *missing* is
   still reported as a problem.
2. **Runtime set**: glibc, gcc, binutils, the 15 temp tools, the 5 base
   packages, python, perl, zlib, elfutils, bzip2, pkgconf, kernel
   (bzImage), busybox (static + applet links). Deps recorded per package
   from the known build DAG (e.g. e2fsprogs→util-linux, vim→ncurses,
   python→zlib+bzip2+xz).
3. **Build flow**: each package is rebuilt natively with `DESTDIR` staging
   (same configure flags as the live builds) and packed by
   `scripts/chroot-pkg-all.sh` (accepts a package-name filter for pilots).
   The live rootfs is untouched by staging builds.
4. **Installer** (`scripts/mkunion.sh`, next): `mke2fs` a disk image, unpack
   the package set in dependency order with hash verification, install
   bzImage + extended initramfs (mounts real root, `switch_root`), boot via
   QEMU `-kernel/-initrd` with `root=/dev/vda` — no bootloader.

## Consequences

- Staging rebuilds (~20, gcc/glibc slowest) re-verify the whole native
  stack as a side effect; any drift from the live builds surfaces here.
- `versions.md` stays the version authority; manifests record what was
  actually packed (name/ver must match the pin).
- Dependency closure is verified by the installer (all `depends` satisfied
  by the set), not by a solver.
