# CLAY toolchain layout (as of Phase 2 closeout)

Two trees, two roles. Do not mix them.

## `rootfs/` — the system (4.4 GB, fully native)

The CLAY system itself. Every ELF verified host-clean (544 binaries checked:
loader is `/lib64` or `/lib` CLAY paths only, no `/home` or `/mnt` references
— see the audit in the Phase 2 closeout).

- `/usr/bin/gcc` → native `x86_64-pc-linux-gnu` gcc 15.3.0 (pass 1 result)
- `/usr/bin/{as,ld,ar,…}` → native binutils 2.46.1 (pass 1 result)
- `/usr/lib64/libc.so.6`, `/lib64/ld-linux-x86-64.so.2` → native glibc 2.44
  (pass 2 result; `/lib64` INTERP path)
- `/usr/bin` tools: 15 temp tools + python 3.12 + perl 5.44 + bison/flex/bc +
  zlib + elfutils + bzip2 + pkgconf, all CLAY-built (pass 2 result)
- `/usr/lib/libgmp.so* libmpfr.so* libmpc.so*` → native numeric libs (pass 1;
  `/usr/lib` resolved via the ldconfig cache — `/etc/ld.so.conf` lists it)
- Leftover bootstrap traces (harmless, shadowed): `/usr/libexec/gcc/
  x86_64-clay-linux-gnu/` (pass-2-native bootstrap cc1). The live driver is
  the `x86_64-pc-linux-gnu` one (`gcc -dumpmachine` proves it).

## `toolchain/` — the bootstrap archive (4.1 GB, host-built, retired)

Everything built on the host in Phase 1. Retired: nothing in `rootfs/`
links against it anymore. Kept for one reason only — reproducibility: a
from-zero rebuild of pass 1 starts by importing from here
(`scripts/init-rootfs.sh`). Contents:

- `bin/x86_64-clay-linux-gnu-*` — pass-1 cross binutils + gcc (HOST-linked;
  cannot run in the chroot, valid only on the host)
- `usr/bin/*` — target-bound bootstrap tools (pass-2 cross binutils,
  pass-2-native gcc; these RUN in the chroot and seeded pass 1)
- `usr/{include,lib64}` + `lib/` — cross glibc sysroot (headers, libc,
  loader with the old `/lib` rtlddir)
- `lib/libgmp.a …` — static numeric libs for the cross gcc builds
- `x86_64-clay-linux-gnu/` — crt seed symlinks for in-tree gcc links

Rule: never copy `toolchain/libexec` into the rootfs (it shadows the native
cc1 with a cross one whose baked sysroot path does not exist in the chroot —
see toolchain-notes). `init-rootfs.sh` enforces this.

## `build/` — scratch (kept deliberately small)

- `phase2-native/` — active state: native build dirs, `pass1/2-native.log`,
  `kernel-build.log`, and the deliverables `bzImage` + `initramfs.cpio.gz`.
- Top-level `*.log` + `qemu-smoke/` — history of Phase 0–1 verification.
- Phase-1 per-package build trees were deleted at closeout (~17 GB,
  reproducible via `scripts/`); only their logs remain.
