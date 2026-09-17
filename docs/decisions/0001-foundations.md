# 0001 — Foundations

Status: **approved by user (2026-09-18)**

## Confirmed decisions

1. **Distribution name:** CLAY
2. **Build approach:** from source (LFS-style): compile binutils → gcc passes → C library → core utilities → kernel ourselves, guided by the Linux From Scratch methodology and adapted as a permanent build project.
3. **Target architecture:** x86_64 (matches the build host).
4. **Testing strategy:** boot and test in QEMU on this host before any physical-machine consideration.
5. **QEMU installation on the host is approved**, so VM boot tests are possible from Phase 3 onward.
6. **Primary goal is educational:** store source, scripts, and build notes so CLAY is reproducible and understandable end-to-end.

## Still open (non-blocking)

- Git commit identity (user.name/user.email) — needed for the Phase 0 initial commit.
- Init system, C library, package manager strategy — deferred to their relevant phases; document in follow-up decision records.

## Ground rules (from README §0)

- Reproducible scripts only; no unexplained magic.
- Verify every milestone with a concrete command + expected result.
- Protect the host: unprivileged builds in project-owned paths, QEMU testing first, no disk/partition modification without explicit approval.
- "Union Linux" is retired as a working title; CLAY is the name.