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

/* Fork agetty on the console tty (ttyS0 = the QEMU serial console).
 * agetty owns the tty, prints /etc/issue, and execs /bin/login, which
 * authenticates against /etc/shadow and execs the user shell. When the
 * login shell exits, agetty re-execs login; when agetty itself exits,
 * init respawns it below. Returns the child pid. */
static pid_t spawn_console(const char *tty) {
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
    execl("/sbin/agetty", "agetty", "-L", "ttyS0", "115200", "vt100",
          (char *)NULL);
    printf("init: exec agetty failed: %s\n", strerror(errno));
    _exit(127);
}

int main(void)
{
    pid_t rc_pid = -1;
    pid_t shell_pid = -1;

    console_stdio();
    printf("CLAY-INIT-UP pid=1\n");

    pseudo_fs();
    set_hostname();
    printf("init: proc/sys/dev mounted, hostname set\n");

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
            while (waitpid(-1, &st, WNOHANG) > 0)
                (void)st; /* orphan/task reaped — PID 1's duty, no zombies */
            /* console getty gone (exited, killed, reaped) -> respawn it */
            if (shell_pid > 0 && kill(shell_pid, 0) < 0 && errno == ESRCH) {
                shell_pid = -1;
                printf("CLAY-INIT-RESPAWN console getty exited\n");
            }
        }

        if (shell_pid < 0) {
            shell_pid = spawn_console("/dev/ttyS0");
            if (shell_pid < 0) {
                printf("init: fork failed (%s), retrying\n", strerror(errno));
                sleep(1); /* avoid a busy loop if fork keeps failing */
            }
        }

        sigsuspend(&base);
    }
}