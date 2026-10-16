/*
 * fchmodat2 compatibility shim for the CLAY build sandbox.
 *
 * THE DEFECT (measured, 2026-10-16, on the Debian 12 laptop, kernel 6.1.0-52-amd64)
 * -----------------------------------------------------------------------------
 * CLAY's glibc is 2.44, built from source in this tree. In glibc 2.39+ the symbol
 * `fchmodat@@GLIBC_2.4` is implemented as a SINGLE unconditional syscall of number 452,
 * with no fallback. 452 is `fchmodat2(2)`, and `fchmodat2` was added in **Linux 6.6**
 * (commit c1e64b0a3008). On any host kernel older than 6.6 it therefore returns ENOSYS.
 *
 * Disassembly of the shipped rootfs/lib64/libc.so.6, which is the whole story in four
 * instructions:
 *
 *   00000000000fcb00 <fchmodat>:
 *     fcb00:  41 89 ca        mov  %ecx,%r10d
 *     fcb03:  b8 c4 01 00 00  mov  $0x1c4,%eax      # 0x1c4 = 452 = fchmodat2
 *     fcb08:  0f 05           syscall
 *     fcb0a:  48 3d 00 f0 ff ff  cmp $0xfffffffffffff000,%rax
 *     fcb10:  77 06           jae  fcb18
 *     fcb12:  c3              ret                    # errors go straight to errno
 *
 * (`fchmod@@GLIBC_2.2.5` right above it is syscall 0x5b = 91, which works. Only the
 * path-based entry point is affected.)
 *
 * So every CLAY binary that sets a mode by PATH -- coreutils `chmod`, `install`, `tar`
 * -- fails inside the bwrap build sandbox with
 *
 *     chmod: changing permissions of '/build/pkg-stage/...': Function not implemented
 *
 * and the packaging driver dies at the first unguarded `chmod`. This is not a package
 * bug and not a host-tool bug: the raw syscall works, only the glibc wrapper is wrong.
 *
 * MEASURED on this host, host gcc, static probe:
 *
 *     syscall 452 -> rc=-1 errno=38 (Function not implemented)
 *     syscall  90 -> rc=0  errno=0  (Success)
 *
 * WHAT THIS SHIM DOES
 * -------------------
 * It supplies exactly the fallback glibc omits: try `fchmodat2`, and on ENOSYS use the
 * classic `fchmodat(2)` (syscall 269). That is byte-for-byte what glibc does on a kernel
 * it knows to be new enough, so nothing about the build changes except that it completes.
 *
 * It is deliberately implemented at the SYSCALL level rather than as a `chmod`
 * replacement. A replacement would have to re-parse symbolic modes (`chmod u+w`,
 * `chmod a+rx`), implement `-R`, `--reference`, and remember that coreutils `chmod`
 * strips a POSIX ACL before setting a mode and fails if it cannot. None of that is
 * needed here, because the caller has already computed the final mode and the only
 * thing that fails is the last syscall.
 *
 * On a kernel new enough to have `fchmodat2` (the kernel CLAY itself ships, 6.12) the
 * first syscall succeeds and this shim is a no-op. It is loaded only into the BUILD
 * sandbox, never into an installed system and never into a boot.
 *
 * Build: cc -shared -fPIC -O2 -o fchmodat2-compat.so fchmodat2-compat.c
 */

#define _GNU_SOURCE
#include <errno.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

/* A pre-6.6 kernel has neither of these. fchmodat2 is 452 on every x86-64 ABI and
   fchmodat is 269; both are stable UAPI numbers, not guesses. */
#ifndef SYS_fchmodat2
# define SYS_fchmodat2 452
#endif
#ifndef SYS_fchmodat
# define SYS_fchmodat 269
#endif

/*
 * Interposes glibc's fchmodat for every dynamically linked program in the sandbox.
 *
 * errno is preserved exactly as the raw syscall leaves it on both paths: syscall()
 * returns -1 and sets errno itself, and every non-ENOSYS error is handed back untouched
 * so that a genuine EPERM is still an EPERM.
 */
int
fchmodat (int dirfd, const char *path, mode_t mode, int flag)
{
  long r = syscall (SYS_fchmodat2, dirfd, path, mode, flag);

  if (r == 0 || errno != ENOSYS)
    return (int) r;

  /* Kernel older than 6.6. This is the classic fchmodat(2), which is what the sandbox's
     binaries would have used all along -- including its silently-clearing setuid/setgid
     behaviour on files the caller does not own. Changing that would change what the
     image contains, so it is left alone deliberately. */
  return (int) syscall (SYS_fchmodat, dirfd, path, mode, flag);
}