# Host audit

Generated (UTC): 2026-09-17T16:45:30Z

Inventory only; requirements depend on the approved build approach.

## Platform and resources

```text
Linux x86_64
NAME="Fedora Linux"
VERSION="44 (Server Edition)"
RELEASE_TYPE=stable
ID=fedora
VERSION_ID=44
VERSION_CODENAME=""
PRETTY_NAME="Fedora Linux 44 (Server Edition)"
ANSI_COLOR="0;38;2;60;110;180"
LOGO=fedora-logo-icon
CPE_NAME="cpe:/o:fedoraproject:fedora:44"
HOME_URL="https://fedoraproject.org/"
DOCUMENTATION_URL="https://docs.fedoraproject.org/en-US/fedora/f44/"
SUPPORT_URL="https://ask.fedoraproject.org/"
BUG_REPORT_URL="https://bugzilla.redhat.com/"
REDHAT_BUGZILLA_PRODUCT="Fedora"
REDHAT_BUGZILLA_PRODUCT_VERSION=44
REDHAT_SUPPORT_PRODUCT="Fedora"
REDHAT_SUPPORT_PRODUCT_VERSION=44
SUPPORT_END=2027-05-19
VARIANT="Server Edition"
VARIANT_ID=server

Logical CPUs: 4
MemTotal:        3860124 kB
MemAvailable:    2403812 kB
SwapTotal:       5789180 kB

Workspace filesystem (KiB):
Filesystem              1024-blocks     Used Available Capacity Mounted on
/dev/mapper/fedora-root   120520704 82416788  38103916      69% /

KVM device: readable and writable (VM acceleration still needs testing)
```

## Tools

| Tool | Executable path |
|------|-----------------|
| `bash` | `/usr/bin/bash` |
| `gcc` | `/usr/bin/gcc` |
| `g++` | `/usr/bin/g++` |
| `make` | `/usr/bin/make` |
| `ld` | `/usr/bin/ld` |
| `as` | `/usr/bin/as` |
| `ar` | `/usr/bin/ar` |
| `git` | `/usr/bin/git` |
| `curl` | `/usr/bin/curl` |
| `wget` | `/usr/bin/wget` |
| `tar` | `/usr/bin/tar` |
| `gzip` | `/usr/bin/gzip` |
| `bzip2` | `/usr/bin/bzip2` |
| `xz` | `/usr/bin/xz` |
| `patch` | `/usr/bin/patch` |
| `diff` | `/usr/bin/diff` |
| `sed` | `/usr/bin/sed` |
| `grep` | `/usr/bin/grep` |
| `awk` | `/usr/bin/awk` |
| `find` | `/usr/bin/find` |
| `python3` | `/usr/bin/python3` |
| `perl` | `/usr/bin/perl` |
| `bison` | `/usr/bin/bison` |
| `flex` | `/usr/bin/flex` |
| `m4` | `/usr/bin/m4` |
| `gawk` | `/usr/bin/gawk` |
| `makeinfo` | MISSING |
| `autoconf` | MISSING |
| `automake` | MISSING |
| `cmake` | `/usr/bin/cmake` |
| `ninja` | MISSING |
| `bc` | `/usr/bin/bc` |
| `cpio` | `/usr/bin/cpio` |
| `file` | `/usr/bin/file` |
| `readelf` | `/usr/bin/readelf` |
| `sha256sum` | `/usr/bin/sha256sum` |
| `gpg` | `/usr/bin/gpg` |
| `pkg-config` | `/usr/bin/pkg-config` |
| `qemu-system-x86_64` | MISSING |
| `qemu-system-aarch64` | MISSING |
| `qemu-img` | MISSING |
| `grub-mkrescue` | MISSING |
| `xorriso` | `/usr/bin/xorriso` |
| `shellcheck` | MISSING |

## Interpretation

- Missing tools are not installed automatically.
- Tool presence alone does not verify versions, development headers, or compilation.
- Resource requirements must be estimated for the selected build, not assumed from a fixed disk threshold.
- Exit status 0 means the inventory ran, not that the host is build-ready.
