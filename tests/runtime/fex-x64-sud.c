/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Linux x86-64 guest, not a Windows or host program. Build with
 * x86_64-linux-gnu-gcc -O2 -Wall -Wextra -Werror fex-x64-sud.c -o sud
 * and run in the runner's read-only sysroot with FEXDARWIN_LKD=1.
 * The range is defined by the address AFTER the syscall instruction.
 */
#define _GNU_SOURCE
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

#if !defined(__x86_64__) || !defined(__linux__) || SYS_clock_gettime != 228
#error Requires the Linux x86-64 clock_gettime ABI
#endif
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "sud:%d: %s failed\n", __LINE__, #x); exit(1); } } while (0)

extern long read_clock(long id, struct timespec *ts);
extern const char resume_clock[];
__asm__(".text\n.globl read_clock\nread_clock:\n"
        "mov $228,%eax\n syscall\n.globl resume_clock\nresume_clock:\n ret\n");

/* The kernel reads just the low byte on this little-endian guest. */
static volatile sig_atomic_t selector, seen, wrong;

static void dispatched(int sig, siginfo_t *info, void *context)
{
    ucontext_t *u = context;
    selector = SYSCALL_DISPATCH_FILTER_ALLOW; /* libc's rt_sigreturn */
    if (sig != SIGSYS || info->si_code != 2 /* SYS_USER_DISPATCH */ || info->si_syscall != SYS_clock_gettime ||
        info->si_arch != 0xc000003e /* AUDIT_ARCH_X86_64 */ || info->si_call_addr != resume_clock ||
        (uintptr_t)u->uc_mcontext.gregs[REG_RIP] != (uintptr_t)resume_clock ||
        u->uc_mcontext.gregs[REG_RAX] != SYS_clock_gettime) wrong = 1;
    seen++;
}

static void check_selector_fault(int unreadable)
{
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        struct timespec ts;
        unsigned char *p = mmap(NULL, 16384, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) _exit(2);
        *p = 2; /* neither ALLOW nor BLOCK */
        if (unreadable && mprotect(p, 16384, PROT_NONE)) _exit(3);
        if (prctl(PR_SET_SYSCALL_USER_DISPATCH, PR_SYS_DISPATCH_ON, 0UL, 0UL, p)) _exit(4);
        read_clock(CLOCK_BOOTTIME, &ts);
        __builtin_trap(); /* unexpected return: SIGILL, never one of the expected signals */
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == (unreadable ? SIGSEGV : SIGSYS));
}

int main(void)
{
    struct sigaction sa = { .sa_sigaction = dispatched, .sa_flags = SA_SIGINFO };
    struct timespec ts = { -1, -1 };
    uintptr_t pc = (uintptr_t)resume_clock;
    check_selector_fault(0);
    check_selector_fault(1);
    CHECK(!sigemptyset(&sa.sa_mask) && !sigaction(SIGSYS, &sa, NULL));

    CHECK(!prctl(PR_SET_SYSCALL_USER_DISPATCH, PR_SYS_DISPATCH_ON, pc, 1UL, &selector));
    selector = SYSCALL_DISPATCH_FILTER_BLOCK;
    long result = read_clock(CLOCK_BOOTTIME, &ts);
    selector = SYSCALL_DISPATCH_FILTER_ALLOW;
    CHECK(!result && ts.tv_sec >= 0 && !seen);

    CHECK(!prctl(PR_SET_SYSCALL_USER_DISPATCH, PR_SYS_DISPATCH_ON, pc - 2, 2UL, &selector));
    CHECK(!read_clock(CLOCK_BOOTTIME, &ts) && !seen);
    ts = (struct timespec){ -1, -1 };
    selector = SYSCALL_DISPATCH_FILTER_BLOCK;
    result = read_clock(CLOCK_BOOTTIME, &ts);
    selector = SYSCALL_DISPATCH_FILTER_ALLOW;
    CHECK(result == SYS_clock_gettime && seen == 1 && !wrong);
    CHECK(ts.tv_sec == -1 && ts.tv_nsec == -1); /* blocked, not executed */

    CHECK(!prctl(PR_SET_SYSCALL_USER_DISPATCH, PR_SYS_DISPATCH_OFF, 0UL, 0UL, 0UL));
    selector = SYSCALL_DISPATCH_FILTER_BLOCK;
    CHECK(!read_clock(CLOCK_BOOTTIME, &ts) && ts.tv_sec >= 0 && seen == 1);
    puts("PASS");
    return 0;
}
