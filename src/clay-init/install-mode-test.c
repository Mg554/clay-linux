/* Targeted test for the installer-mode gate in clay-init.
 *
 * This links against the REAL install_target_is_disk() from init.c rather than a copy of
 * it. A test of a copy proves the copy works; the bug this guards against is precisely
 * that a plausible-looking copy behaves differently from the shipped code.
 *
 * The cases below are the contract:
 *
 *   - a real block device enables installer mode
 *   - "1" does NOT, which is what makes `clay.install=1` inert
 *   - a character device does NOT, so /dev/ttyS0 cannot select the installer
 *   - a regular file does NOT
 *   - a nonexistent path does NOT
 *   - the empty string does NOT
 *
 * Run inside the CLAY chroot (needs /dev to be present for the device cases):
 *   bash scripts/chroot-clay.sh /bin/sh -c '... /tmp/install-mode-test'
 */

#define main clay_init_main
#include "../../src/clay-init/init.c"
#undef main

#include <stdio.h>
#include <string.h>

static int fails = 0;

/* One assertion, one line, PASS or FAIL. The file already had this shape in expect(); the
 * one-shot rules below need it about twenty more times. */
static void check(int cond, const char *what)
{
    printf("  %s  %s\n", cond ? "PASS" : "FAIL", what);
    if (!cond)
        fails++;
}

/* --- H-1: the one-shot rules -------------------------------------------------------
 *
 * These link the REAL install_st_final() / install_st_may_start() / install_st_rate_ok()
 * out of init.c. The property under test is that installer mode happens AT MOST ONCE per
 * boot, and there are exactly two ways it could happen more than once: a refusal that is
 * retried, and a reaped installer that is started again. Both were live.
 *
 * The state is driven by hand rather than by forking real installers, because that is the
 * point: the rule has to be a thing that can be asked, not a thing that can only be observed
 * through fork(), mount() and a QEMU boot. The end-to-end half -- that the reaped pid really
 * is the installer and the fallback really is a getty -- is the B1 boot's job, and is
 * reported there, not claimed here.
 */
static void test_one_shot(void)
{
    printf("\n== H-1: installer mode happens at most once per boot ==\n");

    install_state_t s = { 1, 0, 0, 0 };
    check(install_st_may_start(&s), "with a clay.install= device and nothing else, the first "
                                    "attempt may start");
    s.refused = 1;            /* what spawn_installer() now sets on the conflict path */
    check(install_st_final(&s), "a refusal is FINAL");
    check(!install_st_may_start(&s), "a refused installer is NOT started again");
    check(install_st_final(&s) && !install_st_may_start(&s),
          "and it stays that way however many times it is asked");

    printf("\n-- (b) reaping the installer ends installer mode --\n");
    install_state_t r = { 1, 0, 0, 0 };
    check(install_st_may_start(&r), "the installer may start");
    r.reaped = 1;             /* set by the SIGCHLD loop, for ANY exit status */
    check(install_st_final(&r), "a reap is FINAL -- success or failure alike");
    check(!install_st_may_start(&r),
          "a SUCCESSFULLY reaped installer is NOT started again against the disk it wrote");

    printf("\n-- the latch is per boot, not permanent --\n");
    install_state_t fresh = { 1, 0, 0, 0 };
    check(install_st_may_start(&fresh),
          "a reboot with clay.install= again is a NEW attempt (nothing is persisted)");
    install_state_t inactive = { 0, 0, 0, 0 };
    inactive.reaped = 1;
    check(!install_st_may_start(&inactive),
          "with no clay.install= the installer is off whatever the other flags say");

    printf("\n-- (c) the respawn rate limit --\n");
    install_state_t t = { 1, 0, 0, 0 };
    check(install_st_rate_ok(&t, 100000), "the first attempt is never rate limited");
    t.last_start = 100000;
    check(!install_st_rate_ok(&t, 100000), "an immediate retry IS rate limited");
    check(!install_st_rate_ok(&t, 100000 + INSTALL_RESPAWN_MIN_SECS - 1),
          "one second short of the floor is still rate limited");
    check(install_st_rate_ok(&t, 100000 + INSTALL_RESPAWN_MIN_SECS),
          "exactly the floor is allowed through");
    check(INSTALL_RESPAWN_MIN_SECS == 2, "the floor is 2s, the same as the console getty's");

    printf("\n-- and both terminal states end in the same place: the getty --\n");
    /* install_st_may_start() going false is exactly what makes main() fall through to the
     * `else if (shell_pid < 0)` branch, which spawns agetty. That is the fallback. */
    install_state_t refused = { 1, 1, 0, 0 };
    install_state_t done = { 1, 0, 1, 0 };
    check(!install_st_may_start(&refused) && !install_st_may_start(&done),
          "refused AND reaped both fall through to the normal getty");
}

/* (a) is really two things: the refusal flag has to be SET by the storage-conflict branch, and
 * it has to be READ before anything is executed. The second half is install_argv(), the same
 * function spawn_installer() calls, so a test of it is a test of the shipped decision rather
 * than of a restatement of it. */
static int argv_has(char *const av[], const char *opt)
{
    for (int i = 0; av && av[i]; i++)
        if (strcmp(av[i], opt) == 0)
            return 1;
    return 0;
}

static int argv_val(char *const av[], const char *opt)
{
    for (int i = 0; av && av[i]; i++)
        if (strcmp(av[i], opt) == 0)
            return av[i + 1] ? 1 : 0;
    return 0;
}

static void test_argv(void)
{
    printf("\n== (a) a refused install assembles no command line at all ==\n");
    char *av[16];
    char guard[16];
    for (int i = 0; i < 16; i++) av[i] = guard;      /* poison: a refusal must not write here */
    guard[0] = 'X';

    check(install_argv(av, 16, "/dev/vdc", "/mnt/clay-packages/packages",
                       "/mnt/clay-packages/admin-password", /*blocked=*/1) == 0,
          "blocked=1 returns 0 -- nothing to execute");
    check(av[0] == guard,
          "blocked=1 wrote NOTHING into the argv (the refusal does not even assemble a command)");
    check(argv_has(av, "--target") == 0,
          "blocked=1 leaves no --target behind for anything else to pick up");

    printf("\n== and an unblocked install is exactly the argv it always was ==\n");
    check(install_argv(av, 16, "/dev/vdc", "/mnt/clay-packages/packages", "", 0) == 1,
          "blocked=0 returns 1");
    check(argv_has(av, "/usr/sbin/clay-install"), "argv[0] is the installer");
    check(argv_val(av, "--target"), "--target carries a value");
    check(strcmp(av[0], "/usr/sbin/clay-install") == 0 &&
          strcmp(av[1], "--target") == 0 &&
          strcmp(av[2], "/dev/vdc") == 0 &&
          strcmp(av[3], "--esp-size") == 0 && strcmp(av[4], "512") == 0 &&
          strcmp(av[5], "--packages") == 0 &&
          strcmp(av[6], "/mnt/clay-packages/packages") == 0 &&
          strcmp(av[7], "--yes") == 0 && av[8] == NULL,
          "no credential on the media -> the pre-existing argv, byte for byte, so the "
          "console prompt is still what a human gets");

    printf("\n== and a media-supplied credential is added as a PAIR ==\n");
    check(install_argv(av, 16, "/dev/vdc", "/mnt/clay-packages/packages",
                       "/mnt/clay-packages/admin-password", 0) == 1, "blocked=0 returns 1");
    check(argv_val(av, "--admin-password-file"),
          "--admin-password-file carries a value (an option name alone would swallow --yes)");
    check(strcmp(av[7], "--admin-password-file") == 0 &&
          strcmp(av[8], "/mnt/clay-packages/admin-password") == 0 &&
          strcmp(av[9], "--yes") == 0 && av[10] == NULL,
          "the pair is appended after --packages, and --yes stays last");

    printf("\n== an undersized buffer is a refusal, never a truncated command line ==\n");
    char *small[8];
    check(install_argv(small, 8, "/dev/vdc", "/mnt/clay-packages/packages", "", 0) == 0,
          "cap=8 returns 0 rather than writing past what was asked for");
    char *exact[11];
    check(install_argv(exact, 11, "/dev/vdc", "/mnt/clay-packages/packages",
                       "/mnt/clay-packages/admin-password", 0) == 1 && exact[10] == NULL,
          "cap=11 is exactly enough for the longest argv: argv[0] + 4 pairs + --yes + NULL");
    char *one_short[10];
    check(install_argv(one_short, 10, "/dev/vdc", "/mnt/clay-packages/packages",
                       "/mnt/clay-packages/admin-password", 0) == 0,
          "cap=10 is one short, and is REFUSED rather than writing the NULL out of bounds");
    char *no_pw[9];
    check(install_argv(no_pw, 9, "/dev/vdc", "/mnt/clay-packages/packages", "", 0) == 0,
          "cap=9 WOULD have fitted the credential-free argv, and is still refused: the "
          "floor is deliberately flat, so it cannot be wrong about which argv it is sizing");
}

static void expect_usable(int is_blk, unsigned long long bytes, int want,
                          const char *why)
{
    int got = install_target_usable(is_blk, bytes);
    if (got == want) {
        printf("  PASS  is_blk=%d bytes=%-12llu -> %d   (%s)\n", is_blk, bytes, got, why);
    } else {
        printf("  FAIL  is_blk=%d bytes=%-12llu -> %d, expected %d   (%s)\n",
               is_blk, bytes, got, want, why);
        fails++;
    }
}

static void expect(const char *path, int want, const char *why)
{
    int got = install_target_is_disk(path);
    if (got == want) {
        printf("  PASS  %-24s -> %d   (%s)\n", path && *path ? path : "(empty)",
               got, why);
    } else {
        printf("  FAIL  %-24s -> %d, expected %d   (%s)\n",
               path && *path ? path : "(empty)", got, want, why);
        fails++;
    }
}

int main(void)
{
    printf("== installer-mode gate ==\n\n");
    test_one_shot();
    test_argv();

    printf("\n== installer-mode device gate ==\n\n");

    printf("-- decision table: install_target_usable(is_blk, bytes) --\n");
    /* Every row of the decision, both directions. This is the part that decides whether a
     * boot enters installer mode, and it is exercised completely here. */
    expect_usable(1, 1, 1, "a block device with a size IS usable");
    expect_usable(1, 512ull << 30, 1, "a realistically sized disk IS usable");
    expect_usable(1, 0, 0, "a block device reporting zero bytes is NOT usable");
    expect_usable(0, 512ull << 30, 0, "a char/regular device with a size is NOT usable");
    expect_usable(0, 0, 0, "neither is not usable");

    printf("\n-- syscall layer: install_target_is_disk(path) --\n");
    expect("/dev/null", 0, "character device must NOT select the installer");
    expect("1", 0, "a bare flag must be inert -- the anti-typo property");
    expect("/etc/passwd", 0, "a regular file must NOT select the installer");
    expect("/dev/definitely-not-here", 0, "nonexistent path");
    expect("", 0, "empty value");

    /* The positive direction of the syscall layer needs a readable block device. This host
     * has none accessible to uid 1000 (/dev/sda, /dev/dm-*, /dev/zram0 are root:disk), and
     * mknod is denied. Reported as NOT COVERED rather than passed: the end-to-end positive
     * is proven by the B1 boot, where the guest has real virtio disks. */
    int have_blk = 0;
    for (int i = 0; i < 64 && !have_blk; i++) {
        char p[32];
        snprintf(p, sizeof(p), "/dev/loop%d", i);
        if (access(p, F_OK) == 0) have_blk = 1;
    }
    if (have_blk) {
        for (int i = 0; i < 64; i++) {
            char p[32];
            snprintf(p, sizeof(p), "/dev/loop%d", i);
            if (access(p, F_OK) != 0) continue;
            struct stat st;
            int want = (stat(p, &st) == 0 && S_ISBLK(st.st_mode)) ? 1 : 0;
            expect(p, want, "real block device");
            break;
        }
    } else {
        printf("  SKIP  positive syscall direction NOT COVERED: no readable block "
               "device on this host.\n"
               "        Covered instead by the B1 boot, where /dev/vd* are real virtio "
               "disks.\n");
    }

    printf("\n%s: %d failure(s)\n", fails ? "FAIL" : "PASS", fails);
    return fails ? 1 : 0;
}