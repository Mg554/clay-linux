/*
 * clay-privdrop — drop from root to an unprivileged user and exec a command.
 *
 * WHY THIS EXISTS
 * ---------------
 * The session must run as a normal user, and dropping privileges correctly means
 * three separate things, not one:
 *
 *   setgid()      before setuid(), while still root
 *   setuid()      real and effective
 *   setgroups()   the SUPPLEMENTARY groups
 *
 * The third is the one that is easy to miss and fatal here. /run/seatd.sock is
 * created mode 0770 owned by root:input, and connecting to a unix socket
 * requires WRITE permission on the socket inode -- so the session user's `input`
 * membership is the only thing that lets sway reach the seat. A privilege drop
 * that sets only uid and gid leaves the process with its primary group, the
 * seatd socket is unreachable, and the compositor dies with "no seat" while
 * every device and permission looks correct.
 *
 * WHY NOT su / runuser / setpriv
 * ------------------------------
 * They are all wrong here, in ways that are easy to discover the hard way:
 *
 *   busybox su     refuses to run without a controlling terminal ("Cannot drop
 *                  the controlling terminal"), and its behaviour depends on
 *                  which tty the session was launched from.
 *   busybox chpst  -u sets uid and gid but NOT supplementary groups -- exactly
 *                  the bug this program exists to avoid.
 *   setpriv        /usr/bin/setpriv is a symlink to busybox, and busybox's
 *                  setpriv implements only -d/--dump, --nnp, --inh-caps and
 *                  --ambient-caps. It has no --reuid, --regid or --init-groups
 *                  at all, so the util-linux invocation this script would
 *                  normally use dies with "unrecognized option '--reuid=1000'"
 *                  and the session never starts.
 *   runuser        the util-linux one is not installed by our util-linux build.
 *
 * Reading the supplementary groups from /etc/group rather than taking them as
 * arguments keeps /etc/group the single source of truth: the group that grants
 * seat access, the group that grants sound access, and the group the socket is
 * chowned to are then all changed in the same place.
 *
 * USAGE
 *   clay-privdrop --user=NAME [--group=NAME]... -- COMMAND [ARGS...]
 *
 * Exit status is the command's, so this is transparent to the caller.
 */

#include <errno.h>
#include <grp.h>
#include <stdarg.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

/* getgrouplist() needs this many gids; grow if a user is in more groups. */
#define INITIAL_NGROUPS 32

static void die(const char *fmt, ...)
{
	va_list ap;
	fprintf(stderr, "clay-privdrop: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
	exit(1);
}

/*
 * Look up every group NAME belongs to, in the order getgrouplist() gives them.
 * Supplementary groups are written into the process by setgroups(), and the
 * kernel caps the list at /proc/sys/kernel/ngids; getgrouplist() is the portable
 * way to ask the NSS what the answer should be, which matters because CLAY does
 * have other NSS sources configured.
 */
static int collect_groups(const char *user, gid_t primary, gid_t **out, int *out_n)
{
	gid_t *list;
	int n = INITIAL_NGROUPS, cap = INITIAL_NGROUPS, ret;

	for (;;) {
		list = calloc((size_t)cap, sizeof(gid_t));
		if (!list)
			die("out of memory");

		/*
		 * glibc's getgrouplist() contract, which is easy to get wrong: on
		 * failure it returns -1 and does NOT set errno. Instead it writes
		 * the number of groups the user actually belongs to into *ngroups.
		 * So "errno == ERANGE" is never true here, and code that checks for
		 * it -- as an earlier version of this file did -- treats every
		 * short buffer as a hard error and dies with the nonsensical
		 * message "getgrouplist(clay): Success".
		 *
		 * So on -1, trust *ngroups as the required size, grow, retry.
		 */
		ret = getgrouplist(user, primary, list, &n);
		if (ret >= 0)
			break;

		if (n <= cap) {
			free(list);
			die("getgrouplist(%s) failed (needs %d, have %d)", user, n, cap);
		}
		free(list);
		cap = n;
	}

	*out = list;
	*out_n = n < 0 ? 0 : n;
	return 0;
}

/*
 * Add one group by name, if the user is not already in it. Used for --group, so
 * a socket can be chowned to a group the user is not a member of and still be
 * reachable -- which is a legitimate arrangement: seatd's socket is
 * root:input 0770, and `input` membership is exactly what grants the connect.
 */
static int append_group(const char *name, gid_t **list, int *n, int *cap)
{
	struct group *gr;
	gid_t gid;

	gr = getgrnam(name);
	if (!gr)
		die("no such group: %s", name);
	gid = gr->gr_gid;

	for (int i = 0; i < *n; i++)
		if ((*list)[i] == gid)
			return 0;               /* already present */

	if (*n >= *cap) {
		int newcap = *cap * 2;
		gid_t *bigger = realloc(*list, (size_t)newcap * sizeof(gid_t));
		if (!bigger)
			die("out of memory");
		*list = bigger;
		*cap = newcap;
	}
	(*list)[(*n)++] = gid;
	return 0;
}

int main(int argc, char **argv)
{
	const char *username = NULL;
	const char *extra[16];
	int n_extra = 0;
	struct passwd *pw;
	uid_t uid;
	gid_t gid, *groups = NULL;
	int n_groups = 0, cap = INITIAL_NGROUPS;
	int i, argi = 1;

	if (geteuid() != 0)
		die("must be run as root (it is dropping privileges, not raising them)");

	for (; argi < argc; argi++) {
		if (!strncmp(argv[argi], "--user=", 7)) {
			username = argv[argi] + 7;
		} else if (!strncmp(argv[argi], "--group=", 8)) {
			if (n_extra >= (int)(sizeof(extra) / sizeof(extra[0])))
				die("too many --group arguments (max %zu)",
				    sizeof(extra) / sizeof(extra[0]));
			extra[n_extra++] = argv[argi] + 8;
		} else if (!strcmp(argv[argi], "--")) {
			argi++;
			break;
		} else {
			die("unexpected argument: %s", argv[argi]);
		}
	}

	if (!username)
		die("usage: clay-privdrop --user=NAME [--group=NAME]... -- CMD [ARGS...]");
	if (argi >= argc)
		die("no command given to run as %s", username);

	pw = getpwnam(username);
	if (!pw)
		die("no such user: %s", username);
	uid = pw->pw_uid;
	gid = pw->pw_gid;

	/* Sanity: refusing to "drop" to root is deliberate. A typo that resolved to
	 * uid 0 would leave the session privileged while the log claimed otherwise,
	 * which is the worst possible outcome for a tool whose only job is this. */
	if (uid == 0)
		die("refusing to run as %s: uid 0 is not a privilege drop", username);

	collect_groups(username, gid, &groups, &n_groups);
	cap = n_groups > INITIAL_NGROUPS ? n_groups : INITIAL_NGROUPS;
	for (i = 0; i < n_extra; i++)
		append_group(extra[i], &groups, &n_groups, &cap);

	/* Report the plan before acting; if the exec below fails, this is the only
	 * record of what was attempted. */
	fprintf(stderr, "clay-privdrop: %s (uid %u gid %u) groups:",
	        username, (unsigned)uid, (unsigned)gid);
	for (i = 0; i < n_groups; i++)
		fprintf(stderr, " %u", (unsigned)groups[i]);
	fprintf(stderr, "\n");
	fflush(stderr);

	/* Order matters and is not negotiable: supplementary groups and gid must
	 * both be set while we still have privilege, and setuid() last. */
	if (setgroups((size_t)n_groups, groups) != 0)
		die("setgroups: %s", strerror(errno));
	if (setgid(gid) != 0)
		die("setgid(%u): %s", (unsigned)gid, strerror(errno));
	if (setuid(uid) != 0)
		die("setuid(%u): %s", (unsigned)uid, strerror(errno));

	/* Verify rather than assume. A successful setuid() returning success but
	 * leaving privileges (which setuid() cannot do from a privileged start, but
	 * the point of a check is that it cannot be assumed) would be silent. */
	if (setuid(0) == 0)
		die("FATAL: still able to setuid(0) after dropping privileges");
	if (getuid() != uid || geteuid() != uid)
		die("uid did not change (uid %u euid %u, wanted %u)",
		    (unsigned)getuid(), (unsigned)geteuid(), (unsigned)uid);
	if (getgid() != gid || getegid() != gid)
		die("gid did not change (gid %u egid %u, wanted %u)",
		    (unsigned)getgid(), (unsigned)getegid(), (unsigned)gid);

	/* Reset the environment: HOME, USER, LOGNAME and SHELL still say root, and
	 * anything that reads them (including a shell rc, or sway's config exec)
	 * would otherwise write into root's home or assume uid 0. PATH is kept --
	 * the command is usually found via it. */
	{
		const char *home = pw->pw_dir ? pw->pw_dir : "/";
		if (setenv("HOME", home, 1) != 0 ||
		    setenv("USER", username, 1) != 0 ||
		    setenv("LOGNAME", username, 1) != 0 ||
		    setenv("SHELL", pw->pw_shell ? pw->pw_shell : "/bin/sh", 1) != 0)
			die("setting the environment: %s", strerror(errno));
	}

	execvp(argv[argi], &argv[argi]);
	die("cannot exec %s: %s", argv[argi], strerror(errno));
	return 127;
}
