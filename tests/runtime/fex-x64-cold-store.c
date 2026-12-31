/* SPDX-License-Identifier: MIT
 * zig cc -target x86_64-linux-gnu.2.35 -O2 -pthread fex-x64-cold-store.c -o cold
 * Run cold, cold 0 4000 and cold hot under the Darwin runner. A stale result
 * after the published store is a failure regardless of the scheduling order.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

/* Linux x86-64 SysV. A cold call executes only the immutable first host page.
   The second page contains an untaken path, never executed until the writer
   has published and the reader has serialized. All mappings survive to exit. */
enum { PAGE = 16384, MARKER = 0x55667788, HOT_ROUNDS = 256 };
typedef uint32_t (*entry_t)(unsigned);
typedef _Atomic uint32_t word_t;
_Static_assert(sizeof(word_t) == 4 && ATOMIC_INT_LOCK_FREE == 2, "need aligned dword stores");
struct code { entry_t entry; word_t *imm; volatile uint8_t *data; };
struct job { word_t *imm; uint32_t value; long delay, begin, end; };
static struct job job;
static atomic_uint ticket, armed, go, done;
static unsigned id;

static void check(int ok, const char *msg) {
    if (!ok) {
        fprintf(stderr, "protocol failure: %s\n", msg);
        exit(2);
    }
}

static inline void serialize(void) {
    unsigned a = 0, b, c, d;
    __asm__ volatile ("cpuid" : "+a"(a), "=b"(b), "=c"(c), "=d"(d) : : "memory");
}

static long now(void) {
    struct timespec t;
    check(clock_gettime(CLOCK_MONOTONIC, &t) == 0, "clock_gettime");
    return t.tv_sec * 1000000000L + t.tv_nsec;
}

static struct code make_code(unsigned adds, uint32_t old) {
    uint8_t *map = mmap(NULL, PAGE * 3, PROT_READ | PROT_WRITE | PROT_EXEC,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    check(map != MAP_FAILED, "mmap");
    uint8_t *base = (uint8_t *)(((uintptr_t)map + PAGE - 1) & ~(uintptr_t)(PAGE - 1));
    uint8_t *entry = base + PAGE - 256, *target = base + PAGE + 515;
    /* test edi,edi; jne target; mov eax,MARKER; ret */
    memcpy(entry, "\x85\xff\x0f\x85", 4);
    int32_t disp = (int32_t)(target - (entry + 8));
    memcpy(entry + 4, &disp, 4);
    entry[8] = 0xb8;
    uint32_t marker = MARKER;
    memcpy(entry + 9, &marker, 4);
    entry[13] = 0xc3;
    /* mov eax,aligned_imm32; [add edi,1]*adds; ret */
    target[0] = 0xb8;
    word_t *imm = (word_t *)(target + 1);
    atomic_init(imm, old);
    uint8_t *p = target + 5;
    for (unsigned i = 0; i < adds; i++, p += 3) memcpy(p, "\x83\xc7\x01", 3);
    *p = 0xc3;
    return (struct code){ (entry_t)entry, imm, base + PAGE + 64 };
}

static void wait_for(atomic_uint *flag, unsigned value) {
    while (atomic_load_explicit(flag, memory_order_acquire) != value) {}
}

static void *writer(void *unused) {
    (void)unused;
    for (unsigned n = 1;; n++) {
        wait_for(&ticket, n);
        word_t *imm = job.imm;
        if (!imm) return NULL;
        uint32_t value = job.value;
        long delay = job.delay;
        atomic_store_explicit(&armed, n, memory_order_release);
        wait_for(&go, n);
        long start = now(), before = start;
        while (before - start < delay) before = now();
        atomic_store_explicit(imm, value, memory_order_release);
        serialize();
        job.end = now();
        job.begin = before;
        atomic_store_explicit(&done, n, memory_order_release);
    }
}

static void arm(struct code c, uint32_t value, long delay) {
    job = (struct job){.imm=c.imm, .value=value, .delay=delay};
    atomic_store_explicit(&ticket, ++id, memory_order_release);
    wait_for(&armed, id);
}

static void publish(void) { atomic_store_explicit(&go, id, memory_order_release); }

static void finished(struct code c, uint32_t value) {
    wait_for(&done, id);
    check(atomic_load_explicit(c.imm, memory_order_acquire) == value, "published immediate");
    serialize();
}

enum order { BEFORE, AFTER, DURING };
static unsigned stale, stale_after_data;

static long trial(unsigned adds, enum order order, long delay) {
    uint32_t old = 0x11220000u + id + 1, value = ~old;
    struct code c = make_code(adds, old);
    arm(c, value, delay);
    if (order == BEFORE) {
        publish();
        finished(c, value);
    }
    serialize();
    long begin = now();
    if (order == DURING) publish();
    uint32_t marker = c.entry(0);
    long end = now();
    check(marker == MARKER, "immutable first path");
    if (order == AFTER) {
        serialize();
        check(c.entry(1) == old, "warm old instruction");
        publish();
    }
    finished(c, value);
    uint32_t seen = c.entry(1);
    /* Same guest page, outside both translated paths. Not a code update. */
    *c.data = 1;
    serialize();
    uint32_t after_data = c.entry(1);
    printf("id=%u adds=%u order=%s delay_ns=%ld call_ns=%ld store_span_ns=[%ld,%ld] "
           "old=%08x expected=%08x seen=%08x after_data=%08x\n",
           id, adds, order == BEFORE ? "before" : order == AFTER ? "after" : "during",
           delay, end - begin, job.begin - begin, job.end - begin, old, value, seen, after_data);
    check((seen == old || seen == value) && (after_data == old || after_data == value), "unexpected value");
    stale += seen == old;
    stale_after_data += after_data == old;
    return end - begin;
}

static void hot(void) {
    uint32_t prev = 0x11220000u;
    struct code c = make_code(0, prev);
    serialize();
    check(c.entry(1) == prev, "hot initial");
    long begin = now();
    for (unsigned i = 1; i <= HOT_ROUNDS; ++i) {
        uint32_t value = (i & 1) ? ~(0x11220000u + i) : 0x11220000u + i;
        arm(c, value, 0);
        publish();
        finished(c, value);
        uint32_t got = c.entry(1);
        if (got != value) {
            printf("hot failure id=%u prev=%08x expected=%08x seen=%08x\n", id, prev, value, got);
            stale++;
            break;
        }
        prev = value;
    }
    printf("hot updates=%u elapsed_ns=%ld failures=%u\n", id, now() - begin, stale);
}

static long number(const char *s, long max) {
    char *end;
    errno = 0;
    long n = strtol(s, &end, 10);
    check(!errno && end != s && *end == '\0' && n >= 0 && n <= max, "argument range");
    return n;
}

int main(int argc, char **argv) {
    alarm(12);
    setvbuf(stdout, NULL, _IOLBF, 0);
    pthread_t w;
    check(pthread_create(&w, NULL, writer, NULL) == 0, "pthread_create");
    if (argc == 2 && !strcmp(argv[1], "hot")) {
        hot();
    } else {
        check(argc == 1 || argc == 3, "usage: cold [hot | adds delay_ns]");
        const unsigned sizes[] = {0, 32, 256, 2048};
        unsigned count = argc == 3 ? 1 : sizeof sizes / sizeof *sizes;
        for (unsigned i = 0; i < count; i++) {
            unsigned adds = argc == 3 ? (unsigned)number(argv[1], 4096) : sizes[i];
            trial(adds, BEFORE, 0);
            long cost = trial(adds, AFTER, 0);
            trial(adds, DURING, argc == 3 ? number(argv[2], 10000000) : cost / 4);
        }
        printf("cold trials=%u stale=%u stale_after_data=%u\n", id, stale, stale_after_data);
    }
    job.imm = NULL;
    atomic_store_explicit(&ticket, id + 1, memory_order_release);
    check(pthread_join(w, NULL) == 0, "pthread_join");
    return stale || stale_after_data;
}
