#!/usr/bin/env bash
# Read-only inventory, not a guarantee that a particular build will succeed.
# Run from any directory: bash scripts/host-audit.sh
set -eu
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
printf '# Host audit\n\n'
printf 'Generated (UTC): %s\n\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
printf 'Inventory only; requirements depend on the approved build approach.\n\n'
printf '## Platform and resources\n\n```text\n'
uname -sm
if [[ -r /etc/os-release ]]; then
    cat /etc/os-release
fi
printf '\nLogical CPUs: '
getconf _NPROCESSORS_ONLN
if [[ -r /proc/meminfo ]]; then
    grep -E '^(MemTotal|MemAvailable|SwapTotal):' /proc/meminfo
fi
printf '\nWorkspace filesystem (KiB):\n'
df -Pk "$project_root"
printf '\nKVM device: '
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    printf 'readable and writable (VM acceleration still needs testing)\n'
else
    printf 'not accessible; QEMU software emulation may still work\n'
fi
printf '```\n\n## Tools\n\n'
printf '| Tool | Executable path |\n|------|-----------------|\n'
for tool in bash gcc g++ make ld as ar git curl wget tar gzip bzip2 xz patch diff sed grep awk find python3 perl bison flex m4 gawk makeinfo autoconf automake cmake ninja bc cpio file readelf sha256sum gpg pkg-config qemu-system-x86_64 qemu-system-aarch64 qemu-img grub-mkrescue xorriso shellcheck; do
    if location=$(command -v "$tool"); then
        printf '| `%s` | `%s` |\n' "$tool" "$location"
    else
        printf '| `%s` | MISSING |\n' "$tool"
    fi
done
printf '\n## Interpretation\n\n'
printf '%s\n' '- Missing tools are not installed automatically.' '- Tool presence alone does not verify versions, development headers, or compilation.' '- Resource requirements must be estimated for the selected build, not assumed from a fixed disk threshold.' '- Exit status 0 means the inventory ran, not that the host is build-ready.'
