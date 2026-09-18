# Decision 0003 — Phase 2 build method: unprivileged chroot (bubblewrap) + LFS double-build

- Status: **Accepted** (2026-09-18)
- Replaces: nothing (first Phase 2 decision)
- Related: `0001-foundations.md` (from-source, LFS-style), `0002-toolchain.md` (versions, glibc)

## Context

Phase 2 (roadmap: *Base System — chroot build*) must:

1. Prepare a target filesystem layout + chroot scaffolding
2. Build and install remaining temporary tools (bash, coreutils, make, …)
3. Rebuild the toolchain inside the chroot (self-hosting pass)

Constraints discovered on the host (Fedora 44, user `clay`):

- `clay` is unprivileged and has **no passwordless sudo**; interactive `sudo`
  would stall every step that needs root.
- Host architecture == target architecture (**x86_64**). Consequence: every
  cross-compiled CLAY binary is directly executABLE on the host by giving it
  CLAY's dynamic linker and library path — proven in Phase 1
  (`scripts/verify-hello.sh` runs CLAY's hello against CLAY's glibc, no
  chroot, no root).
- `bubblewrap` (`bwrap`) is **already installed** on the host, and Linux user
  namespaces are enabled. `bwrap --unshare-user --uid 0 --gid 0 …` yields
  `uid=0(root)` inside the namespace **without root on the host** (smoke
  tested: `BWRAP-ROOT-OK`).

## Options considered

| Option | Verdict |
|--------|---------|
| Real `chroot` via `sudo` | Friction: every entry needs the user's password. Available fallback later, rejected as the default. |
| **bubblewrap, user namespace, `--uid 0`** | **Chosen.** Installed, scriptable, unprivileged root inside the namespace, gives us a chroot-like filesystem view via `--bind rootfs/ /` + `--proc/--dev`. No new host packages (Rule 11 safe). |
| `proot` (userspace chroot) | Not installed; would need a host package install + approval. Not needed since bwrap is present. |
| Defer all chroot work to QEMU (Phase 4) | Self-hosting is a *build-environment* milestone; a booted kernel is not required for it and Phase 4 is already the boot milestone. Rejected. |

## Decision

Phase 2 uses the **LFS double-build model**, executed with an **unprivileged
bubblewrap "chroot"**:

1. **Cross stage (host runs the compiler):** build the temporary tools
   (m4, ncurses, bash, coreutils, diffutils, file, findutils, gawk, grep,
   gzip, make, patch, sed, tar, xz) with the Phase 1 cross toolchain into the
   `toolchain/` sysroot. Each is verified by **running it on the host** (rtld
   + `LD_LIBRARY_PATH`, same-arch execution).
2. **Rootfs assembly:** build `rootfs/` from the sysroot following FHS
   (`usr/bin`, `usr/sbin`, `usr/lib64`, loader symlinks, …) plus skeleton
   dirs and a minimal `/etc` — `scripts/init-rootfs.sh`.
3. **Self-hosting pass (CLAY builds CLAY):** inside the bwrap sandbox
   (`scripts/chroot-clay.sh`: `--bind rootfs/ /`, `--proc`, `--dev`, uid 0),
   rebuild **binutils → gcc → glibc**, then the 15 temp tools, natively. The
   resulting toolchain must contain no host-built object in its
   dependency/build chain — verified by rebuilding the toolchain a second
   time and comparing.

## Consequences

- No root access and no new host packages are needed for the whole phase.
- The bwrap sandbox is a user-namespace environment, **not** a kernel
  security boundary (same caveat as chroot): it isolates the build
  filesystem/process tree, nothing more.
- Because host == target, "cross" verification can happen on the host
  directly; the same binaries inside the chroot behave identically.
- The exact bwrap invocation lives in `scripts/chroot-clay.sh` so every
  step is reproducible (Rule 6).