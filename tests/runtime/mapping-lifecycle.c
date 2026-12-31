/* SPDX-License-Identifier: MIT
 * Linux x86-64: cc -O2 -static mapping-lifecycle.c -o mapping-lifecycle
 * Run ./mapping-lifecycle natively or as a Linux guest under FEX-Darwin.
 * Each transition must work both directly and after a denied instruction fetch. */
#define _GNU_SOURCE
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum { UNIT = 16 * 1024 }; /* Match the Darwin host page for shared file offsets. */
enum change { FILE_RX, READ_RX, GROW_RX };
enum result { DENIED, ANSWERED, WRONG_VALUE };

/* Copy only this relocation-free leaf from its own ELF section. */
__attribute__((used, noinline, section("mapping_answer")))
static int answer(void)
{
    return 42;
}
extern const unsigned char __stop_mapping_answer[];

static bool prepare(int fd)
{
    uintptr_t start = (uintptr_t)answer, end = (uintptr_t)__stop_mapping_answer;
    if (end <= start || end - start > UNIT || ftruncate(fd, 2 * UNIT) != 0) return false;
    unsigned char *data = mmap(NULL, UNIT, PROT_READ | PROT_WRITE, MAP_SHARED, fd, UNIT);
    if (data == MAP_FAILED) return false;
    memcpy(data, (const void *)start, end - start);
    return munmap(data, UNIT) == 0; /* No writable alias during any call. */
}

static sigjmp_buf recovery;
static _Atomic(void *) active;

static void fault(int sig, siginfo_t *info, void *context)
{
    (void)context;
    void *target = atomic_load_explicit(&active, memory_order_relaxed);
    if (sig == SIGSEGV && target && info->si_addr == target &&
        (info->si_code == SEGV_MAPERR || info->si_code == SEGV_ACCERR))
        siglongjmp(recovery, 1);

    static const char failure[] = "mapping-lifecycle: FAIL unexpected signal or timeout\n";
    (void)write(STDERR_FILENO, failure, sizeof(failure) - 1);
    _exit(1);
}

static enum result probe(void *target)
{
    if (sigsetjmp(recovery, 1)) {
        atomic_store_explicit(&active, NULL, memory_order_relaxed);
        return DENIED;
    }
    atomic_store_explicit(&active, target, memory_order_relaxed);
    int value = ((int (*)(void))target)();
    atomic_store_explicit(&active, NULL, memory_order_relaxed);
    return value == 42 ? ANSWERED : WRONG_VALUE;
}

static const char *run(int fd, unsigned char *base, enum change op, bool prior_fault)
{
    unsigned char *target = base + UNIT;
    const int rx = PROT_READ | PROT_EXEC, flags = MAP_SHARED | MAP_FIXED;

    /* Replace only our own reservation. Open the gap before the probe so
     * no unmap can invalidate the fault between the probe and mremap. */
    if (op == READ_RX && mmap(target, UNIT, PROT_READ, flags, fd, UNIT) != target)
        return "read-only mmap failed";
    if (op == GROW_RX) {
        if (mmap(base, UNIT, rx, flags, fd, 0) != base) return "initial mmap failed";
        if (munmap(target, UNIT) != 0) return "munmap failed";
    }
    if (prior_fault && probe(target) != DENIED) return "missing initial SIGSEGV";

    switch (op) {
    case FILE_RX:
        if (mmap(target, UNIT, rx, flags, fd, UNIT) != target) return "RX mmap failed";
        break;
    case READ_RX:
        if (mprotect(target, UNIT, rx) != 0) return "mprotect failed";
        break;
    case GROW_RX:
        if (mremap(base, UNIT, 2 * UNIT, 0) != base) return "in-place mremap failed";
        break;
    }
    enum result result = probe(target);
    if (result == DENIED) return "SIGSEGV after successful transition";
    return result == ANSWERED ? NULL : "wrong return value";
}

int main(void)
{
    static const char *const names[] = { "mmap", "mprotect", "mremap" };
    static const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGALRM };
    struct sigaction action = { .sa_sigaction = fault, .sa_flags = SA_SIGINFO };
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i)
        if (sigaction(signals[i], &action, NULL) != 0) goto fail;
    alarm(15);

    int fd = memfd_create("mapping-lifecycle", MFD_CLOEXEC);
    if (fd < 0 || !prepare(fd)) goto fail;

    /* Keep a distinct aligned address and trailing guard for every case. */
    const size_t count = sizeof(names) / sizeof(names[0]);
    const size_t length = (2 * count * 3 + 1) * UNIT;
    unsigned char *arena = mmap(NULL, length, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (arena == MAP_FAILED) goto fail;
    unsigned char *base = arena + (-(uintptr_t)arena % UNIT);
    int failed = 0;
    for (size_t i = 0; i < 2 * count; ++i) {
        bool prior = i >= count;
        const char *error = run(fd, base + i * 3 * UNIT, (enum change)(i % count), prior);
        printf("mapping-lifecycle: %s %s %s%s%s\n", error ? "FAIL" : "PASS",
               names[i % count], prior ? "after-fault" : "direct", error ? ": " : "", error ? error : "");
        if (error) failed = 1;
    }
    if (munmap(arena, length) != 0 || close(fd) != 0) goto fail;
    return failed;

fail:
    puts("mapping-lifecycle: FAIL setup or cleanup");
    return 1;
}
