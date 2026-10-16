# Moving CLAY to the 16 GB laptop

Written 2026-10-16 by Claude (the reviewer and supervisor), at HEAD `d85438d`.
This file is untracked. Commit it if you want to keep it.

## 0. Short version

1. On the **old** host: stop opencode, check that nothing is building or booting, then unmount the SSD cleanly (§1).
2. Copy the few things that are **not** on the SSD (§2).
3. On the **new** host: mount the SSD at **exactly `/mnt/WD`**, owned by UID 1000, and install the host tools (§3).
4. Run the post-move checks before you build anything (§4).
5. Then resume at "independently verify M3" (§6).

## 1. Before you unplug (old host)

The SSD is **ext2** (`/dev/sdb1`, 441 GB, 82 % used). ext2 has **no journal**. Pulling it out while anything is writing, or without unmounting, can corrupt it, and the fix is a long `fsck`.

- **Stop opencode.** Its agent loop runs in `opencode serve --service`, not in the window you see, so closing the TUI is not enough. Close your TUI, then stop the service (for example `systemctl --user stop` on its unit, or kill the `opencode serve --service` pid). It must not be in the middle of a QEMU boot or a build.
- **Check that nothing is running:**
  `pgrep -af 'qemu|chroot-pkg|mkunion|install.sh|cycle.sh|opencode'` must print nothing.
- **Record the baseline** that you will check again on the new host:
  ```
  cd /mnt/WD/testproject
  git log --oneline -1          # expect d85438d
  git status --porcelain        # expect only untracked docs files
  sha256sum build/phase2-native/clay.img
  # expect 93b356a8ded33b3c9b6464fa024c6dda549eeacea252e007fa57c0ca3f55929f
  ```
- **Unmount cleanly:** `sync && sudo umount /mnt/WD`. If it says "busy", find the holder with `fuser -vm /mnt/WD`. Never unplug a busy disk.

## 2. What is NOT on the SSD (copy it yourself)

| What | Where | Why it matters |
|---|---|---|
| Claude's memory for this project (the free-model rule, supervision rules) and the session transcripts | `~/.claude/projects/-mnt-WD-testproject/` | Your Claude account does **not** sync sessions; they are local files. Copy this folder to the same path on the new host, then run `cd /mnt/WD/testproject && claude --resume` and pick this session. The folder is named after the project path, so this only works if the path stays `/mnt/WD/testproject`. |
| opencode sessions and history (needed to check which model ran, see the free-model rule) | `~/.local/share/opencode/` (`opencode.db`) | Only needed for auditing old runs. New runs work without it. |
| opencode login and service config | `~/.config/opencode/` | **Do not copy credentials.** Log in again on the new host. |
| git identity | `~/.gitconfig` | Set `user.name Mg554` and your email again. |
| Host packages | — | Reinstall them (§3). |

Everything under `/mnt/WD/testproject` already travels with the SSD, including the git history, `keys/`, the toolchain, `rootfs/`, `packages/`, the release image and all scratch data.

## 3. New host requirements

**Hardware:** x86_64 only. The toolchain and the packages are x86_64. No `-march=native` was found, so a different CPU model is fine. Make sure virtualization is enabled in the firmware and `/dev/kvm` exists. Without KVM, the QEMU tests (B1 and the UEFI boots) are very slow.

**Mount point: keep `/mnt/WD/testproject` exactly.** This is the most important rule.
- The cross toolchain and the phase-2 build tree have absolute paths compiled in. A different path breaks builds in ways that are hard to see.
- Three scripts also hardcode the path: `scripts/p13-status.sh:8`, `scripts/check-docs.py:26` (as the default) and a comment in `scripts/gfx-capture.py:42`.
- Use a stable fstab line, by UUID (find it with `blkid`):
  ```
  UUID=<ssd-uuid>  /mnt/WD  ext2  defaults,nofail,x-systemd.device-timeout=10  0 2
  ```

**Ownership:** every file is owned by `1000:1000`. Give your laptop user UID 1000 (the default for the first user on Fedora), or run a one-time `sudo chown -R` on the tree. Builds run without sudo. Files you cannot write will make them fail late.

**SELinux:** the old host is Fedora with SELinux (`seclabel`). If the new host is also Fedora, run `sudo restorecon -R /mnt/WD` once in case QEMU or bwrap get denials. Otherwise nothing is needed.

**Packages (Fedora names):**
```
sudo dnf install qemu-system-x86 edk2-ovmf bubblewrap e2fsprogs mtools xorriso \
                 golang openssl gnupg2 git python3 make gcc
```
- `debugfs` and `e2fsck` come from e2fsprogs.
- The scripts read OVMF from `/usr/share/OVMF/` (Fedora provides it there as compatibility links).
- Unprivileged user namespaces must be enabled (bwrap): `sysctl user.max_user_namespaces` must be > 0.
- Add yourself to the `kvm` group if `/dev/kvm` is not readable.

**If the new host is Debian 12 (bookworm), as planned:**
```
sudo apt install qemu-system-x86 ovmf bubblewrap e2fsprogs mtools xorriso \
                 openssl gnupg git python3 make gcc
```
- **Go:** bookworm ships Go 1.19, but `src/clay-repo-server/go.mod` needs **Go ≥ 1.22**. Install `golang-1.22` (or newer) from bookworm-backports, or the official tarball from go.dev. Then check `go version`.
- **OVMF:** the scripts use `/usr/share/OVMF/OVMF_CODE.fd` and `OVMF_VARS.fd`. That is Debian's own directory. Bookworm's `ovmf` package may only have the `_4M` file names, so run `ls /usr/share/OVMF/` and, if needed, symlink the two names the scripts expect to the `_4M` files.
- **SELinux:** Debian has none, so skip `restorecon`.
- **User namespaces:** `sysctl kernel.unprivileged_userns_clone` must be 1 (bookworm's default).
- **`/tmp`:** bookworm keeps `/tmp` on disk, not in RAM, so the tmpfs limit below does not apply. It still needs about 10 GB free on the system disk.
- **Your user:** the first user on Debian is UID 1000, which matches the SSD. If your user has a different UID, use the `chown` above.
- **Mounting:** ext2 is supported out of the box. Add the same fstab line.

**`/tmp`:** `chroot-pkg-all.sh` must run with `TMPDIR=/tmp`, because bwrap cannot see host paths (see the M2 report). On Fedora, `/tmp` is a tmpfs of half the RAM, so 8 GB. That is enough, but keep other tools from filling it. On the old host, `/tmp/opencode` alone used 1.5 GB of the quota.

## 4. Post-move checks (before building anything)

```
cd /mnt/WD/testproject
sudo e2fsck -fn /dev/<ssd-partition>     # optional; run while unmounted, read-only check
git status --porcelain && git log --oneline -1
sha256sum build/phase2-native/clay.img   # must equal 93b356a8…f55929f
```
Then run the release gates read-only (same commands as in `build/scratch/m2/M2-REPORT.md`): `pkg-closure`, `verify-package-signatures` (expect 40/40 on the sweep and 144 signatures OK), and `check-docs`.

**Toolchain smoke test.** Do one tiny rebuild to prove the toolchain works on the new kernel:
`CLAY_PKGS="clay-init" TMPDIR=/tmp bash scripts/chroot-pkg-all.sh`
It must exit 0. Do not run `mkunion.sh` for this test, so the release image stays at the known hash.

Builds are **not byte-reproducible** yet (H-6). If you rebuild a package, its hash will differ from the old one. That is expected and not a migration fault.

## 5. Using the 16 GB

The old host failed at 02:03 on 2026-10-16 because two 1.5 GB QEMU guests ran at once on 3.7 GB RAM. 16 GB removes that pressure, but the real bug was the duplicate run, not the RAM size. Keep these rules anyway:

- **One QEMU per test at a time,** and one live `opencode run` per session. Sending a message into a busy session starts a parallel loop.
- Add a lock to the B1 harness (`flock` on a file under `build/scratch/m3/`) so that a second `install.sh` refuses to start.
- You can raise guest RAM to 2–4 GB and `make -j` to the laptop's core count. Leave about 4 GB for the desktop and `/tmp`.
- Fedora enables zram by default. Keep it.

**Disk:** 80 GB are free. `build/scratch` uses 241 GB. These are confirmed safe to delete: `build/scratch/m2/part2.ext4` (4.6 GB) and the `verify-uefi-boot.img` copy. Review the rest (`phaseF*`, `cycle-*.img`, `sig-root.img`) before deleting. Nothing in `build/scratch` is part of a release.

## 6. Resuming the project

**Status at the move:**
- M0, M1 and M2 are done and verified by Claude.
- M3: steps 1–4 are verified by Claude (commits `841b746`, `0b59619`, `7e4c65e`, plus my fix `d85438d`; image `93b356a8…`).
- After the 02:03 memory incident, opencode kept running on its own. It reran B1 and wrote `build/scratch/m3/M3-REPORT.md` (04:14), which says **3/3 cycles PASS, 0 failures**. The logs in `build/scratch/m3/b1/` agree on the surface (`CYCLE c3 rc=0`).
- **Claude has not independently verified M3 yet.** Cycle c1 from before 02:13 was invalid because of two writers. Check that the reported c1 is a fresh rerun.

**Next, in order:**
1. Independently verify M3: read the durable logs with debugfs, re-hash the image, check the timestamps against the incident, and check the opencode model in `opencode.db`.
2. Commit `docs/REVIEW-DIAGNOSIS.md` (and this file, if you want).
3. M4: clay-pkg (B-2, B-3, H-3, M-3).
4. M5: repo server (H-2).
5. M6: daily loop.
6. M7: release identity and docs (H-5, M-5). Then the optional M8 ISO.
7. Fix the open defect: live installs (`cp -a "$rstage/." /`) can clobber tracked files under `rootfs/`. Sway did this to `rootfs/etc/sway/config` during M2. Until it is fixed, run `git status` on `rootfs/` before every `mkunion.sh`.

**Rules that carry over:**
- Delegated coding runs use **free opencode models only**, passed with `--model` and checked in `opencode.db`. Never use the default paid model.
- No push and no tags without your say.
- Never boot or write `clay.img` directly. Use `scripts/boot-disposable.sh` and hash before and after.
- Never read or print `/etc/shadow`. Throwaway passwords stay mode 600 in scratch only.

## 7. Security of the SSD itself

The SSD holds **unencrypted private keys**:
- `keys/clay-release-ed25519.pem`
- `keys/clay-untrusted-test-ed25519.pem`
- the GnuPG secret keys in `keys/private-keys-v1.d/`
- three more copies of the dev Ed25519 key in `build/scratch` (finding M-4)
- the M3 throwaway password

So:
- Carry the SSD by hand, and do not plug it into machines you do not control.
- Delete the extra scratch key copies once M3 is verified.
- Later, consider moving the real release key off this disk (to a hardware token or an encrypted container). Treat the current keys as dev keys.
- If the SSD is lost, rotate the keys before any public release.

**Optional, later:** convert the SSD from ext2 to ext4 for a journal. Do this only with a full backup, and with `tune2fs -O extents,uninit_bg,dir_index,has_journal` followed by `e2fsck -fD`. It is not needed for the move.
