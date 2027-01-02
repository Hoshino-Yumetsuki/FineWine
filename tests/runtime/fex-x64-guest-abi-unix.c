/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Linux x86-64 companion for fex-x64-guest-abi.c.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <limits.h>
#include <sched.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <ntstatus.h>
#include <wine/unixlib.h>
#include "fex-x64-guest-abi.h"

/* Both queries are outside Wine 12.0-rc1's x64 service table. */
#if SYS_getcpu <= 0x108 || SYS_prlimit64 <= 0x108
#error Query overlaps the Wine service table
#endif

/* Called directly from PE, not through the Unix dispatcher. Keep the syscall
 * instructions in this ELF image rather than calling libc's wrappers. */
static int64_t __attribute__((ms_abi)) callback(struct guest_call *call)
{
    register struct guest_limits *out __asm__("r10") = &call->actual;
    long written;

    __asm__ volatile ("syscall" : "=a" (call->cpu_rc)
                      : "0" ((long)SYS_getcpu), "D" (&call->cpu), "S" (0UL), "d" (0UL)
                      : "rcx", "r11", "cc", "memory");
    /* Current process, no new limit. Linux takes the output pointer in r10. */
    __asm__ volatile ("syscall" : "=a" (call->limit_rc)
                      : "0" ((long)SYS_prlimit64), "D" (0UL), "S" ((long)RLIMIT_NOFILE),
                        "d" (0UL), "r" (out)
                      : "rcx", "r11", "cc", "memory");

    /* SYS_write overlaps the NT table. Only issue it after both Linux queries
     * succeed, and only to the private pipe created by prepare(). */
    if (call->cpu_rc || call->limit_rc) return -1;
    __asm__ volatile ("syscall" : "=a" (written)
                      : "0" ((long)SYS_write), "D" ((long)call->pipefd[1]),
                        "S" (&call->cpu), "d" (sizeof(call->cpu))
                      : "rcx", "r11", "cc", "memory");
    return written;
}

static NTSTATUS prepare(void *args)
{
    struct guest_call *call = args;
    unsigned int cpu = UINT_MAX;
    struct rlimit limits;

#ifdef CHECK_LOW_ELF
    if (((uintptr_t)callback >> 32) != 0x7001) return STATUS_CONFLICTING_ADDRESSES;
#endif
    /* The thread may migrate, so check each CPU index independently. */
    if (getcpu(&cpu, NULL) || cpu > INT_MAX || getrlimit(RLIMIT_NOFILE, &limits) ||
        limits.rlim_cur > limits.rlim_max || pipe2(call->pipefd, O_NONBLOCK | O_CLOEXEC))
        return STATUS_UNSUCCESSFUL;
    call->expected.soft = limits.rlim_cur;
    call->expected.hard = limits.rlim_max;
    call->callback = callback;
    return STATUS_SUCCESS;
}

static NTSTATUS finish(void *args)
{
    struct guest_call *call = args;
    unsigned int cpu;
    int ok = 1;

    if (!call->cpu_rc && !call->limit_rc)
        ok = read(call->pipefd[0], &cpu, sizeof(cpu)) == sizeof(cpu) && cpu == call->cpu;
    if (close(call->pipefd[0])) ok = 0;
    if (close(call->pipefd[1])) ok = 0;
    return ok ? STATUS_SUCCESS : STATUS_UNSUCCESSFUL;
}

const unixlib_entry_t __wine_unix_call_funcs[] = {
    [GUEST_PREPARE] = prepare,
    [GUEST_FINISH] = finish,
};
