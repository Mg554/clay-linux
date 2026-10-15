/* clay-init — CLAY's real PID 1 (Phase 6).
 *
 * A minimal but real init daemon, written in C and statically linked
 * against CLAY's glibc (zero runtime deps — nothing to mount before it
 * runs except what it mounts itself, and no libc loader to depend on).
 *
 * Responsibilities (all the things a shell proto-init cannot do properly):
 *   - own /dev/console as stdin/stdout/stderr (PID 1 is handed none)
 *   - mount proc/sysfs/devtmpfs on the real root
 *   - set the hostname from /etc/hostname
 *   - run /etc/rc.boot (network bring-up) as a detached child
 *   - spawn agetty on ttyS0 (the console) — agetty execs /bin/login, so the
 *     booted system has a real password-authenticated login (Phase 8); and
 *     respawn agetty if it exits (getty behaviour)
 *   - reap every orphan (waitpid loop on SIGCHLD) so no zombies ever live
 *   - act on classic init signals: SIGTERM/SIGQUIT -> poweroff,
 *     SIGINT -> reboot (ctrl-alt-del style)
 *
 * We boot via the initramfs /init which execs switch_root onto the real
 * disk image and then execs THIS binary as PID 1 (see chroot-build-kernel.sh).
 * The kernel's own init search is never used — switch_root is the handoff.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t do_reap = 0;   /* SIGCHLD seen */
static volatile sig_atomic_t do_halt = 0;   /* 1=poweroff 2=reboot */

static void on_chld(int sig) { (void)sig; do_reap = 1; }
static void on_term(int sig) { (void)sig; do_halt = 1; }
static void on_int(int sig)  { (void)sig; do_halt = 2; }

/* PID 1 is born with no file descriptors; pin stdio to /dev/console so
 * every printf lands on the serial line (console=ttyS0 in run-qemu.sh). */
static void console_stdio(void)
{
    int fd = open("/dev/console", O_RDWR);
    if (fd < 0)
        fd = open("/dev/ttyS0", O_RDWR);
    if (fd < 0)
        return;
    dup2(fd, 0);
    dup2(fd, 1);
    dup2(fd, 2);
    if (fd > 2)
        close(fd);
}

/* switch_root re-parents the initramfs's proc/sys/dev mounts, but init
 * must own them: if they are already there mount() fails with EBUSY,
 * which is fine — errors on these are never fatal. */
static void pseudo_fs(void)
{
    mount("proc", "/proc", "proc", MS_NOSUID | MS_NOEXEC | MS_NODEV, NULL);
    mount("sysfs", "/sys", "sysfs", MS_NOSUID | MS_NOEXEC | MS_NODEV, NULL);
    mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, NULL);
    /* /dev/pts (devpts) and /dev/shm (tmpfs) are deliberately NOT mounted here,
     * even though a session needs both. They are mounted by /etc/rc.boot, on
     * the real root, and that ordering is load-bearing:
     *
     * rc.boot re-mounts devtmpfs on /dev, which creates a *new* devtmpfs
     * instance. A devpts superblock mounted before that belongs to the old
     * devtmpfs: its ptmx device registers against a /dev that is no longer
     * mounted, so /dev/pts/ptmx is never created and every openpt() fails with
     * ENXIO ("out of pty devices") -- even though /dev/ptmx exists and
     * /proc/mounts claims devpts is mounted. init here never needs a pty or
     * shm, so deferring both to rc.boot costs nothing and is the only ordering
     * that works. See the devpts/shm blocks in scripts/init-etc.sh.
     */

    /* /run as tmpfs. This is the one pseudo-filesystem CLAY was missing, and
     * getting it wrong is not a tidiness problem -- it is a correctness one.
     *
     * /run is by definition per-boot, volatile state. Without a tmpfs, /run is
     * an ordinary directory on the read-write root filesystem, so everything
     * written into it SURVIVES THE REBOOT:
     *
     *   - a stale /run/seatd.sock whose inode still has SO_ACCEPTCON set from
     *     the previous boot, but with no process behind it. connect(2) then
     *     fails with ENXIO ("No such device or address") even though the file
     *     is present and lstat says it is a socket -- which reads as a
     *     permissions problem and sends you looking in entirely the wrong
     *     place.
     *   - stale sway-ipc.<uid>.<pid>.sock and *.lock files accumulate in
     *     /run/user/1000 across boots, so a "which compositor is this?"
     *     question has more than one answer.
     *   - a stale dbus socket, and any other runtime state a future daemon
     *     leaves behind.
     *
     * It is mounted here rather than in rc.boot because it must be in place
     * before anything that writes to it -- including the session runtime dir
     * and the seatd socket -- and because /run is empty in the image, so a
     * tmpfs here shadows nothing.
     *
     * Mounted with nosuid and nodev: nothing under /run is meant to be
     * executable, and no device node should appear there. Not nosuid-critical
     * like /dev/shm, since seatd is setuid-free and fusermount3 lives in
     * /usr/bin, but the flags cost nothing and match the other mounts above.
     *
     * Failure is ignored, exactly as the other mounts here are: if tmpfs is
     * unavailable the system still boots and /run still works, just without the
     * per-boot guarantee. clay-session checks and reports which of the two it
     * got, so a silent fallback does not look like success.
     */
    mount("tmpfs", "/run", "tmpfs", MS_NOSUID | MS_NODEV, "mode=0755");

    /* /tmp as tmpfs, mode 1777. Two defects fixed by one line.
     *
     * The MODE: /tmp was 0755 root:root, created by mkunion with the default
     * umask. That is not a multi-user /tmp -- it is a directory only root may
     * write -- and it produced a real, observable failure during Phase 15 Step 1,
     * when an unprivileged probe could not write a log file there and the
     * resulting "Permission denied" was read as a renderer crash. Every POSIX
     * program assumes /tmp is 1777 with the sticky bit; a distro that ships 0755
     * breaks them one at a time. The sticky bit is what makes the shared
     * directory safe: everyone may create, nobody may delete another's.
     *
     * The PERSISTENCE: like /run above, /tmp is per-boot state by definition. As
     * an ordinary directory on the read-write root it survived every reboot, so
     * whatever a crashed session left behind was still there next boot -- and
     * being readable by any user, that is both a stale-state problem and a small
     * information leak. /dev/shm already set the precedent in rc.boot (tmpfs,
     * mode=1777, nosuid, nodev); this is the same line for /tmp.
     *
     * nosuid and nodev for the same reason as /run: nothing under /tmp should be
     * executable or be a device node. mkunion also chmods the image's /tmp to 1777,
     * because between switch_root and this mount the directory from the image is
     * what is actually there, and it should not be briefly wrong.
     */
    mount("tmpfs", "/tmp", "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777");
}

static void set_hostname(void)
{
    char buf[64] = "";
    FILE *f = fopen("/etc/hostname", "r");
    if (f) {
        if (fgets(buf, sizeof(buf), f))
            buf[strcspn(buf, "\n")] = '\0';
        fclose(f);
    }
    if (buf[0])
        (void)sethostname(buf, strlen(buf));
}

/* Fork a child that owns `tty` (its own session, with the tty as controlling
 * terminal and as stdin/stdout/stderr) and execs it.
 *
 * Used for BOTH consoles: the agetty on the serial line and the graphical
 * session on tty1. Returns the child pid. */
/* login_env: give the child the environment a login shell would have provided.
 *
 * clay-install was written assuming it runs from a login shell -- a reasonable assumption
 * right up until installer mode runs it from PID 1 instead. /etc/profile exports
 *
 *     PATH="/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"
 *
 * and clay-install sets no PATH of its own. From a login, that PATH put sfdisk, partprobe,
 * mkfs.vfat and blkid on its lookup path. From init it does not, and the installer died at
 * its own preflight:
 *
 *     clay-install: required tool not found: sfdisk
 *
 * sfdisk IS in the image, at /usr/sbin/sfdisk. It was "not found" because nothing had put
 * /usr/sbin on PATH. TERM is set for the same reason: the credential prompt uses `stty
 * -echo`, which needs a terminal description.
 *
 * Set in the child, not in PID 1, so the console login and the graphical session keep the
 * environment they have always had.
 */
/* What actually changed, mechanically: clay-install reads INSTLOG_DIR and is a no-op without
 * it, so whatever environment the installer runs in is what decides whether a durable log
 * exists at all. This is that one variable. */
static char spawn_env_extra[160] = "";

static pid_t spawn_on_tty(const char *tty, char *const argv[], int login_env) {
    pid_t p = fork();
    if (p != 0)
        return p;
    /* child: own session so ^C/job control reach this console */
    (void)setsid();
    int fd = open(tty, O_RDWR);
    if (fd >= 0) {
        (void)ioctl(fd, TIOCSCTTY, 0);
        if (fd > 0) {
            dup2(fd, 0);
            dup2(fd, 1);
            dup2(fd, 2);
            if (fd > 2)
                close(fd);
        }
    }
    /* Report exec failure with write(2), not printf: this runs in a forked
     * child of PID 1 whose stdio buffers belong to init, and a diagnostic that
     * can be swallowed by buffering is worse than none. */
    if (spawn_env_extra[0])
        setenv("INSTLOG_DIR", spawn_env_extra, 1);
    if (login_env) {
        setenv("PATH", "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin", 1);
        setenv("TERM", "vt100", 1);
        setenv("HOME", "/root", 1);
    }
    execv(argv[0], argv);
    {
        char b[200];
        int n = snprintf(b, sizeof(b), "init: exec %s FAILED errno=%d (%s)\n",
                         argv[0], errno, strerror(errno));
        if (n > 0) (void)!write(2, b, (size_t)n);
    }
    _exit(127);
}

/* Fork agetty on the console tty (ttyS0 = the QEMU serial console).
 * agetty owns the tty, prints /etc/issue, and execs /bin/login, which
 * authenticates against /etc/shadow and execs the user shell. When the
 * login shell exits, agetty re-execs login; when agetty itself exits,
 * init respawns it below. Returns the child pid. */
static pid_t spawn_console(const char *tty) {
    pid_t p = fork();
    if (p != 0)
        return p;
    /* Child: own session, with the tty as controlling terminal AND as
     * stdin/stdout/stderr.
     *
     * TIOCSCTTY is not optional. login opens /dev/tty to prompt for the
     * password, and /dev/tty resolves through the controlling terminal. Without
     * a controlling terminal the username is read from the inherited stdio and
     * then the password read comes back empty, so every login fails with
     * "Login incorrect" and no "Password:" prompt ever appears.
     *
     * Do not "simplify" this into execv() with a literal argv, or into a shared
     * helper shared with the session spawn. Both were tried; agetty then exits
     * 1 immediately and silently, and the failure looks like a serial-console
     * problem rather than a spawn problem. This structure is the one that works.
     */
    (void)setsid();
    int fd = open(tty, O_RDWR);
    if (fd >= 0) {
        (void)ioctl(fd, TIOCSCTTY, 0);
        if (fd > 0) {
            dup2(fd, 0);
            dup2(fd, 1);
            dup2(fd, 2);
            if (fd > 2)
                close(fd);
        }
    }
    execl("/sbin/agetty", "agetty", "-L", "ttyS0", "115200", "vt100",
          (char *)NULL);
    printf("init: exec agetty failed: %s\n", strerror(errno));
    _exit(127);
}

/* Kernel command line flags, read once from /proc/cmdline.
 *
 * "clay.autostart=0"  do not start the graphical session on tty1; boot to a
 *                     text console only. The recovery path: if the compositor
 *                     or the GPU stack is broken, this still gets you a shell.
 * "clay.session=ttyN" use a console other than tty1.
 */
static int autostart_enabled = 1;
static char session_tty[32] = "/dev/tty1";

/* Installer mode. Opt-in, off by default, and deliberately hard to trigger by accident.
 *
 * The obvious spelling -- `clay.install=1` -- was rejected during design review because a
 * bare flag is the easiest possible thing to type by accident: a stale bootloader entry, a
 * copy-pasted kernel command line, a typo. Any of those would silently drop a normal machine
 * into an installer that writes to disks.
 *
 * So the flag's VALUE is the target device the operator is installing TO:
 *
 *     clay.install=/dev/vdc
 *
 * Entering installer mode now requires naming a disk, which is an act with consequences
 * rather than a token. `clay.install=1` does not enable the installer -- "1" is not a block
 * device, so it is refused and the boot proceeds to the normal locked login. Activation
 * cannot happen by accident, and cannot happen without stating an intent to destroy
 * something.
 *
 * The credential is NOT taken from the command line. /proc/cmdline is world-readable to
 * every local user and is captured by hypervisors, bootloaders and crash logs, so a password
 * there is a password published in at least four places. clay-install already owns the two
 * secure paths: an interactive TTY prompt (stty -echo) for a human at the console, and
 * --admin-password-file for unattended runs. This change adds no credential transport.
 *
 * See docs/installer-auth-architecture.md for the review that produced this shape.
 */
/* --- installer-mode state, and the rules that govern it ------------------------------
 *
 * Three defects lived in the two lines that used to do this. install_storage_blocked was
 * initialised to 0 and never assigned, so the storage-conflict branch printed a refusal and
 * then spawned the installer anyway -- the guard was a comment. install_mode was never
 * cleared, so every exit was followed by another installer against a disk that had just been
 * written. And there was no rate limit on that, while the getty branch two hundred lines away
 * had one.
 *
 * The rules are therefore separate small functions over an explicit state, and main() asks
 * them rather than reasoning inline. That is not style: fork(), mount() and execv() cannot be
 * exercised on a build host, so a rule that can only be observed through them is a rule with
 * no test -- and a test that re-derives the rule proves only the re-derivation.
 * install-mode-test.c links these exact functions.
 */
typedef struct {
    int active;        /* a clay.install= device was accepted on the kernel command line */
    int refused;       /* spawn_installer() declined to start an installer, by design */
    int reaped;        /* an installer process has been waited for */
    time_t last_start; /* when the last installer was started, for the rate limit */
} install_state_t;

static install_state_t install_st = { 0, 0, 0, 0 };

/* Seconds between two installer starts. Same floor and same reason as the console getty:
 * a spawn that fails instantly, every time, must not become a spin. */
#define INSTALL_RESPAWN_MIN_SECS 2

/* Is this boot finished with the installer?
 *
 * A refusal is an answer, not a transient failure: the storage relationship between the
 * target and the package media is a property of the command line and the disks, and it will
 * not change by asking again. A reap means the installer did whatever it was going to do --
 * including succeeding, which is the case that must never be followed by a second run against
 * the disk it just wrote.
 *
 * Only a fork() that failed leaves the installer eligible, and main() retries that with the
 * rate limit below. */
static int install_st_final(const install_state_t *s)
{
    return s->refused || s->reaped;
}

/* May an installer be started right now? */
static int install_st_may_start(const install_state_t *s)
{
    return s->active && !install_st_final(s);
}

/* The respawn floor. */
static int install_st_rate_ok(const install_state_t *s, time_t now)
{
    return s->last_start == 0 || (now - s->last_start) >= INSTALL_RESPAWN_MIN_SECS;
}

static char install_target[64] = "";
static char install_packages[64] = "";      /* package MEDIA device, explicit */
static char install_packages_dir[128] = ""; /* resolved <mnt>/packages */

/* Installer durable-log media, `clay.instlog=/dev/<block-device>`. Same shape and same
 * validation as clay.packages=, and separate from it on purpose: the log disk must be
 * READ-WRITE while the package media must be READ-ONLY, and conflating the two would either
 * silently drop the log or open the package media for writing.
 *
 * It is honoured only when installer mode is active and the device is neither the target nor
 * the package media; the conflict check in spawn_installer() enforces that. Nothing in the
 * boot path mounts it, so with the parameter absent the behaviour is exactly what it was. */
static char install_logdev[64] = "";
static char install_log_dir[128] = "";   /* resolved /mnt/clay-instlog */
static pid_t log_mount_pid = 0;          /* installer pid owning the log mount, 0 = none */

/* Decide whether a `clay.install=` value names a usable block device.
 *
 * Split out from read_cmdline() so the decision can be tested directly rather than by
 * copying it into a test -- a test of a copy proves the copy works.
 *
 * Returns 1 only for a real block device. Two things this deliberately rejects:
 *   - a value that is not a device at all ("1"), which is what makes `clay.install=1`
 *     inert rather than merely discouraged;
 *   - a character device that happens to exist (a tty, a null device), checked with
 *     BLKGETSIZE64 so the installer cannot be selected by naming /dev/ttyS0.
 */
/* The decision, with the syscall facts handed in.
 *
 * Separated from install_target_is_disk() so the decision table can be tested directly.
 * The syscall layer above it (stat, open, BLKGETSIZE64) cannot be exercised on a build
 * host without a readable block device, and pretending otherwise would be the same
 * vacuous pass this project keeps meeting: the honest split is "decision tested, syscall
 * layer covered by the B1 boot on real virtio disks".
 */
static int install_target_usable(int is_block_device, unsigned long long bytes)
{
    return is_block_device && bytes > 0;
}

static int install_target_is_disk(const char *path)
{
    struct stat st;
    unsigned long long bytes = 0;
    int fd;

    if (!path || !*path)
        return 0;
    if (stat(path, &st) != 0)
        return 0;
    if (!S_ISBLK(st.st_mode))
        return 0;
    fd = open(path, O_RDONLY | O_NONBLOCK);
    if (fd < 0)
        return 0;
    if (ioctl(fd, BLKGETSIZE64, &bytes) != 0)
        bytes = 0;
    close(fd);
    return install_target_usable(1, bytes);
}

/* Accept a boot parameter only when its value is a real block device with a non-zero size.
 * The same rule for the target and for the package media: naming a device is the operator
 * stating an intent, and anything less specific is refused rather than guessed at. */
static int install_dev_is_disk(const char *path)
{
    struct stat st;
    unsigned long long bytes = 0;
    int fd;
    if (!path || !*path || path[0] != '/')
        return 0;
    if (stat(path, &st) != 0 || !S_ISBLK(st.st_mode))
        return 0;
    fd = open(path, O_RDONLY | O_NONBLOCK);
    if (fd < 0)
        return 0;
    if (ioctl(fd, BLKGETSIZE64, &bytes) != 0 || bytes == 0) {
        close(fd);
        return 0;
    }
    close(fd);
    return 1;
}

/* Resolve a block device to the name of the TOPMOST whole disk it belongs to.
 *
 * Distinct device paths do NOT imply independent storage: /dev/vdc1 is a different device
 * from /dev/vdc and destroying the partition table of vdc destroys vdc1 with it. So the
 * comparison that matters is not "same device" but "same underlying disk", and every device
 * in a stack has to be reduced to its ancestor before the two can be compared.
 *
 * sysfs encodes that relationship as a real directory hierarchy: /sys/class/block/<part>
 * is a symlink into .../block/<disk>/<part>, so walking one level up from a partition lands
 * on its parent disk. Each step is accepted only if the candidate is itself a block device,
 * which is what stops the walk from wandering out of /sys/class/block at the top.
 *
 * Returns 0 on success, -1 if the device is not a block device or sysfs cannot be walked.
 * Callers must REFUSE on -1: an undetermined relationship is not a safe relationship.
 */
static int blockdev_whole_disk(const char *path, char *out, size_t outsz)
{
    char name[128], cand[128], link[320], resolved[512];
    const char *base;
    struct stat st;

    if (!path || !*path)
        return -1;
    if (stat(path, &st) != 0 || !S_ISBLK(st.st_mode))
        return -1;
    base = strrchr(path, '/');
    snprintf(name, sizeof(name), "%s", base ? base + 1 : path);
    if (name[0] == '\0')
        return -1;

    /* Two different things end a walk: reaching the top of the stack, and failing to
     * resolve. They must not look alike. The previous version used `break` for both, so a
     * realpath failure returned the PARTITION name as if it were a disk -- the caller then
     * compared two different strings, concluded the media and the target were independent,
     * and allowed the install. An unresolvable relationship is not an independent one. */
    int moved = 0;
    for (int i = 0; i < 32; i++) {
        snprintf(link, sizeof(link), "/sys/class/block/%s/..", name);
        if (realpath(link, resolved) == NULL)
            return -1;         /* could not resolve: refuse, do not guess */
        const char *rb = strrchr(resolved, '/');
        snprintf(cand, sizeof(cand), "%.*s", (int)sizeof(cand) - 1, rb ? rb + 1 : resolved);
        char chk[320];
        snprintf(chk, sizeof(chk), "/sys/class/block/%s", cand);
        if (access(chk, F_OK) != 0) {
            moved = 1; break;   /* parent is not a block device: top of stack */
        }
        if (strcmp(cand, name) == 0) {
            moved = 1; break;   /* walked into ourselves: top of stack */
        }
        snprintf(name, sizeof(name), "%s", cand);
    }
    if (!moved || name[0] == '\0')
        return -1;             /* exhausted the walk without ever reaching a clean top */
    snprintf(out, outsz, "%s", name);
    return 0;
}

/* Refuse when the package media and the install target share underlying storage. */
static int install_storage_conflicts(const char *a, const char *b)
{
    char da[128], db[128];
    if (blockdev_whole_disk(a, da, sizeof(da)) != 0)
        return -1;              /* undetermined: fail closed */
    if (blockdev_whole_disk(b, db, sizeof(db)) != 0)
        return -1;
    if (strcmp(da, db) == 0)
        return 1;
    return 0;
}

static void read_cmdline(void)
{
    FILE *f = fopen("/proc/cmdline", "r");
    if (!f)
        return;                       /* defaults are fine */
    char line[1024] = "";
    if (fgets(line, sizeof(line), f)) {
        if (strstr(line, "clay.autostart=0") || strstr(line, "clay.autostart=no"))
            autostart_enabled = 0;
        const char *ins = strstr(line, "clay.install=");
        if (ins) {
            const char *val = ins + strlen("clay.install=");
            size_t i = 0;
            while (val[i] && val[i] != ' ' && val[i] != '\n' && val[i] != '\r' &&
                   i < sizeof(install_target) - 1)
                i++;
            if (i > 0) {
                memcpy(install_target, val, i);
                install_target[i] = '\0';
                if (install_target_is_disk(install_target)) {
                    install_st.active = 1;
                } else {
                    /* Refuse loudly rather than silently. Someone who asked for the
                     * installer and did not get it must be able to tell the difference
                     * from a machine that simply booted normally. */
                    printf("init: clay.install=%s is not a block device; "
                           "installer mode NOT enabled\n", install_target);
                    install_target[0] = '\0';
                }
            }
        }
        {
            const char *lg = strstr(line, "clay.instlog=");
            if (lg && !install_logdev[0]) {
                const char *v = lg + strlen("clay.instlog=");
                size_t i = 0;
                while (v[i] && v[i] != ' ' && v[i] != '\n' && v[i] != '\r' &&
                       i < sizeof(install_logdev) - 1)
                    i++;
                if (i > 0) {
                    memcpy(install_logdev, v, i);
                    install_logdev[i] = '\0';
                    if (!install_dev_is_disk(install_logdev)) {
                        printf("init: clay.instlog=%s is not a block device; "
                               "no installer log media will be mounted\n",
                               install_logdev);
                        install_logdev[0] = '\0';
                    }
                }
            }
            const char *pk = strstr(line, "clay.packages=");
            if (pk) {
                const char *v = pk + strlen("clay.packages=");
                size_t i = 0;
                while (v[i] && v[i] != ' ' && v[i] != '\n' && v[i] != '\r' &&
                       i < sizeof(install_packages) - 1)
                    i++;
                if (i > 0) {
                    memcpy(install_packages, v, i);
                    install_packages[i] = '\0';
                    if (!install_dev_is_disk(install_packages)) {
                        printf("init: clay.packages=%s is not a block device; "
                               "no package media will be mounted\n", install_packages);
                        install_packages[0] = '\0';
                    }
                }
            }
        }
        const char *t = strstr(line, "clay.session=");
        if (t) {
            char *val = (char *)t + strlen("clay.session=");
            size_t i = 0;
            /* accept "tty2" or "/dev/tty2" */
            if (strncmp(val, "/dev/", 5) == 0)
                val += 5;
            while (val[i] && val[i] != ' ' && val[i] != '\n' && val[i] != '\r' &&
                   i < sizeof(session_tty) - 6)
                i++;
            if (i > 0) {
                memcpy(session_tty, "/dev/", 5);
                memcpy(session_tty + 5, val, i);
                session_tty[5 + i] = '\0';
            }
        }
    }
    fclose(f);
}

/* Fork the graphical session onto a virtual console.
 *
 * Not ttyS0: the serial getty is deliberately left running, so a compositor
 * that crashes or refuses to start still has a text-mode console to recover
 * on. A real distro puts its display manager on tty1 for the same reason.
 *
 * clay-session-run is a supervisor, not the compositor itself: it waits for
 * rc.boot to finish mounting /dev/pts and /dev/shm, and falls back to a shell
 * if the session cannot start. Returns the child pid. */
static pid_t spawn_session(void) {
    char *const av[] = { "/usr/bin/clay-session-run", "clay-session-run", NULL };
    return spawn_on_tty(session_tty, av, 0);
}

/* Installer mode entry point.
 *
 * PID 1 forks a child on the serial console and execs clay-install directly. The child is a
 * direct descendant of init, so it runs as uid 0, and spawn_on_tty() has already made the
 * console its controlling terminal with stdin/stdout/stderr on it.
 *
 * That combination is the entire reason this works: clay-install never authenticates anyone
 * (its credential check is `[ -t 0 ]`, not getuid()), so a privileged process on a TTY is
 * sufficient and no account credential is needed anywhere. Nothing is unlocked, and no
 * credential exists in the image.
 *
 * The target named on the kernel command line is passed explicitly, so the operator sees
 * which disk was selected rather than having one inferred.
 */
/* Release the installer log disk mount. Deliberately separate from release_pkg_mount(): the
 * log disk is read-write and has its own failure mode (a log that fails to write must be
 * reported, not silenced), and reusing the package-media helper would have coupled a failure in
 * one to the other. The same "must be the recorded owner" rule applies. */
static void release_log_mount(pid_t owner_pid, const char *why) {
    if (log_mount_pid == 0 || owner_pid != log_mount_pid)
        return;
    log_mount_pid = 0;
    if (umount2("/mnt/clay-instlog", MNT_DETACH) != 0)
        printf("init: WARNING: could not release installer log disk /mnt/clay-instlog after "
               "installer pid %d (%s): %s -- the mount is STILL ACTIVE and the next installer "
               "attempt may fail with EBUSY\n", (int)owner_pid, why, strerror(errno));
    else
        printf("init: released installer log disk /mnt/clay-instlog after installer "
               "pid %d (%s)\n", (int)owner_pid, why);
}

/* Package-media mount ownership.
 *
 * PID 1 mounts /mnt/clay-packages itself (spawn_installer, below) and shares its mount
 * namespace with the installer: there is no unshare() or CLONE_NEWNS anywhere in init. A
 * mount therefore outlives the installer that was reading it, and the next installer attempt
 * mounted onto the still-live mountpoint and failed with EBUSY.
 *
 * This holds the pid of the installer that owns the mount, set only after mount() succeeds and
 * cleared only by the umount that actually releases it. Zero means "this process owns no package
 * mount", so no cleanup path can ever unmount a filesystem it did not establish itself. */
static pid_t pkg_mount_pid = 0;

/* Releases the package-media mount if, and only if, this process mounted it.
 *
 * `why` is printed on both paths so the console records why the mount came down. A failure is
 * reported in full and the ownership state is cleared anyway: leaving it set would make every
 * later reap retry a umount against a mount that may since have been released some other way,
 * and would misreport the next installer's exit as owning a mount it never had. The caller keeps
 * the installer's exit status regardless -- this function returns void and cannot alter it.
 *
 * MNT_DETACH for the same reason the shutdown sequence already uses it: the installer has been
 * reaped, so nothing legitimate is reading the media any more, and a lazy detach guarantees the
 * mountpoint is actually free for the next attempt instead of leaking it again. */
static void release_pkg_mount(pid_t owner_pid, const char *why) {
    if (pkg_mount_pid == 0 || owner_pid != pkg_mount_pid)
        return;
    pkg_mount_pid = 0;
    if (umount2("/mnt/clay-packages", MNT_DETACH) != 0)
        printf("init: WARNING: could not release package media mount /mnt/clay-packages "
               "after installer pid %d (%s): %s -- the mount is STILL ACTIVE and the next "
               "installer attempt may fail with EBUSY\n",
               (int)owner_pid, why, strerror(errno));
    else
        printf("init: released package media mount /mnt/clay-packages after installer "
               "pid %d (%s)\n", (int)owner_pid, why);
}

/* Build the argv clay-install is started with. Returns 1 having written a NULL-terminated
 * argv into `av`, or 0 having written NOTHING and started nothing.
 *
 * Split out of spawn_installer() for the same reason install_target_usable() was split out of
 * install_target_is_disk(): this is the decision "does an installer get started at all", and
 * for one boot it is the ONLY thing standing between a refused pairing and a disk write. While
 * it was inlined it was unreachable from a test, which is exactly how it went on setting the
 * argv after printing a refusal.
 *
 * `blocked` is the storage-conflict verdict, and it is checked BEFORE the array is touched --
 * a refusal must not even assemble a command line, so there is nothing to exec by accident.
 *
 * Assembled rather than a literal, because --admin-password-file is CONDITIONAL and a literal
 * cannot express "maybe". It is inserted as a PAIR: clay-install's parser consumes two
 * arguments per option (`shift 2`), so an option name without its value would swallow the next
 * option as that value and install against a target read from --admin-password. */
static int install_argv(char *av[], int cap, const char *target, const char *pkgdir,
                        const char *pwfile, int blocked)
{
    int n = 0;
    if (blocked)
        return 0;
    /* 11 slots at the longest: argv[0], four fixed pairs, the conditional pair, --yes, and the
     * NULL that terminates it. */
    if (cap < 11)
        return 0;
    av[n++] = "/usr/sbin/clay-install";
    av[n++] = "--target";   av[n++] = (char *)target;
    av[n++] = "--esp-size"; av[n++] = "512";
    av[n++] = "--packages"; av[n++] = (char *)pkgdir;
    if (pwfile && pwfile[0]) {
        av[n++] = "--admin-password-file";
        av[n++] = (char *)pwfile;
    }
    av[n++] = "--yes";
    av[n] = NULL;
    return 1;
}

static pid_t spawn_installer(void) {
    /* argv[0] is the program path; the arguments follow directly.
     *
     * Two elements were wrong here on the first attempt and the positive boot control is
     * what found them: a duplicated "clay-install" string after argv[0], and a bare
     * positional target path. execv passes the array through verbatim, so that duplicate
     * arrived as $1 and the bare path as $2 -- and clay-install's parser starts at $1 and
     * rejects anything that is not a known option. The guest said:
     *
     *     clay-install: unknown argument: clay-install (try --help)
     *
     * Which is the control working: it refused to proceed on an argument it did not
     * understand, rather than installing against a guessed device. spawn_session() passes
     * a second "clay-session-run" element because that program ignores argv[0];
     * clay-install's parser does not, so the shape here has to be plain. */
    char pkgdir[128];
    int mounted_log = 0;
    int install_storage_blocked = 0;

    /* Where the credential may be found on the package media, if at all.
     *
     * <media>/admin-password, i.e. a sibling of the <media>/packages directory the archives
     * come from. It is read from the medium the operator assembled, it is never echoed, and it
     * never passes through /proc/cmdline (world-readable, captured by hypervisors, bootloaders
     * and crash logs) -- which is the property that makes this safe and the reason it exists
     * instead of a kernel-argument or a --admin-password on the command line, where `ps` would
     * show it. The content is never printed, here or by clay-install.
     *
     * Decided only after the mount above has succeeded, so the path is a real mounted file and
     * not a guess. Nothing about the boot changes when the file is absent: the interactive
     * prompt is what a human at the console gets, and it stays. */
    char pwfile[192];
    pwfile[0] = '\0';

    /* Package media. Explicit, or absent -- never inferred, and never /packages by
     * assumption. Mounted READ-ONLY: installing reads the media and writes nothing to it, and
     * a read-only mount makes that structural rather than a promise.
     *
     * The directory is RESOLVED and checked, not assumed: <mnt>/packages must exist. If it is
     * missing, --packages is simply not passed, and clay-install refuses before its first
     * destructive step rather than after. */
    /* Storage containment, checked BEFORE the installer starts, so a bad pairing never
     * reaches a destructive step at all. clay-install repeats the same check independently
     * immediately before wipefs; this is the early warning, that one is the guarantee. */
    if (install_packages[0]) {
        int _conflict = install_storage_conflicts(install_target, install_packages);
        if (_conflict != 0) {
            if (_conflict < 0)
                printf("init: cannot determine the storage relationship between %s and %s; "
                       "refusing to start the installer\n", install_target, install_packages);
            else
                printf("init: %s and %s share underlying storage (installing would destroy "
                       "the package media); refusing to start the installer\n",
                       install_target, install_packages);
            install_packages[0] = '\0';
            /* THIS is the line that was missing. Clearing install_packages only stopped the
             * media being mounted; the argv below is built from --target alone, and the guard
             * that reads install_storage_blocked sat between the two, so the installer ran
             * with no packages and wrote to the disk it had just been told to protect. Set the
             * flag here and the block at the argv assembles nothing. */
            install_storage_blocked = 1;
        }
    }

    pkgdir[0] = '\0';

    /* Durable installer log, mounted read-write: a log the installer cannot write is not a
     * log. Ordering matters -- a log device that IS the target or IS the package media is
     * refused, because mounting it here would mean the installer's diagnostics land on the
     * disk it is about to partition, or would open the read-only package media for writing.
     * The containment test is the whole-disk ancestry comparison, so a partition of the
     * target is caught as well. */
    if (install_logdev[0] && install_target[0] &&
        install_storage_conflicts(install_logdev, install_target) != 0) {
        printf("init: clay.instlog=%s shares underlying storage with the install target %s; "
               "NOT mounting an installer log disk\n", install_logdev, install_target);
        install_logdev[0] = '\0';
    }
    if (install_logdev[0] && install_packages[0] &&
        install_storage_conflicts(install_logdev, install_packages) != 0) {
        printf("init: clay.instlog=%s shares underlying storage with the package media %s; "
               "NOT mounting an installer log disk\n", install_logdev, install_packages);
        install_logdev[0] = '\0';
    }
    if (install_logdev[0]) {
        mkdir("/mnt/clay-instlog", 0755);
        if (mount(install_logdev, "/mnt/clay-instlog", "ext4", 0, NULL) != 0) {
            /* No MS_RDONLY on purpose. A failure here is visible and the installer still runs:
             * losing a log costs observability, and the console channel is still there. */
            printf("init: could not mount installer log disk %s (errno %d); the installer "
                   "will still run, without a durable log\n", install_logdev, errno);
        } else {
            mounted_log = 1;
            snprintf(install_log_dir, sizeof(install_log_dir), "/mnt/clay-instlog");
            /* Writable is verified, not assumed: instlog() checks INSTLOG_DIR with -w, and
             * claiming a durable log exists when the mount is read-only would be the same
             * silent-failure shape this whole exercise is fixing. */
            char chk[192];
            snprintf(chk, sizeof(chk), "%s/.clay-instlog-probe", install_log_dir);
            FILE *tf = fopen(chk, "w");
            if (tf) {
                fprintf(tf, "probe\n");
                fclose(tf);
                unlink(chk);
                snprintf(spawn_env_extra, sizeof(spawn_env_extra), "%s", install_log_dir);
                printf("init: installer durable log on %s -> %s\n",
                       install_logdev, spawn_env_extra);
            } else {
                printf("init: installer log disk %s mounted but NOT WRITABLE; the installer "
                       "will run without a durable log\n", install_logdev);
                mounted_log = 0;
                umount2("/mnt/clay-instlog", MNT_DETACH);
            }
        }
    }

    int mounted_pkg = 0;
    if (install_packages[0]) {
        mkdir("/mnt/clay-packages", 0755);
        if (mount(install_packages, "/mnt/clay-packages", "ext4", MS_RDONLY, NULL) != 0) {
            printf("init: could not mount package media %s (errno %d); "
                   "clay-install will refuse before touching %s\n",
                   install_packages, errno, install_target);
        } else {
            /* Ownership is claimed here, and only here: after mount() returned 0. A configured
             * clay.packages= path is not evidence that this invocation established a mount --
             * the mount above may have failed, and the failed case must not later be unmounted
             * as though it were ours. */
            mounted_pkg = 1;
            snprintf(install_packages_dir, sizeof(install_packages_dir),
                     "/mnt/clay-packages/packages");
            if (access(install_packages_dir, R_OK | X_OK) != 0) {
                printf("init: package media mounted but %s is missing; "
                       "clay-install will refuse before touching %s\n",
                       install_packages_dir, install_target);
            } else {
                snprintf(pkgdir, sizeof(pkgdir), "%s", install_packages_dir);
                printf("init: package media %s -> %s (read-only)\n",
                       install_packages, pkgdir);
                /* The credential, if the media carries one. Checked HERE, after the mount has
                 * succeeded and alongside the packages themselves, so "the medium provides the
                 * credential" is decided by the same act that decided the medium was readable.
                 *
                 * R_OK plus S_ISREG: access() alone would accept a DIRECTORY named
                 * admin-password, and head -n1 on a directory then fails inside clay-install
                 * with an error that names neither the media nor the mount. Absent means
                 * "prompt on the console", which is the pre-existing behaviour and stays it. */
                snprintf(pwfile, sizeof(pwfile), "/mnt/clay-packages/admin-password");
                struct stat pst;
                if (access(pwfile, R_OK) != 0 || stat(pwfile, &pst) != 0 ||
                    !S_ISREG(pst.st_mode)) {
                    pwfile[0] = '\0';
                } else {
                    printf("init: package media carries %s; clay-install will read the "
                           "administrator credential from it (contents not printed)\n", pwfile);
                }
            }
        }
    }

    char *av[16];
    if (!install_argv(av, 16, install_target, pkgdir, pwfile, install_storage_blocked)) {
        /* Leave the console to the normal login path so the operator sees the refusal and
         * a shell. No installer process is started, so nothing can reach a destructive step.
         * `refused` says this was a decision, so main() does not come straight back here. */
        install_st.refused = 1;
        if (mounted_log) { log_mount_pid = -1; release_log_mount(-1, "installer not started"); }
        if (mounted_pkg) { pkg_mount_pid = -1; release_pkg_mount(-1, "installer not started"); }
        return -1;
    }

    pid_t p = spawn_on_tty("/dev/ttyS0", av, 1);

    /* spawn_on_tty() returns as soon as fork() completes -- NOT when the installer exits. The
     * child is reaped much later, in the main loop's waitpid() block, and only there is it known
     * to be finished. So this is where ownership is recorded (the pid that will own the mount),
     * and where a spawn that never produced a child has to release it directly.
     *
     * A negative return means fork() itself failed: spawn_on_tty() has no other failure return,
     * because a failed execv is reported by the child and surfaces as exit status 127 at reap
     * time, not as a negative value here. Both cases release the mount, because in neither does
     * an installer exist to be reading the media. */
    if (!mounted_log)
        spawn_env_extra[0] = '\0';
    else
        log_mount_pid = (p > 0) ? p : -1;
    if (mounted_pkg) {
        if (p > 0) {
            pkg_mount_pid = p;
        } else {
            pkg_mount_pid = -1;
            release_pkg_mount(-1, "installer spawn failed");
        }
    }
    if (mounted_log && p <= 0) {
        log_mount_pid = -1;
        release_log_mount(-1, "installer spawn failed");
    }
    return p;
}

int main(void)
{
    pid_t rc_pid = -1;
    pid_t splash_pid = -1;
    pid_t shell_pid = -1;
    pid_t session_pid = -1;
    int session_done = 0;   /* latched once the tty1 supervisor has exited */
    int console_is_installer = 0; /* shell_pid holds the installer, not agetty */
    time_t getty_spawned_at = 0;

    console_stdio();
    pseudo_fs();
    /* Must be AFTER pseudo_fs(): it reads /proc/cmdline, and /proc is one of
     * the filesystems pseudo_fs() mounts. Reading it earlier silently fails
     * and every clay.* flag falls back to its default. */
    read_cmdline();
    printf("CLAY-INIT-UP pid=1\n");
    set_hostname();
    printf("init: proc/sys/dev mounted, hostname set\n");

      /* --- boot splash -----------------------------------------------------------
       * Started here, after /dev is mounted (it opens /dev/dri/card0) and before
       * anything else, so the screen shows the wordmark for the whole of the slow part
       * of the boot rather than a blank VGA text console.
       *
       * It is a separate process, not a function call, for one decisive reason: the
       * splash MODESETS. It picks a mode, allocates a dumb framebuffer and programs the
       * CRTC, and it cannot give that back. The moment sway starts it modesets too, and
       * the two must not overlap. So the splash owns the screen until the session is
       * about to take it, and PID 1 kills it at that point -- inside the guard that
       * spawns the session, which is the only place it is safe to do.
       *
       * If it cannot draw -- no /dev/dri, no connector, a binary that will not run -- it
       * says so on the console and exits 0. A splash must never be the reason a boot
       * fails. It must also never fail SILENTLY: the first version returned 0 without a
       * word, which is indistinguishable from a splash that worked and drew nothing. */
      splash_pid = -1;
      if (access("/usr/bin/clay-splash", X_OK) == 0) {
          splash_pid = fork();
          if (splash_pid == 0) {
              /* Own session, so the splash gets no controlling terminal: it draws, it
               * does not read. */
              setsid();
              execl("/usr/bin/clay-splash", "clay-splash", (char *)NULL);
              _exit(0);
          }
          if (splash_pid > 0)
              printf("init: boot splash started (pid %d)\n", (int)splash_pid);
      }

    /* Block handled signals; the main loop sleeps in sigsuspend(). */
    sigset_t base, mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGCHLD);
    sigaddset(&mask, SIGTERM);
    sigaddset(&mask, SIGQUIT);
    sigaddset(&mask, SIGINT);
    sigprocmask(SIG_BLOCK, &mask, &base);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_chld; sigaction(SIGCHLD, &sa, NULL);
    sa.sa_handler = on_term; sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGQUIT, &sa, NULL);
    sa.sa_handler = on_int;  sigaction(SIGINT, &sa, NULL);

    /* Boot script: /etc/rc.boot brings up lo + eth0 + DHCP and prints its
     * own markers. Runs detached; init reaps it via the SIGCHLD loop. */
    /* Report WHY the boot script is not being run.
     *
     * This test is what made an install fail silently. access(X_OK) is false both when
     * /etc/rc.boot does not exist and when it exists but cannot be executed, and the two
     * were indistinguishable from the console: the machine reached PID 1, printed nothing,
     * and respawned its console shell forever. An installed system hit the first case,
     * because no package carries the /etc overlay and the installer had not been taught to
     * deploy it. Distinguishing ENOENT from EACCES is the difference between "the installer
     * forgot a file" and "a package unpacked it with the wrong mode", and neither is
     * guessable from a boot log that says nothing. */
    struct stat st;
    if (access("/etc/rc.boot", F_OK) != 0) {
        printf("init: /etc/rc.boot is MISSING (%s) -- no network, no time, no session.\n",
               strerror(errno));
    } else if (access("/etc/rc.boot", X_OK) != 0) {
        printf("init: /etc/rc.boot exists but is not executable (%s) -- mode %o.\n",
               strerror(errno), (unsigned)(st.st_mode & 0777));
    }
    if (access("/etc/rc.boot", X_OK) == 0) {
        rc_pid = fork();
        if (rc_pid == 0) {
            execl("/bin/sh", "sh", "/etc/rc.boot", (char *)NULL);
            printf("init: exec rc.boot failed: %s\n", strerror(errno));
            _exit(127);
        }
        printf("init: rc.boot started (pid %d)\n", rc_pid);
    }

    for (;;) {
        if (do_halt) {
            int what = do_halt;
            do_halt = 0;
            printf("init: syncing and %s\n", what == 2 ? "rebooting" : "powering off");
            fflush(stdout);
            /* A clean shutdown, not just a sync().
             *
             * `sync()` flushes the page cache and leaves every filesystem MOUNTED, so
             * ext4 is still marked dirty and the next boot prints:
             *     EXT4-fs (vda2): recovery complete
             * That message is the evidence. It was observed on a real boot in Phase 16
             * Step 3, on a filesystem that had been synced and then rebooted, and it is
             * what "unclean" looks like from the outside -- so a shutdown that syncs
             * without unmounting is not a clean shutdown however carefully it syncs.
             *
             * The order below is the one a real init uses, and each step depends on the
             * previous one:
             *   1. stop the services that WRITE, or the unmount below can fail EBUSY on
             *      a filesystem a dying daemon still has open;
             *   2. unmount the pseudo-filesystems in reverse mount order;
             *   3. remount / read-only, which is the step that actually marks ext4 clean;
             *   4. sync, then reboot(2).
             *
             * Unmount failures are printed and ignored rather than fatal: /dev and
             * /proc in particular can legitimately refuse if something still holds them,
             * and a shutdown that refuses to shut down because of it is worse than one
             * that powers off with a stale tmpfs. What matters for the clean-unmount
             * claim is step 3, and that is reported explicitly either way. */
            kill(-1, SIGTERM);
            usleep(300 * 1000);
            kill(-1, SIGKILL);
            usleep(200 * 1000);

            /* Reverse mount order: everything mounted after / comes off first. */
            static const char *const unmounts[] = {
                "/run/user/1000", "/dev/pts", "/run", "/dev/shm", "/boot",
                "/sys/fs/cgroup", "/sys", "/proc",
                /* Package media, if an installer is still holding it at shutdown. Listed with
                 * the other mounts rather than special-cased; the loop already tolerates EINVAL
                 * and ENOENT, so a boot that never mounted it is unaffected. Ordered before /dev
                 * because it is an earlier mount. */
                "/mnt/clay-packages",
                /* The installer log disk, listed for the same reason and with the same
                 * tolerance: usually already released at reap time. */
                "/mnt/clay-instlog",
                "/dev",
            };
            for (size_t i = 0; i < sizeof(unmounts) / sizeof(unmounts[0]); i++) {
                if (umount2(unmounts[i], MNT_DETACH) != 0 && errno != EINVAL && errno != ENOENT)
                    printf("init: could not detach %s: %s\n", unmounts[i], strerror(errno));
            }
            /* Step 3: this is the one that marks the root filesystem clean. */
            if (mount(NULL, "/", NULL, MS_REMOUNT | MS_RDONLY, NULL) == 0)
                printf("init: root filesystem remounted read-only\n");
            else
                printf("init: WARNING: could not remount / read-only (%s) --"
                       " the next boot will run ext4 recovery\n", strerror(errno));
            fflush(stdout);
            sync();
            if (what == 2)
                (void)reboot(RB_AUTOBOOT);
            else
                (void)reboot(RB_POWER_OFF);
            /* fall through: if the reboot() call failed, keep going */
        }

        if (do_reap) {
            do_reap = 0;
            int st;
            pid_t w;
            while ((w = waitpid(-1, &st, WNOHANG)) > 0) {
                /* Report WHY a supervised console died. agetty and the session
                 * supervisor are expected to come and go (logout, crash); a bare
                 * "respawned" line hides the difference between "someone logged
                 * out" and "it exited immediately, every time", which is exactly
                 * the kind of bug that is otherwise invisible. */
                char why[32] = "?";
                if (WIFSIGNALED(st))
                    snprintf(why, sizeof(why), "signal %d", WTERMSIG(st));
                else if (WIFEXITED(st))
                    snprintf(why, sizeof(why), "exit code %d", WEXITSTATUS(st));
                /* Release the package-media mount once the installer that owned it has been
                 * reaped, i.e. once it is definitively finished reading the media. Doing this
                 * at spawn time would have been wrong: spawn_on_tty() returns at fork(), long
                 * before the child is done, and the mount would vanish from under a running
                 * install. `why` already carries the exit reason, so the release record names
                 * it; the exit status itself is reported by the lines below and is not touched
                 * here. */
                release_log_mount(w, why);
                release_pkg_mount(w, why);
                if (w == shell_pid && console_is_installer) {
                    /* The installer is finished, successfully or not. Installer mode is over
                     * for this boot, permanently.
                     *
                     * It used not to be. install_mode was cleared nowhere, so the very next pass
                     * through this loop started clay-install again against the disk it had just
                     * written -- and after a SUCCESSFUL install the only thing that had been
                     * stopping it was the interactive password prompt, so the second run wiped
                     * the machine the first one had built. A successful install is the case that
                     * matters most here and it was the one with no guard at all.
                     *
                     * Clearing shell_pid here hands the console to the getty on the next pass:
                     * the operator gets a login prompt, and the refusal or the result is on
                     * screen and in the durable log rather than in a respawn loop. */
                    printf("init: installer pid %d exited (%s); installer mode will NOT run "
                           "again on this boot\n", (int)w, why);
                    install_st.reaped = 1;
                    shell_pid = -1;
                    console_is_installer = 0;
                } else if (w == shell_pid)
                    printf("init: console getty pid %d exited (%s)\n", (int)w, why);
                else if (w == session_pid)
                    printf("init: %s session supervisor pid %d exited (%s)\n",
                           session_tty, (int)w, why);
            }
            /* console getty gone (exited, killed, reaped) -> respawn it */
            if (shell_pid > 0 && kill(shell_pid, 0) < 0 && errno == ESRCH) {
                shell_pid = -1;
                printf("CLAY-INIT-RESPAWN console getty exited\n");
            }
            /* The session supervisor is NOT respawned. When it exits it has
             * already dropped to an interactive shell on tty1 (that is its job
             * on failure), and restarting the compositor on top of a shell the
             * user is typing into would be hostile. `session_done` latches so
             * the spawn attempt below stays one-shot. */
            if (session_pid > 0 && kill(session_pid, 0) < 0 && errno == ESRCH) {
                session_pid = -1;
                session_done = 1;
            }
        }

        /* Installer mode replaces the console login, and ONLY the console login.
         *
         * agetty is what requires a credential. clay-install does not, so installer mode
         * substitutes the installer for the getty rather than running alongside it: two
         * writers on one console interleave, and the getty would still be presenting a
         * login prompt that is no longer the way in.
         *
         * When no clay.install= device was accepted this branch is skipped entirely and the boot is
         * exactly the boot that shipped before installer mode existed: agetty on ttyS0, both
         * accounts locked, no way in. And when installer mode has HAD its one attempt -- after
         * the installer is reaped, or after it refused -- this branch is skipped too, and the
         * boot finishes on a getty like any other. */
        if (shell_pid < 0 && install_st_may_start(&install_st)) {
            /* Rate-limit the installer exactly as the getty below is rate-limited: same floor,
             * same reason, same shape. With the one-shot latch in install_st the only way back
             * into this branch is a fork() that keeps failing, and without a floor that is a
             * spin that also floods the console. */
            if (!install_st_rate_ok(&install_st, time(NULL)))
                sleep(1);
            printf("init: installer mode requested, target %s\n", install_target);
            printf("init: the credential is read by clay-install; init never handles it\n");
            shell_pid = spawn_installer();
            install_st.last_start = time(NULL);
            console_is_installer = (shell_pid > 0);
            if (shell_pid < 0) {
                if (install_st.refused) {
                    /* A refusal by design. Falling through hands the console to the getty on the
                     * next pass, and install_st_final() keeps the installer out of the loop
                     * afterwards -- retrying could only reprint the same message. */
                    printf("init: installer NOT started; falling back to the console login "
                           "(installer mode will not be retried on this boot)\n");
                } else {
                    printf("init: fork failed (%s), retrying\n", strerror(errno));
                    sleep(1);
                }
            }
        } else if (shell_pid < 0) {
            /* Rate-limit the console getty. agetty exits immediately when it
             * reads EOF (a serial console with no input, or `</dev/null`), and
             * without a floor here PID 1 respawns it in a tight loop, burning a
             * core and filling the console with RESPAWN messages. Two seconds
             * is far below the notice threshold for a real logout/login cycle
             * and completely hides a spin. */
            if (getty_spawned_at) {
                time_t now = time(NULL);
                if (now - getty_spawned_at < 2) {
                    sleep(1);
                }
            }
            shell_pid = spawn_console("/dev/ttyS0");
            getty_spawned_at = time(NULL);
            if (shell_pid < 0) {
                printf("init: fork failed (%s), retrying\n", strerror(errno));
                sleep(1); /* avoid a busy loop if fork keeps failing */
            }
        }

        /* Start the graphical session on tty1, once. clay-session-run does its
         * own bounded wait for rc.boot's mounts, so there is no ordering race
         * with the boot script above. Only attempt it if the launcher is
         * actually installed: on an image without a GPU stack (or a kernel
         * build with no VT) this must be a no-op, not a respawn loop. */
        if (session_pid < 0 && !session_done && autostart_enabled &&
            access("/usr/bin/clay-session-run", X_OK) == 0 &&
            access(session_tty, F_OK) == 0) {
            /* Let the splash finish before sway takes the screen.
             *
             * WAIT for it, do not kill it. The splash owns a modeset and a framebuffer it
             * cannot give back, and it exits on its own when its animation completes. The
             * only thing PID 1 has to do is not start the compositor first.
             *
             * Both earlier versions got this wrong in instructive ways. The first put the
             * handover on the main loop, where it ran on the very first pass -- which is
             * satisfied by the guard above before rc.boot has even started -- so the
             * splash was SIGTERMed microseconds after being forked. The second moved the
             * block inside the guard, which is necessary and still not sufficient: the
             * guard passes on the first pass too, so the kill still happened instantly.
             * In both cases the boot log cheerfully said "splash started" and "splash
             * handed over" in the same breath, and nothing ever appeared on screen.
             *
             * The wait is bounded and the ceiling is longer than the animation, so a
             * splash that has already exited costs nothing and one that is wedged cannot
             * hold the boot hostage. If it is still alive at the ceiling it gets killed,
             * because a system that never reaches its desktop is worse than a system that
             * reaches it without a splash. */
            if (splash_pid > 0) {
                int waited = 0;
                for (;;) {
                    int st;
                    pid_t r = waitpid(splash_pid, &st, WNOHANG);
                    if (r == splash_pid) {
                        printf("init: boot splash finished after %d00ms\n", waited);
                        splash_pid = -1;
                        break;
                    }
                    if (waited >= 80) { /* 8.0s ceiling */
                        kill(splash_pid, SIGKILL);
                        printf("init: boot splash killed at the %d00ms ceiling\n", waited);
                        splash_pid = -1;
                        break;
                    }
                    usleep(100000);
                    waited++;
                }
            }
            session_pid = spawn_session();
            if (session_pid > 0)
                printf("init: graphical session on %s (pid %d)\n",
                       session_tty, (int)session_pid);
        }

        sigsuspend(&base);
    }
}