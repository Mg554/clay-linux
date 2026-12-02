# Resume CLAY on the laptop (Debian 12 bookworm server)

Read it in the terminal with:  less /mnt/WD/testproject/RESUME-ON-LAPTOP.md
The full background is in docs/HOST-MIGRATION.md.

Updated 2026-12-02: the old-host instructions in A–C below are kept for the record, but
section D now describes the ACTUAL state of the tree. The old expectations (`ecc980b`,
image `93b356a8…`) were from the 2026-10-16 laptop migration and are no longer true.

The project is now public: https://github.com/Mg554/clay-linux — `main` is in sync with
`origin/main`. `Mg554/clayos` is a DIFFERENT project (a Debian blend); do not mix them up.

------------------------------------------------------------------
## A. On the OLD host (before unplugging)

The opencode service is already stopped, and nothing is building.

1. Exit Claude Code:                /exit
2. In every tmux/bash window:       cd ~
   (or just close tmux)
3. Flush and unmount the SSD:
        sync
        sudo umount /mnt/WD
    If it says "busy", see what still uses it:
        fuser -vm /mnt/WD
    then `cd ~` or close that program, and run umount again.
4. Unplug ONLY after umount finished with no error.
    The SSD is ext2 (no journal), so a clean unmount matters.

------------------------------------------------------------------
## B. On the LAPTOP: one-time setup

### B1. Check that it is x86_64 and has KVM
    uname -m                  # must print x86_64
    ls -l /dev/kvm            # must exist (if not, enable VT-x/AMD-V in BIOS)
    id -u                     # should print 1000 (see B4 if not)

### B2. Install the host tools
    sudo apt update
    sudo apt install qemu-system-x86 ovmf bubblewrap e2fsprogs mtools xorriso \
                     openssl gnupg git python3 make gcc
    sudo usermod -aG kvm $USER        # then log out and back in

Go must be 1.22 or newer (bookworm's own Go is 1.19, too old):
    sudo apt install -t bookworm-backports golang-1.22-go
    # needs this line in /etc/apt/sources.list first:
    #   deb http://deb.debian.org/debian bookworm-backports main
    export PATH=/usr/lib/go-1.22/bin:$PATH     # add to ~/.bashrc
    go version                                  # must be >= 1.22

User namespaces (bwrap needs them), must print 1:
    sysctl kernel.unprivileged_userns_clone

### B3. Mount the SSD at EXACTLY /mnt/WD
The path must not change: the toolchain has it compiled in.

    lsblk -f                          # find the ext2 partition and its UUID
    sudo mkdir -p /mnt/WD
    sudo blkid /dev/sdX1              # copy the UUID

Add this line to /etc/fstab (put in your UUID):
    UUID=<your-uuid>  /mnt/WD  ext2  defaults,nofail,x-systemd.device-timeout=10  0 2

Then:
    sudo systemctl daemon-reload
    sudo mount /mnt/WD
    ls /mnt/WD/testproject            # must list the project

### B4. Ownership
All files belong to UID 1000. If `id -u` printed something else:
    sudo chown -R $USER:$USER /mnt/WD/testproject

### B5. OVMF (UEFI firmware for QEMU)
The scripts expect these two files:
    ls /usr/share/OVMF/
    # need: OVMF_CODE.fd  and  OVMF_VARS.fd
If you only see the _4M names, add links:
    sudo ln -s OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd
    sudo ln -s OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd

------------------------------------------------------------------
## C. Restore the Claude session and resume

### C1. Install Claude Code and log in with the same account.

### C2. Copy the session from the SSD to your home folder
    mkdir -p ~/.claude/projects
    cp -a /mnt/WD/testproject/build/claude-carry/-mnt-WD-testproject ~/.claude/projects/

### C3. Resume
    cd /mnt/WD/testproject
    claude --resume
Pick the session about the CLAY review / M3 / migration.

### C4. Also install opencode and log in again
Do not copy the old opencode login files. Log in fresh.
Delegated work must still use FREE models only.

------------------------------------------------------------------
## D. Current state — what to tell an agent after it resumes

Say something like:
  "We are at v0.3.0 with the repo public; check the hardware and the current tree, then continue with Phase 14."

An agent should then measure these, not assume them:

    cd /mnt/WD/testproject
    export PATH=/usr/lib/go-1.22/bin:/sbin:/usr/sbin:$PATH
    git log --oneline -1          -> e699bee  (M7: README release line states gate verdict)
    git status --porcelain        -> empty   (clean tree; this file is committed)
    git remote -v                 -> origin https://github.com/Mg554/clay-linux.git
    git rev-parse HEAD            == git ls-remote origin refs/heads/main
    sha256sum build/phase2-native/clay.img
                                  -> c45e351cf716bc50aa937cae0101ce00cdeb00d15e3f7d2c3dcbfa7b3f2b5e4d

Where the project actually stands (measured, 2026-10-17):

  * Release **v0.3.0** (annotated tag, local + on GitHub). 144 signed `.clay` packages,
    GPT/UEFI image that installs onto a real disk and boots.
  * Daily loop green three consecutive runs: boot -> login -> clay-pkg sync ->
    install-remote -> publish v2 -> upgrade-all -> reboot -> version survives ->
    verify-installed clean over 145 packages. Image digest unchanged by every boot.
  * Release gate (build/scratch/m7/gate4.log): check-docs 0, fetch-sources 0
    (146 sources, 16 GPG-verified), verify-all **16 passed, 0 failed, 2 skipped**.
    Both skips are this host's glibc 2.36 being older than the GLIBC_2.38 the
    in-tree cross compiler needs; inside the CLAY rootfs that compiler runs.
  * Milestones M0–M7 are complete: M4 fixed clay-pkg (scripts/verify-clay-pkg.sh,
    56/0), M5 hardened the repo server, M6 proved the daily loop, M7 cleaned up
    the release verifiers and the README release line.

Still open / next work:

  * Roadmap v2 Phase 14 — D-Bus, Portals & Audio (`dbus-broker` leads, then
    pipewire, wireplumber, alsa-lib, portals, grim/slurp, wl-clipboard, wlsunset).
    Phases 15–18 (GTK3, networking/web, kernel rebuild + live ISO, stretch) follow.
  * `verify-iso.sh` is still RED — the El Torito image returns `EFI_NOT_FOUND`
    (Phase 17).
  * Reproducibility (H-6, a second independent build compared byte for byte) is
    NOT done and is not claimed by v0.3.0.
  * Known gaps: session runs as root; GLES2 renderer segfaults on softpipe so the
    session uses pixman; no notification daemon, launcher menu, compose keys or
    screenshot tool. See README §13 "Known gaps".

------------------------------------------------------------------
## E. Keep in mind
- Only one test VM at a time, even with 16 GB.
- Keep the laptop on AC power and do not let it sleep during a rebuild (hours).
- Use a good USB 3 port. A USB drop during a build can corrupt ext2.
- The SSD holds unencrypted private keys (keys/). The repo is now PUBLIC, but keys/
  is gitignored and was never committed — never force-add it.
- Read README.md §0 "THE LAW" before doing anything; update the README at the end
  of every session, and record failures as well as successes.
