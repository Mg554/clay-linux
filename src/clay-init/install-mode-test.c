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