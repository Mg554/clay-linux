# CLAY — source version locks

Single source of truth for every source package in the build. `scripts/fetch-sources.sh`
parses the table below, downloads any missing tarball over HTTPS from its official
upstream, and **fails if a downloaded file's SHA-256 does not match the pinned hash**.

## Rules

1. Change a version only via a documented decision (see `docs/decisions/0002-toolchain.md`),
   then update this table and re-run `scripts/fetch-sources.sh`.
2. Hashes are pinned on 2026-09-18 from official HTTPS mirrors; GNU releases and the
   kernel were additionally GPG-verified where key material is available (see note below).
3. BusyBox is not required until Phase 3 but is pinned now so the lock is complete.

## Packages (Phase 1 toolchain + Phase 3 boot)

| package | version | filename | sha256 | url |
|---------|---------|----------|--------|-----|
| binutils | 2.46.1 | binutils-2.46.1.tar.xz | e127a709cba24c76de8936cb7083dd768f28cd37eb010492e2f19b71eb1294e4 | https://ftp.gnu.org/gnu/binutils/binutils-2.46.1.tar.xz |
| gcc | 15.3.0 | gcc-15.3.0.tar.xz | fa59c1beef8995f27c4d71c1df227587189315d3e6faff1bb4306e61b0c530eb | https://ftp.gnu.org/gnu/gcc/gcc-15.3.0/gcc-15.3.0.tar.xz |
| gmp | 6.3.0 | gmp-6.3.0.tar.xz | a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898 | https://ftp.gnu.org/gnu/gmp/gmp-6.3.0.tar.xz |
| mpfr | 4.2.2 | mpfr-4.2.2.tar.xz | b67ba0383ef7e8a8563734e2e889ef5ec3c3b898a01d00fa0a6869ad81c6ce01 | https://ftp.gnu.org/gnu/mpfr/mpfr-4.2.2.tar.xz |
| mpc | 1.4.1 | mpc-1.4.1.tar.xz | 91204cd32f164bd3b7c992d4a6a8ce6519511aadab30f78b6982d0bf8d73e931 | https://ftp.gnu.org/gnu/mpc/mpc-1.4.1.tar.xz |
| glibc | 2.44 | glibc-2.44.tar.xz | 37f600f2bef3c5e8300147059568b2a2e40a7ad6ccc65ce942556d49429cc667 | https://ftp.gnu.org/gnu/glibc/glibc-2.44.tar.xz |
| linux | 6.12.110 | linux-6.12.110.tar.xz | 8cee19e1839bb6ff4d5254d761933ae6ab670492d5ed030e09a80538320d5c4c | https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.110.tar.xz |
| busybox | 1.38.0 | busybox-1.38.0.tar.bz2 | 34f9ea6ff8636f2c9241153b9114eefa9e65674a45318ae1ef95bb5f31c53bb2 | https://busybox.net/downloads/busybox-1.38.0.tar.bz2 |

## Integrity notes (as verified 2026-09-18)

- All eight tarballs above were downloaded over HTTPS from their official upstreams
  and their SHA-256s match the pinned hashes above.
- GNU packages (binutils, gcc, gmp, mpfr, mpc, glibc): detached `.sig` verified with
  `gpg --verify` — Good signatures (release managers; keys from the official GNU keyring
  plus keyserver imports where the keyring lagged).
- Linux: hash matches the kernel's own `sha256sums.asc` for the `v6.x` directory
  (fetched from `cdn.kernel.org`).
- BusyBox: `.sig` verified — Good signature from Denis Vlasenko
  (busybox maintainer; key imported from a keyserver).

## Host build prerequisites (Phase 1)

All build steps run as the unprivileged `clay` user inside project-owned paths
(`toolchain/` for the cross toolchain, `build/` for build dirs), per README §0 rule 11.

| Item | Requirement | Host status (audit 2026-09-17) |
|------|-------------|--------------------------------|
| OS | x86_64 Linux | Fedora Linux 44 (Server) |
| compiler | host gcc + g++ (bootstrap for pass 1) | present |
| binutils | host as/ld (assembler for pass 1 build) | present |
| make | GNU make | present |
| misc | bash, gpg, curl, tar, xz, bzip2, sha256sum, texinfo | present |
| disk | sources (~400 MB) + toolchain (~3 GB) | see `docs/host-audit.md` |