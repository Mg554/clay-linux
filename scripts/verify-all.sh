#!/usr/bin/env bash
# verify-all.sh — one-shot evidence collector for every achieved CLAY feature.
#
# Runs the existing per-feature verifiers in dependency order, greps the boot
# markers, prints a PASS/FAIL table, and exits nonzero if anything failed.
# Every FAIL comes with the build command that produces the missing piece, so
# the script doubles as a recovery map.
#
# Cost: two QEMU boots (the Phase 3 initramfs boot + the Phase 4 installed
# boot), ~1-3 min each, faster with /dev/kvm. Everything else is seconds.
#
# Usage: bash scripts/verify-all.sh
set -u
export LC_ALL=C
project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# One QEMU choice for every boot in this tree, resolved by probing `-netdev help`.
. "$project_root/scripts/lib/qemu.sh"
native_dir="$project_root/build/phase2-native"
log="$native_dir/boot-serial.log"

pass=0; fail=0; failed=()
report() { # name rc detail
    if [ "$2" -eq 0 ]; then
        printf 'PASS  %-36s %s\n' "$1" "$3"; pass=$((pass+1))
    else
        printf 'FAIL  %-36s %s\n' "$1" "$3"; failed+=("$1"); fail=$((fail+1))
    fi
}

# --- prerequisite tools -----------------------------------------------------
bwrap=$(command -v bwrap)
# "a qemu-system-x86_64 exists" was never the prerequisite: every boot below attaches
# `-netdev user`, and a QEMU built without slirp cannot run any of them -- so this row used to
# report PASS on a host where the boot tests were unrunnable. Ask the resolver instead; its own
# stderr explains any refusal.
qemu=$(clay_resolve_qemu 2>/dev/null || true)
report "host: bwrap"              $([ -n "$bwrap" ]; echo $?) "user-ns chroot jail (scripts/chroot-clay.sh)"
report "host: qemu-system-x86_64" $([ -n "$qemu" ]; echo $?) \
    "${qemu:-none with -netdev user} — boot tests (scripts/run-qemu.sh)"

# --- Phase 1: cross toolchain ----------------------------------------------
out=$(bash "$project_root/scripts/verify-hello.sh" 2>&1); rc=$?
report "P1 cross toolchain (verify-hello)" $rc \
    "$(printf '%s' "$out" | grep -o 'PASS.*' | head -1)  [scripts/verify-hello.sh]"

# --- Phase 2: chroot self-hosting + base packages ---------------------------
out=$(bash "$project_root/scripts/chroot-clay.sh" --smoke 2>&1); rc=$?
report "P2 bwrap chroot smoke (CHROOT-OK)" $rc \
    "uid-0-inside rootfs shell  [scripts/chroot-clay.sh --smoke]"

out=$(bash "$project_root/scripts/chroot-clay.sh" /usr/bin/gcc -dumpmachine 2>&1); rc=$?
report "P2 native gcc in chroot" $rc \
    "${out:-?} (native; no clay vendor — that's only in cross --target names)"

ok=1; [ -x "$project_root/rootfs/usr/bin/vim" ] || ok=0
report "P2 base packages in rootfs" $(( ok ? 0 : 1 )) \
    "$([ $ok -eq 1 ] && echo '/usr/bin/vim present' || echo 'missing — run chroot-base-packages.sh')"

# --- Phase 3: kernel + initramfs + boot in QEMU -----------------------------
has=1; [ -s "$native_dir/bzImage" ]           || { has=0; echo "no bzImage — run chroot-build-kernel.sh"; }
[ -s "$native_dir/initramfs.cpio.gz" ]        || { has=0; echo "no initramfs.cpio.gz — run chroot-build-kernel.sh"; }
if [ "$has" -eq 1 ]; then
    out=$(timeout 300 bash "$project_root/scripts/run-qemu.sh" 2>&1); rc=$?
    net=$(grep -c 'CLAY-NET-OK' "$log" 2>/dev/null || true)
    report "P3 plain initramfs boot" $rc \
        "$(printf '%s' "$out" | grep -o 'PASS.*' | head -1)  [scripts/run-qemu.sh]"
else report "P3 plain initramfs boot" 1 "missing artifacts"; fi

# --- Phase 4: packages + installer image + installed boot -------------------
out=$(bash "$project_root/scripts/pkg-closure.sh" "$project_root/packages" 2>&1); rc=$?
report "P4 package closure" $rc \
    "$(printf '%s' "$out" | grep -o 'PASS.*' | head -1)  [scripts/pkg-closure.sh packages]"

n_pkgs=$(ls "$project_root"/packages/*.clay 2>/dev/null | wc -l)
report "P4 packages present" $(( n_pkgs >= 20 ? 0 : 1 )) \
    "${n_pkgs} .clay packages (need >= 20)  [scripts/chroot-pkg-all.sh]"

has=1; [ -s "$native_dir/clay.img" ] || { has=0; echo "no clay.img — run mkunion.sh"; }
if [ "$has" -eq 1 ]; then
    out=$(timeout 300 bash "$project_root/scripts/run-qemu.sh" --installed 2>&1); rc=$?
    report "P4 installed-disk boot" $rc \
        "$(printf '%s' "$out" | grep -o 'PASS.*' | head -1)  [scripts/run-qemu.sh --installed]"
else report "P4 installed-disk boot" 1 "missing artifacts"; fi

# --- Phase 5: networking in the booted system -------------------------------
net=$(grep -c 'CLAY-NET-OK' "$log" 2>/dev/null || true)
report "P5 DHCP network up in guest" $(( net >= 1 ? 0 : 1 )) \
    "$([ "$net" -ge 1 ] && echo 'CLAY-NET-OK in boot log; ip route/nslookup probe: see handbook' || echo 'no CLAY-NET-OK — rerun --installed boot')"

# --- Phase 6: real init daemon (clay-init) ----------------------------------
initup=$(grep -c 'CLAY-INIT-UP' "$log" 2>/dev/null || true)
init_static=0
[ -x "$native_dir/inst-stage/usr/sbin/init" ] \
    && file -b "$native_dir/inst-stage/usr/sbin/init" 2>/dev/null | grep -q 'statically linked' \
    && init_static=1
report "P6 real init (clay-init)" $(( initup >= 1 && init_static == 1 ? 0 : 1 )) \
    "$([ "$initup" -ge 1 ] && [ "$init_static" -eq 1 ] && echo 'CLAY-INIT-UP as PID 1; static /usr/sbin/init' || echo "no marker (log=$initup static=$init_static) — rerun clay-init pkg + mkunion")"

# --- Phase 8: real user accounts (getty/login + installed workflows) -----------
out=$(bash "$project_root/scripts/verify-login.sh" 2>&1); rc=$?
report "P8 accounts login (verify-login)" $rc \
    "$(printf '%s' "$out" | grep -oE '[0-9]+ passed[^;]*' | head -1)  [scripts/verify-login.sh]"

out=$(bash "$project_root/scripts/verify-uefi.sh" 2>&1); rc=$?
report "P8 UEFI GRUB self-boot (verify-uefi)" $rc \
    "$(printf '%s' "$out" | grep -oE '[0-9]+ passed[^;]*' | head -1)  [scripts/verify-uefi.sh]"

# --- Phase 9: package signing enforcement + on-box package mgmt (clay-pkg) ----
out=$(bash "$project_root/scripts/verify-signing.sh" 2>&1); rc=$?
report "P9 signing + clay-pkg (verify-signing)" $rc \
    "$(printf '%s' "$out" | grep -oE '[0-9]+ passed[^;]*' | head -1)  [scripts/verify-signing.sh]"

# --- Phase 10: installed-system workflows (clay-pkg remote) ----------------
out=$(bash "$project_root/scripts/verify-phase10.sh" 2>&1); rc=$?
report "P10 installed workflows (verify-phase10)" $rc \
    "$(printf '%s' "$out" | grep -oE '[0-9]+ passed[^;]*' | head -1)  [scripts/verify-phase10.sh]"

# --- Phase 11: repo server (clay-repo-server) -------------------------------
out=$(bash "$project_root/scripts/verify-repo.sh" 2>&1); rc=$?
report "P11 repo server (verify-repo)" $rc \
    "$(printf '%s' "$out" | grep -oE '[0-9]+ passed[^;]*' | head -1)  [scripts/verify-repo.sh]"

# --- M7: the two site-policy lists agree (mkunion stages what clay-install reads) -------
out=$(bash "$project_root/scripts/verify-site-policy.sh" 2>&1); rc=$?
report "M7 site-policy lists agree (verify-site-policy)" $rc \
    "$(printf '%s' "$out" | grep -oE '[0-9]+ passed[^;]*' | head -1)  [scripts/verify-site-policy.sh]"

# --- verdict ----------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -gt 0 ]; then
    printf 'Failed: %s\n' "${failed[*]}"
    exit 1
fi
echo "ALL FEATURES VERIFIED"
exit 0