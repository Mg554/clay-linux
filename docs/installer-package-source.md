# Installer Mode — Package Source Contract

**Status: proposed, then implemented.** Derived from contracts already in the repository; no new
mechanism invented. Governed by [`testing-principles.md`](testing-principles.md).

---

## 1. The defect

`clay-init` invokes `clay-install` as:

```c
char *const av[] = { "/usr/sbin/clay-install", "--target", install_target,
                     "--esp-size", "512", "--yes", NULL };
```

There is no package source. `clay-install` falls back to `packages_dir=${CLAY_PACKAGES:-/packages}`,
`/packages` does not exist, and the installer fails **after** it has already wiped, partitioned
and formatted the target:

```
==> partitioning /dev/vdc      RUN wipefs -a /dev/vdc
==> formatting                 RUN mkfs.vfat /dev/vdc1 ; mkfs.ext4 /dev/vdc2
==> populating the root from /packages
0 package(s) VERIFIED
FATAL: read no manifests from /packages   directory exists : NO
```

The old login-shell flow did supply it (`exp.py.orig:91` mounted `/dev/vdb` at `/mnt/pkgs`;
`:98` passed `--packages /mnt/pkgs/packages`). Installer mode has no login shell, so that wiring
simply does not exist.

## 2. What already exists in the repository

| Contract | Where | Reused as |
|---|---|---|
| `clay-install --packages DIR` | `clay-install:155` | the CLI contract already exists |
| explicit opt-in boot parameter | `clay.install=<blockdev>` in `read_cmdline()` | the naming/validation pattern |
| packages media layout | `packages.img` → `/packages/*.clay` | `<mountpoint>/packages` |
| media identification | `UUID=745e763c-…`, `TYPE=ext2`, **no LABEL** | a device, named explicitly by the operator |

So the interface is not new. Only the wiring is missing.

## 3. Proposed interface

```
clay.install=/dev/vdc        the TARGET disk   (existing, unchanged)
clay.packages=/dev/vdb       the PACKAGE MEDIA (new, same shape)
```

Both are explicit, both name a block device, both are validated before use, and **neither is
inferred**. `clay.install` alone behaves exactly as it does today: the installer starts, finds
no package source, and refuses — which is the current defect, now with a clear message rather
than a bare `FATAL`.

A device is used rather than a path because the media is a filesystem on removable media, and
because it matches `clay.install=`: the operator states which physical thing they mean. The
package directory is then **derived and verified**, not assumed: `<mountpoint>/packages` must
exist and contain readable manifests, or the installer does not start.

Rejected alternatives:

- **Reuse `/packages` implicitly.** Rejected: it is exactly the assumption that caused this, and
  it cannot distinguish "no media attached" from "wrong media".
- **Mount by UUID or LABEL.** Rejected: `packages.img` has no LABEL today, and a UUID is not
  something an operator types. A device path is.
- **Auto-detect "the other disk".** Rejected: inferring the source from the target's neighbours
  is precisely the kind of implicit coupling this design exists to avoid.

## 4. Failure behaviour (specified before implementing)

| Condition | Behaviour |
|---|---|
| `clay.packages` absent | installer starts, no package source; refuses **before** touching the target, naming `clay.packages=` |
| device missing / not a block device | refuse, name the device |
| mount fails | refuse, print errno; never fall back to `/packages` |
| `<mnt>/packages` missing | refuse, name the resolved path it looked for |
| directory empty of readable manifests | refuse, report the count found |
| source resolves to the **same device as the target** | refuse — this is the destructive-alias guard |
| any of the above | **no** `wipefs`, `sfdisk`, `partprobe`, `mkfs`, or mount of the target |

## 5. Two changes, both minimal

**a. `clay-init`** — parse `clay.packages=` with the same validation used for `clay.install=`
(`S_ISBLK` + `BLKGETSIZE64`), mount it, resolve `<mnt>/packages`, verify it, and pass
`--packages <resolved>`. Defaults empty, so a normal boot and a `clay.install`-only boot are
unchanged.

**b. `clay-install`** — a prerequisite check that runs **before** `INSTALL_START` and therefore
before any destructive operation, covering the target, the source, the source≠target
relationship, and the presence of manifests. This is the requirement that a bad package source
must not cost the operator their disk.

Neither change touches signature verification, exit codes, or partitioning behaviour.

## 6. Out of scope

The `SIGSTATE` record still logs before verification runs; that ordering question is separate and
untouched here. No change to `verify_package`, `VERIFY_RESULT`, or the fail-closed `die` on
UNKNOWN/REJECTED.