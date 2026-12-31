/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Native LKD fixture, not a Windows program. Reuse the pinned selftest's
 * Linux ABI, real guest mapping and ioctl helpers. Its wait_as() converts
 * relative zero to *now*, so drive literal absolute deadlines here. */
#define main upstream_ntsync_main
#include "test_sig_ntsync.c"
#undef main
#include "../src/sig/sig_priv.h"

#define UNTOUCHED 0xdeadbeefu

#ifdef COUNT_CLOCKS
/* Only the separate instrumented ntsync.c calls these. The timed binaries
 * and the other modules, including futex and syscall dispatch, do not. */
static int guest_calls, host_calls;
int64_t counted_guest_ns(int clock) { ++guest_calls; return lkd_guest_clock_ns(clock); }
int64_t counted_host_ns(void) { ++host_calls; return lkd_host_mono_ns(); }
#endif

static struct wait_args *args_for(int k, const int *fds, uint32_t n, int alert, uint64_t timeout)
{
    struct wait_args *a = area(k);
    int *list = (int *)(a + 1);
    if (n) memcpy(list, fds, n * sizeof *list);
    *a = (struct wait_args){ .timeout = timeout, .objs = P(list), .count = n, .index = UNTOUCHED,
                             .owner = 42, .alert = (uint32_t)alert };
    return a;
}

static void check_wait(uint32_t cmd, struct wait_args *a, int result, uint32_t index)
{
    a->index = UNTOUCHED;
    LT_EQ(io(T, DEV, cmd, a), result);
    LT_EQ(a->index, index);
}

LT_TEST(absolute_zero)
{
    int e = create_event(0, 0), alert = create_event(0, 1), s = create_sem(1, 1);
    struct wait_args *a = args_for(1, (int[]){ s, e }, 2, 0, 0);
    check_wait(NT_WAIT_ALL, a, -LX_ETIMEDOUT, UNTOUCHED);
    a->flags = 1; /* NTSYNC_WAIT_REALTIME */
    a->alert = alert;
    check_wait(NT_WAIT_ALL, a, 0, 2); /* the alert alone, not the semaphore */
    check_wait(NT_WAIT_ALL, a, -LX_ETIMEDOUT, UNTOUCHED);
    check_wait(NT_WAIT_ANY, a, 0, 0);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    LT_EQ(op1(s, SEM_RELEASE, 1, NULL), 0);
    LT_EQ(op1(e, EVENT_SET, 0, NULL), 0);
    a->alert = e; /* an alias must not lock or acquire the event twice */
    check_wait(NT_WAIT_ALL, a, 0, 0);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    LT_EQ(op1(e, EVENT_SET, 0, NULL), 0);
    check_wait(NT_WAIT_ALL, a, 0, 2);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    a->count = 0;
    LT_EQ(op1(e, EVENT_SET, 0, NULL), 0);
    check_wait(NT_WAIT_ANY, a, 0, 0);
    a->alert = 0;
    check_wait(NT_WAIT_ALL, a, -LX_ETIMEDOUT, UNTOUCHED);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    int mx = create_mutex(7, 1);
    LT_EQ(op1(mx, MUTEX_KILL, 7, NULL), 0);
    a = args_for(1, &mx, 1, 0, 0);
    check_wait(NT_WAIT_ANY, a, -LX_EOWNERDEAD, 0);
    check_wait(NT_WAIT_ANY, a, 0, 0);
    uint32_t count;
    LT_EQ(unlock_mutex(mx, 42, &count), 0);
    LT_EQ(count, 2);
    LT_EQ(op1(mx, MUTEX_KILL, 42, NULL), 0);
    a = args_for(1, (int[]){ mx, e }, 2, 0, 0);
    check_wait(NT_WAIT_ALL, a, -LX_ETIMEDOUT, UNTOUCHED);
    LT_EQ(op1(e, EVENT_SET, 0, NULL), 0);
    check_wait(NT_WAIT_ALL, a, -LX_EOWNERDEAD, 0);
    LT_EQ(unlock_mutex(mx, 42, &count), 0);
    LT_EQ(count, 1);
    SC(T, close, mx); SC(T, close, s); SC(T, close, e); SC(T, close, alert);
}

LT_TEST(validation_before_consumption)
{
    int e = create_event(0, 1), other = (int)gopen("/dev/ntsync", LX_O_RDONLY);
    int copy = (int)SC(T, dup, e), sem = create_sem(1, 1);
    struct wait_args *a = args_for(1, (int[]){ e, copy }, 2, 0, 0);
    check_wait(NT_WAIT_ALL, a, -LX_EINVAL, UNTOUCHED);
    LT_EQ(SC(T, close, copy), 0);
    check_wait(NT_WAIT_ANY, a, -LX_EINVAL, UNTOUCHED); /* invalid later fd */
    a->count = 1;
    LT_ERRNO(io(T, other, NT_WAIT_ANY, a), LX_EINVAL);
    a->alert = sem;
    check_wait(NT_WAIT_ANY, a, -LX_EINVAL, UNTOUCHED);
    a->alert = 0;
    a->pad = 1;
    check_wait(NT_WAIT_ANY, a, -LX_EINVAL, UNTOUCHED);
    a->pad = 0; a->flags = 2;
    check_wait(NT_WAIT_ALL, a, -LX_EINVAL, UNTOUCHED);
    a->flags = 0; a->objs = 0;
    check_wait(NT_WAIT_ANY, a, -LX_EFAULT, UNTOUCHED);
    LT_ERRNO(io(T, -1, NT_WAIT_ANY, NULL), LX_EBADF);
    LT_ERRNO(io(T, e, NT_WAIT_ANY, NULL), LX_ENOTTY);
    LT_ERRNO(io(T, DEV, NT_WAIT_ANY, NULL), LX_EFAULT);
    check_wait(NT_WAIT_ANY, args_for(1, &DEV, 1, 0, 0), -LX_EINVAL, UNTOUCHED);
    int plain = (int)gopen("/dev/null", LX_O_RDONLY);
    LT_CHECK(plain >= 0);
    LT_ERRNO(io(T, plain, NT_WAIT_ANY, NULL), LX_ENOTTY);
    check_wait(NT_WAIT_ANY, args_for(1, &plain, 1, 0, 0), -LX_EINVAL, UNTOUCHED);
    SC(T, close, plain);
    a = args_for(1, &e, 1, 0, 0);
    check_wait(NT_WAIT_ANY, a, 0, 0);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    /* An unwritable result is a fault only on acquisition. The object
     * stays acquired, just as when the regular wait's copy-out fails. */
    a = args_for(16, &e, 1, 0, 0);
    LT_EQ(SC(T, mprotect, P(a), 16384, LX_PROT_READ), 0);
    LT_ERRNO(io(T, DEV, NT_WAIT_ANY, a), LX_ETIMEDOUT);
    LT_EQ(op1(e, EVENT_SET, 0, NULL), 0);
    LT_ERRNO(io(T, DEV, NT_WAIT_ANY, a), LX_EFAULT);
    LT_EQ(SC(T, mprotect, P(a), 16384, LX_PROT_READ | LX_PROT_WRITE), 0);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    SC(T, close, e); SC(T, close, other); SC(T, close, sem);
}

LT_TEST(max_set_and_alert)
{
    int events[64], alert = create_event(0, 1);
    for (int i = 0; i < 64; ++i) events[i] = create_event(0, 1);
    struct wait_args *a = args_for(1, events, 64, alert, 0);
    check_wait(NT_WAIT_ALL, a, 0, 0);
    check_wait(NT_WAIT_ALL, a, 0, 64);
    check_wait(NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
    for (int i = 0; i < 64; ++i) SC(T, close, events[i]);
    SC(T, close, alert);
}

/* Two consumers name the same semaphores in opposite order. A failed
 * WAIT_ALL must not consume an extra token from the larger semaphore. */
struct consumer {
    lkd_task *task;
    struct wait_args *args;
    _Atomic int *go;
    int acquired;
    int64_t result;
};

static void *consume(void *arg)
{
    struct consumer *c = arg;
    lkd_set_current(c->task);
    while (!atomic_load(c->go)) sched_yield();
    do {
        c->args->index = UNTOUCHED;
        c->result = io(c->task, DEV, NT_WAIT_ALL, c->args);
        if (c->result || c->args->index != 0) break;
        c->acquired++;
    } while (c->acquired <= 10000);
    return NULL;
}

LT_TEST(atomic_poll)
{
    int a = create_sem(10000, 10000), b = create_sem(10001, 10001);
    _Atomic int go = 0;
    pthread_t threads[2];
    struct consumer c[2] = {0};
    for (int i = 0; i < 2; ++i) {
        int fds[] = {i ? b : a, i ? a : b};
        c[i].task = fake_make_thread(T);
        c[i].args = args_for(i + 1, fds, 2, 0, 0);
        c[i].go = &go;
        if (!c[i].task || pthread_create(&threads[i], NULL, consume, &c[i])) exit(2);
    }
    atomic_store(&go, 1);
    for (int i = 0; i < 2; ++i) {
        LT_EQ(pthread_join(threads[i], NULL), 0);
        LT_EQ(c[i].result, -LX_ETIMEDOUT);
        LT_EQ(c[i].args->index, UNTOUCHED);
    }
    LT_EQ(c[0].acquired + c[1].acquired, 10000);
    check_wait(NT_WAIT_ANY, args_for(1, &a, 1, 0, 0), -LX_ETIMEDOUT, UNTOUCHED);
    check_wait(NT_WAIT_ANY, args_for(1, &b, 1, 0, 0), 0, 0);
    check_wait(NT_WAIT_ANY, args_for(1, &b, 1, 0, 0), -LX_ETIMEDOUT, UNTOUCHED);
    SC(T, close, a); SC(T, close, b);
}

LT_TEST(nonzero_deadlines)
{
    int e = create_event(1, 1);
    struct wait_args *a = args_for(1, &e, 1, 0, UINT64_MAX);
    check_wait(NT_WAIT_ANY, a, 0, 0);
    check_wait(NT_WAIT_ALL, a, 0, 0);
    a->timeout = 1;
    check_wait(NT_WAIT_ALL, a, 0, 0);
    LT_EQ(op1(e, EVENT_RESET, 0, NULL), 0);
    for (int all = 0; all <= 1; ++all) {
        a->flags = all;
        int clock = all ? LX_CLOCK_REALTIME : LX_CLOCK_MONOTONIC;
        a->timeout = lkd_guest_clock_ns(clock) + 5000000;
        check_wait(all ? NT_WAIT_ALL : NT_WAIT_ANY, a, -LX_ETIMEDOUT, UNTOUCHED);
        LT_CHECK(lkd_guest_clock_ns(clock) >= (int64_t)a->timeout);
    }
    SC(T, close, e);
}

static void measure(const char *name, int fd, uint32_t cmd, void *args, int expected)
{
    const int n = 500000;
    for (int pass = 0; pass < 2; ++pass) {
        int64_t start = lkd_host_mono_ns();
        for (int i = 0; i < (pass ? n : n / 10); ++i)
            if (io(T, fd, cmd, args) != expected) { fprintf(stderr, "%s: unexpected ioctl result\n", name); exit(2); }
        if (pass) printf("%s %.3f\n", name, (lkd_host_mono_ns() - start) / (double)n);
    }
}

static void benchmark(void)
{
    int off = create_event(1, 0), on = create_event(1, 1), also = create_event(1, 1);
    measure("any-miss", DEV, NT_WAIT_ANY, args_for(1, &off, 1, 0, 0), -LX_ETIMEDOUT);
    measure("any-ready", DEV, NT_WAIT_ANY, args_for(1, &on, 1, 0, 0), 0);
    measure("any-alert", DEV, NT_WAIT_ANY, args_for(1, &off, 1, on, 0), 0);
    measure("all-miss", DEV, NT_WAIT_ALL, args_for(1, (int[]){ on, off }, 2, 0, 0), -LX_ETIMEDOUT);
    measure("all-ready", DEV, NT_WAIT_ALL, args_for(1, (int[]){ on, also }, 2, 0, 0), 0);
    measure("all-ready-expired", DEV, NT_WAIT_ALL, args_for(1, (int[]){ on, also }, 2, 0, 1), 0);
    measure("set-idle", on, EVENT_SET, area(1), 0);
    SC(T, close, off); SC(T, close, on); SC(T, close, also);
}

int main(int argc, char **argv)
{
    procfs_fixture();
    DEV = (int)gopen("/dev/ntsync", LX_O_RDONLY | LX_O_CLOEXEC);
    if (DEV < 0) return 2;
    if (argc == 2 && !strcmp(argv[1], "--bench")) { benchmark(); return 0; }
    LT_RUN(absolute_zero);
    LT_RUN(validation_before_consumption);
    LT_RUN(max_set_and_alert);
#ifdef COUNT_CLOCKS
    /* Check before creating more tasks, and verify both counters are live
     * with ordinary, nonzero timed waits. */
    printf("zero deadlines: guest=%d host=%d waiter=%u\n", guest_calls, host_calls, sig_task_ready(T)->nt_waiter);
    if (guest_calls || host_calls || sig_task_ready(T)->nt_waiter) return 1;
#endif
    LT_RUN(nonzero_deadlines);
#ifdef COUNT_CLOCKS
    printf("timed controls: guest=%d host=%d\n", guest_calls, host_calls);
    if (!guest_calls || !host_calls) return 1;
#else
    LT_RUN(atomic_poll);
#endif
    return lt_finish();
}
