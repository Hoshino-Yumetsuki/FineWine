/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Linux x86_64 rt_sigprocmask: compare block/restore pairs with null calls.
 * mean_ns_per_call uses each worker's elapsed time. calls_per_s measures
 * aggregate throughput from the first start to the last finish.
 * Timings are informational. There is no performance threshold.
 *
 * Set RT to the packaged FEX-Darwin runner and work to an absolute private directory.
 * mkdir -p "$work/home" "$work/bin" "$work/tmp" "$work/shm"
 * zig cc -target x86_64-linux-gnu.2.35 -std=c11 -O2 -Wall -Wextra -Werror -pthread \
 *   tests/runtime/signal-mask-cost.c -o "$work/bin/signal-mask-cost"
 * env -i HOME="$work/home" PATH=/usr/bin:/bin FEXDARWIN_LKD=1 \
 *   FEXDARWIN_ROOT="$RT/sysroot" FEXDARWIN_ROOT_RO=1 \
 *   FEXDARWIN_BIND="/home/user=$work/bin:ro" LKD_HOST_TMP="$work/tmp" \
 *   LKD_HOST_SHM="$work/shm" "$RT/bin/fexdarwin-run" --cwd /home/user \
 *   --env HOME=/home/user --env USER=user --env PATH=/bin:/usr/bin \
 *   /home/user/signal-mask-cost 4096 both both
 */
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

/* Linux x86-64 rt_sigprocmask takes one 64-bit kernel mask, not libc's sigset_t. */
#define BIT(sig) (UINT64_C(1) << ((sig) - 1))
static const uint64_t request = BIT(SIGINT) | BIT(SIGQUIT) | BIT(SIGUSR1) |
                                BIT(SIGALRM) | BIT(SIGIO);
static const uint64_t forbidden = BIT(SIGKILL) | BIT(SIGSTOP);

struct worker {
    pthread_barrier_t *barrier;
    unsigned pairs;
    int change;
    uint64_t start, end;
};

static void mask(int how, const uint64_t *set, uint64_t *old)
{
    if (syscall(SYS_rt_sigprocmask, how, set, old, sizeof(uint64_t)) != 0) {
        perror("rt_sigprocmask");
        exit(EXIT_FAILURE);
    }
}

static void check_bits(const char *where, uint64_t got, uint64_t expected)
{
    if (got != expected) {
        fprintf(stderr, "%s: mask=%016" PRIx64 " expected=%016" PRIx64 "\n",
                where, got, expected);
        exit(EXIT_FAILURE);
    }
}

static uint64_t current_mask(void)
{
    uint64_t bits;
    mask(SIG_SETMASK, NULL, &bits);
    return bits;
}

static void check_thread(int error, const char *operation)
{
    if (error) {
        fprintf(stderr, "%s: %s\n", operation, strerror(error));
        exit(EXIT_FAILURE);
    }
}

static void synchronize(pthread_barrier_t *barrier)
{
    int rc = pthread_barrier_wait(barrier);
    if (rc != PTHREAD_BARRIER_SERIAL_THREAD) check_thread(rc, "pthread_barrier_wait");
}

static uint64_t now_ns(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        perror("clock_gettime");
        exit(EXIT_FAILURE);
    }
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

static void run_pairs(unsigned count, int change, uint64_t baseline)
{
    uint64_t old = baseline;
    const uint64_t *set = change ? &request : NULL;
    uint64_t *saved = change ? &old : NULL;
    for (unsigned i = 0; i < count; ++i) {
        mask(SIG_BLOCK, set, saved);
        mask(SIG_SETMASK, saved, NULL);
        check_bits("saved", old, baseline);
    }
}

static void *measure(void *arg)
{
    struct worker *w = arg;
    uint64_t inherited = current_mask();
    /* Keep an unrelated bit set so that clearing the mask is not a valid restore. */
    uint64_t baseline = (inherited & ~request) | BIT(SIGUSR2);
    uint64_t probe = request | forbidden, saved;
    mask(SIG_SETMASK, &baseline, NULL);
    mask(SIG_BLOCK, &probe, &saved);
    check_bits("before block", saved, baseline);
    check_bits("blocked", current_mask(), baseline | request);
    probe = saved | forbidden;
    mask(SIG_SETMASK, &probe, NULL);
    check_bits("setmask", current_mask(), baseline);

    run_pairs(128, w->change, baseline);
    check_bits("warmup", current_mask(), baseline);
    synchronize(w->barrier);
    w->start = now_ns();
    run_pairs(w->pairs, w->change, baseline);
    w->end = now_ns();
    synchronize(w->barrier);
    check_bits("restored", current_mask(), baseline);
    mask(SIG_SETMASK, &inherited, NULL);
    check_bits("inherited", current_mask(), inherited);
    return NULL;
}

static void run(unsigned threads, unsigned pairs, int change)
{
    pthread_barrier_t barrier;
    pthread_t ids[4];
    struct worker workers[4];
    check_thread(pthread_barrier_init(&barrier, NULL, threads), "pthread_barrier_init");
    for (unsigned i = 0; i < threads; ++i) {
        workers[i] = (struct worker){ .barrier = &barrier, .pairs = pairs, .change = change };
        check_thread(pthread_create(&ids[i], NULL, measure, &workers[i]), "pthread_create");
    }
    uint64_t first = UINT64_MAX, last = 0, sum = 0;
    for (unsigned i = 0; i < threads; ++i) {
        check_thread(pthread_join(ids[i], NULL), "pthread_join");
        const struct worker *w = &workers[i];
        if (w->end <= w->start) {
            fputs("No measurable elapsed time. Increase the pair count.\n", stderr);
            exit(EXIT_FAILURE);
        }
        if (first > w->start) first = w->start;
        if (last < w->end) last = w->end;
        sum += w->end - w->start;
    }
    check_thread(pthread_barrier_destroy(&barrier), "pthread_barrier_destroy");
    uint64_t calls = UINT64_C(2) * pairs * threads, wall = last - first;
    printf("mode=%s threads=%u pairs_per_thread=%u calls=%" PRIu64
           " mean_ns_per_call=%.2f wall_ns=%" PRIu64 " calls_per_s=%.0f\n",
           change ? "block" : "null", threads, pairs, calls,
           (double)sum / calls, wall, 1e9 * calls / wall);
}

int main(int argc, char **argv)
{
    unsigned long pairs = 4096;
    if (argc > 1) {
        char *end;
        errno = 0;
        pairs = strtoul(argv[1], &end, 10);
        if (errno || *end || pairs < 1 || pairs > 1000000) goto usage;
    }
    const char *threads = argc > 2 ? argv[2] : "both";
    const char *mode = argc > 3 ? argv[3] : "both";
    if (argc > 4 || (strcmp(threads, "both") && strcmp(threads, "1") && strcmp(threads, "4")) ||
        (strcmp(mode, "both") && strcmp(mode, "block") && strcmp(mode, "null"))) goto usage;

    for (unsigned n = 1; n <= 4; n *= 4) {
        if (!strcmp(threads, n == 1 ? "4" : "1")) continue;
        if (strcmp(mode, "block")) run(n, (unsigned)pairs, 0);
        if (strcmp(mode, "null")) run(n, (unsigned)pairs, 1);
    }
    return EXIT_SUCCESS;

usage:
    fprintf(stderr, "usage: %s [pairs_per_thread (1..1000000) [1|4|both [block|null|both]]]\n", argv[0]);
    return EXIT_FAILURE;
}
