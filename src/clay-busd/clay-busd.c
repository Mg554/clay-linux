/*
 * clay-busd — start a D-Bus broker the way systemd would.
 *
 * WHY THIS EXISTS
 * ---------------
 * dbus-broker is the D-Bus implementation CLAY uses, but it cannot start
 * itself: it is a pure message-bus with no ability to create its own socket. It
 * expects to inherit a listening socket and a controller, and the shipped
 * `dbus-broker-launch` is what normally arranges both.
 *
 * The launcher needs two things CLAY does not have:
 *
 *   1. libsystemd -- satisfied by building sd-bus out of systemd's sources.
 *   2. socket activation. launcher.c calls sd_listen_fds() and aborts with
 *      "No listener socket inherited" unless something handed it a listener.
 *
 * (2) is not really a systemd dependency, it is a convention: systemd passes
 * activated sockets in a socketpair-ish way -- fds starting at 3, announced by
 * the LISTEN_FDS/LISTEN_PID/LISTEN_FDNAMES environment variables, which
 * sd_listen_fds() reads. clay-busd implements exactly that convention, so the
 * upstream launcher runs unmodified and we get all of its real behaviour:
 * XML config parsing, the full policy language, at-console users, and service
 * activation wiring.
 *
 * A CLAY patch (sources/dbus-broker-optional-journal.patch) additionally makes
 * the journald log and the systemd Subscribe optional, because a bus that
 * refuses to start without a journal is worse than one that starts quietly.
 *
 * USAGE
 *   clay-busd --scope=system|user [--address=unix:path=PATH] [--config=PATH]
 *            [--machine-id=ID]
 *
 * With --address (the default) clay-busd creates the socket itself, which is
 * what CLAY wants: the bus lives at a known path rather than wherever a service
 * manager decided to put it.
 *
 * This process execs the launcher, so it *is* the bus's lifetime. Stopping the
 * bus means stopping this process.
 */

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

/* systemd hands activated sockets over starting at this fd (SD_LISTEN_FDS_START). */
#define LISTEN_FDS_START 3

static void die(const char *fmt, ...)
{
        va_list ap;
        va_start(ap, fmt);
        fprintf(stderr, "clay-busd: ");
        vfprintf(stderr, fmt, ap);
        fprintf(stderr, "\n");
        va_end(ap);
        exit(1);
}

/* Create every parent directory of a socket path. /run is a tmpfs mounted by
 * rc.boot, so nothing below it can be baked into the image. */
static void mkdir_parents(const char *path)
{
        char buf[512];
        size_t n = strlen(path);
        if (n >= sizeof(buf))
                die("socket path too long: %s", path);
        memcpy(buf, path, n + 1);
        for (size_t i = 1; i < n; i++) {
                if (buf[i] != '/')
                        continue;
                buf[i] = '\0';
                if (mkdir(buf, 0755) != 0 && errno != EEXIST)
                        die("mkdir %s: %s", buf, strerror(errno));
                buf[i] = '/';
        }
}

static void usage(void)
{
        fprintf(stderr,
                "usage: clay-busd --scope=system|user [--address=unix:path=PATH]\n"
                "                  [--config=PATH] [--machine-id=ID]\n");
        exit(2);
}

int main(int argc, char **argv)
{
        const char *scope = NULL, *address = NULL, *config = NULL, *machine_id = NULL;
        const char *path;
        struct sockaddr_un sa;
        int listener;
        char pidbuf[24];

        for (int i = 1; i < argc; i++) {
                if (!strncmp(argv[i], "--scope=", 8))     scope = argv[i] + 8;
                else if (!strncmp(argv[i], "--address=", 10)) address = argv[i] + 10;
                else if (!strncmp(argv[i], "--config=", 9))   config = argv[i] + 9;
                else if (!strncmp(argv[i], "--machine-id=", 12)) machine_id = argv[i] + 12;
                else usage();
        }
        if (!scope) usage();
        if (strcmp(scope, "system") && strcmp(scope, "user"))
                die("--scope must be 'system' or 'user'");

        /* Default config paths are dbus-broker-launch's own. */
        if (!config) {
                static char buf[256];
                snprintf(buf, sizeof(buf), "/usr/share/dbus-1/%s.conf",
                         strcmp(scope, "system") == 0 ? "system" : "session");
                config = buf;
        }

        if (!machine_id) {
                static char idbuf[64];
                FILE *f = fopen("/etc/machine-id", "r");
                if (!f)
                        die("no --machine-id and no /etc/machine-id "
                            "(the bus needs one to derive its identity)");
                if (!fgets(idbuf, sizeof(idbuf), f))
                        die("cannot read /etc/machine-id");
                fclose(f);
                idbuf[strcspn(idbuf, "\r\n")] = '\0';
                machine_id = idbuf;
        }

        if (address) {
                if (strncmp(address, "unix:path=", 10))
                        die("only unix:path= addresses are supported, got '%s'", address);
                path = address + 10;

                mkdir_parents(path);
                unlink(path);
                listener = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
                if (listener < 0)
                        die("socket: %s", strerror(errno));
                memset(&sa, 0, sizeof(sa));
                sa.sun_family = AF_UNIX;
                if (strlen(path) >= sizeof(sa.sun_path))
                        die("socket path too long: %s", path);
                strcpy(sa.sun_path, path);
                if (bind(listener, (struct sockaddr *)&sa, sizeof(sa)) != 0)
                        die("bind %s: %s", path, strerror(errno));
                /* 0777, as on every other distro: the socket is a meeting point,
                 * and the broker authenticates each client with SO_PEERCRED
                 * before applying policy. The policy is what actually decides
                 * who may do what. */
                if (chmod(path, 0777) != 0)
                        die("chmod %s: %s", path, strerror(errno));
                if (listen(listener, 64) != 0)
                        die("listen: %s", strerror(errno));

                /* systemd places activated sockets at fd 3 upward. The
                 * CLOEXEC above has to be cleared or the launcher would not
                 * inherit it across its own exec chain. */
                if (listener != LISTEN_FDS_START) {
                        if (dup2(listener, LISTEN_FDS_START) < 0)
                                die("dup2: %s", strerror(errno));
                        close(listener);
                }
                if (fcntl(LISTEN_FDS_START, F_SETFD, 0) < 0)
                        die("clearing FD_CLOEXEC: %s", strerror(errno));
        }

        /* Announce the socket the way systemd does. sd_listen_fds() checks that
         * LISTEN_PID, if present, equals our own pid -- that is what stops a
         * child from stealing its parent's descriptors. */
        if (address) {
                snprintf(pidbuf, sizeof(pidbuf), "%ld", (long)getpid());
                setenv("LISTEN_PID", pidbuf, 1);
                setenv("LISTEN_FDS", "1", 1);
                setenv("LISTEN_FDNAMES", "dbus", 1);
        }

        if (getenv("CLAY_BUS_DEBUG"))
                fprintf(stderr, "clay-busd: exec dbus-broker-launch "
                                "--scope %s --config-file %s\n", scope, config);

        execl("/usr/bin/dbus-broker-launch", "dbus-broker-launch",
              "--scope", scope, "--config-file", config, (char *)NULL);
        die("cannot exec /usr/bin/dbus-broker-launch: %s", strerror(errno));
        return 127;
}
