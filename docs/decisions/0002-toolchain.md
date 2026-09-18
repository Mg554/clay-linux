# 0002 — Toolchain: C library, kernel series, and version policy

Status: **approved by user (2026-09-18)**

## Confirmed decisions

1. **C library: glibc.** CLAY uses glibc (user choice, 2026-09-18). This sets the
   Phase 1 toolchain strategy: binutils pass 1 → gcc pass 1 (C only) → Linux
   UAPI headers → glibc → gcc pass 2 → verify.
2. **Kernel series: latest LTS (6.12.x).** Version-locked to the newest
   6.12.y point release at the time of the lock (6.12.110), for a stable ABI
   and long update window. Boot work is Phase 3; the source is pinned now.
3. **Version lock policy (`docs/versions.md`):** every source package used by the
   build is pinned to an exact version with its SHA-256 checksum, and the URL
   it was fetched from. Versions change only via an explicit, documented
   decision (small, reversible steps; see README §0 rule 5).
4. **Source integrity procedure (README §0 rule 12):** download each tarball
   over HTTPS from its official upstream; verify its GPG signature where one is
   published (GNU releases, kernel.org, busybox.net); then record the SHA-256 of
   the verified artifact in `docs/versions.md`. `scripts/fetch-sources.sh`
   re-verifies the hash on every run and fails on mismatch.

## Rationale

- glibc is the ecosystem-standard libc: maximum software compatibility for a
  distro that eventually ships an installer and userland. It costs more
  bootstrap care than musl; Phase 1 is structured accordingly.
- The 6.12 LTS series gives a stable target for Months of incremental builds.

## Pinned versions (initial lock, 2026-09-18)

See `docs/versions.md` for the full table with checksums.

| Package | Version | Notes |
|---------|---------|-------|
| binutils | 2.46.1 | last point release of the 2.46 series; conservative vs fresh 2.47 major |
| gcc | 15.3.0 | mature third point release of the GCC 15 series |
| glibc | 2.44 | current stable (2026-07-24) |
| linux | 6.12.110 | newest 6.12 LTS point release at lock time |
| busybox | 1.38.0 | current stable; needed from Phase 3 (init/initramfs) |

## Implementation notes (Phase 1 order)

- glibc must compile against Linux UAPI headers, so Phase 1 includes an
  explicit "install Linux exported (UAPI) headers" step before the glibc build.
- BusyBox is not needed until Phase 3 but is pinned and fetched now so the
  version lock is complete and source downloads are done in one pass.