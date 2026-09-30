# 0012 — chronyd's rundir, and what a correct ISO still cannot do

Status: Phase 16 release freeze. Two findings from the final hardening pass, kept
together because both are about the difference between *a thing works* and *a thing is
verified to work*, and both were found by insisting on the second.

## 1. chronyd failed 1 boot in 3 because `/run` is a tmpfs

### Symptom

`CLAY-CHRONY-FAIL` on roughly one cold boot in three, which put the Phase 16 Step 1
guest suite at 25/27. `rc.boot` already detected the failure and reported it honestly,
which is why it was visible at all.

### The wrong explanation, and why it mattered

`/etc/chrony.conf` explained the failure as a network limitation:

> slirp answers DHCP and DNS inside the guest but does not relay UDP to arbitrary hosts,
> so a chronyd on this network will never complete a query to pool.ntp.org

That is wrong. Measured with chronyd actually running:

```
$ chronyc sources
^* time1.panq.nl         2   6   37   18   -9939ns[ -524us]  +/-  38ms
^- x.ns.gin.ntt.net      2   6   37   18   +4151us[+4151us]  +/- 124ms
^- time.cloudflare.com   3   6   37   18   -6022us[-6022us]  +/-  41ms
```

`^*` marks the source in use, reach 37 means it is answering, and three real servers are
reachable over QEMU user-mode networking. `local stratum 10` was never activated.

This is recorded at length because a wrong explanation of a real fault is worse than no
explanation: it points the next person at the network, and the network is fine.

### The actual cause

`/run` is a tmpfs that `clay-init` mounts at every boot. chronyd's rundir — where it puts
`chronyd.sock` and answers `chronyc` — is `/run/chrony`, and therefore gone the moment the
machine powers on. Nothing that ships in the image can recreate it, because the image's own
`/run` content is discarded when the kernel mounts the tmpfs over it.

Fix: `rc.boot` creates `/run/chrony` (and `/var/log/chrony`) before starting the daemon.

### The second defect: the diagnostic was thrown away

The old line was

```sh
chronyd >/dev/null 2>&1
```

which is the same mistake `clay-session-user` made with sway in Step 2: the one stream that
would have explained a 1-in-3 failure was the one stream discarded. It now runs as
`if ! chronyd 2>/tmp/chronyd.err` and prints the daemon's own message on failure. A daemon
that starts cleanly says nothing; one that fails now says why.

### Verification

Chronyd is a 1-in-3 flake, so a single passing run proves nothing. Three consecutive cold
boots of the full Step 1 suite, plus four earlier `chronyc` checks:

```
run 1  RESULT: 27 passed, 0 failed
run 2  RESULT: 27 passed, 0 failed
run 3  RESULT: 27 passed, 0 failed
```

## 2. The ISO is structurally correct and does not boot

### What was built

`scripts/mkiso.sh` produces a CD image from the same `inst-stage` tree that `mkunion.sh`
gates — the same 138 packages and the same compiled indexes — so it is a repackaging, not a
second unvalidated build. Its gates cover the new boot path: the kernel features the loop
mount needs (`CONFIG_BLK_DEV_LOOP`, `CONFIG_EXT4_FS`, `CONFIG_ISO9660_FS`, all `=y`, because
the initramfs ships no kernel modules at all), the initramfs applets the path calls, the
GRUB application, and the five files a boot reads, read back off the finished medium.

An ISO has no partition table, so the root filesystem travels as a file and the initramfs
loop-mounts it. That code (`CLAY-ROOT-ISO-OK`) lives in the initramfs and tries the real
partition first, so the disk path is untouched — `verify-uefi.sh` still boots 6/6.

### What does not work, established by bisection

`scripts/verify-iso.sh` boots the medium. It fails:

```
BdsDxe: failed to load Boot0002 "UEFI QEMU DVD-ROM" ... Not Found
```

What was ruled out, and how:

| Hypothesis | Result |
|---|---|
| Firmware lacks El Torito support | **No.** edk2's own `UefiShell.iso` boots on the same firmware. |
| The ISO structure is wrong | **No.** CLAY's catalog is the same shape as edk2's: validation entry `0x01`/`0xef`, initial entry `0x88`, media `0x00`, load size 0, no section header. edk2's shell binary dropped into *this* ISO boots it. |
| A flag combination is wrong | **No.** `-J`, `-R`, neither, `-boot-load-size`, `-boot-info-table` — all tried. libisofs writes load size 0 for an EFI entry regardless. |
| The GRUB image is malformed | **No.** It is a valid `EFI_APPLICATION` PE32+ binary and `verify-uefi.sh` boots it from a FAT ESP. |
| GRUB image over El Torito specifically | **Yes, this is where it fails.** Both `grub-mkimage` output and `mkunion.sh`'s `esp-bootx64.efi` behave identically: fine from an ESP, `EFI_NOT_FOUND` from an El Torito entry. |

Root cause not found. A correct medium, a correct El Torito record, and a firmware that
loads other EFI binaries from El Torito but not this one.

### Two claims that were removed because they were false

Both were in the first draft of `mkiso.sh` and neither survived checking:

- **"boots as a GPT hybrid, dd to a stick."** `-isohybrid-gpt-basdat` is accepted by this
  xorriso (1.5.8.pl02) and writes **nothing**: no `0x55AA` MBR signature at offset 510 and
  no `EFI PART` header at LBA 1. An option that is silently ignored, followed by an
  assertion about what it would have done, is worse than not passing it.
- **"boots via BIOS El Torito."** GRUB 2.14's `i386-pc/kernel.img` links `.text` at
  `0x9074` — the ELF header (`0x34`) and two program headers (`0x40`) sit inside the link
  address space — and `grub-mkimage` rejects that for a non-relocatable target. GRUB blames
  `ld.gold`, and that diagnosis is wrong too: the chroot has no `ld.gold`, only `ld.bfd`.
  `objcopy -O binary` gets past the check and then fails with "invalid ELF header", because
  the loader is reading an ELF that is no longer one. Not shippable, and unverifiable here
  since there is no BIOS to test on. This is pre-existing: `clay.img` has a GPT, an ESP and
  an all-zero MBR, so the raw disk image is UEFI-only too. The two media now match.

### Why the script still emits the ISO

Because the honest state is more useful than no artefact. The medium is complete and
verified to be complete; `verify-iso.sh` is the gate, it fails, and `mkiso.sh` prints the
bisection table rather than a success banner. Someone with hardware that boots such media
can finish the job; someone without it is not misled into thinking the work is done.

## 3. The general lesson

A gate that passes against a broken artefact is worse than no gate, and so is one that
fails against a good one. Three of the checks in this pass were wrong in one direction or
the other before they were right:

- `verify-repo.sh` required a bare `chronyd` line, so a *correct* `rc.boot` failed 17/18.
  Fixed by allowing the `if !` guard — and verified non-vacuous by deleting the line and
  confirming it still fails.
- The ISO's finished-medium gate used `isoinfo`, which is not installed here, so every
  check "passed" against a medium that was never inspected.
- The same gate matched a `basename` against output that `xorriso -ls` prints as a full
  path, so it rejected a complete ISO. Found by running the ISO, not by reading it.

In each case the fix was to make the assertion match the real artefact, and then to prove
the assertion still fails when the artefact is genuinely wrong.
