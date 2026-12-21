/* Translating and linking a lot of new x86 code on several threads at once, as a JIT runtime
 * does while a game loads (Mono, CoreCLR, V8, LuaJIT).
 *
 * FEX writes its translations into a code buffer and, the first time one block jumps or calls
 * into another, rewrites the jump in place so the next time it goes straight there. On macOS a
 * page cannot be writable and executable at once, so every such write made Wine flip a 16K page
 * of the buffer to writable, and every thread running code on that page then faulted to flip it
 * back. FEX patch 0024 and runtime patch 0170 make the buffer MAP_JIT memory, which each thread
 * writes or runs without faults. This test is the load that made the difference visible, and
 * checks that nothing runs stale code while blocks are linked and unlinked.
 *
 * Each thread generates, in its own writable and executable memory, CALLEES small functions
 * ("mov eax, value; ret") and a driver that calls each of them once and adds up the results.
 * Every call is a new link. The driver is run once (everything is translated and linked), then
 * RUNS times (nothing new), then the callees are rewritten in place ROUNDS times without telling
 * anyone and the driver is run after each rewrite (each rewrite drops the old translations and
 * unlinks their callers). Every sum is checked.
 *
 * Prints "code-buffer-churn: ok <blocks> blocks, first <ms> ms, steady <ms> ms, rewrites <ms> ms",
 * or what went wrong. Builds for x64 and 32-bit. Run with FINEWINE_JIT_STATS=1 to see the page
 * flips, and with FEX_JITBUFFERS=0 for the behaviour before. */
#include <windows.h>
#include <stdio.h>

#define THREADS 8
#define CALLEES 2000
#define SPACING 32          /* bytes between callees: many on each page */
#define RUNS    20
#define ROUNDS  4

typedef unsigned (*driver_t)(void);

struct work
{
    int index;
    unsigned char *mem;
    unsigned char *callees;
    driver_t driver;
    unsigned values[CALLEES];
    double first_ms, steady_ms, rewrite_ms;
    long bad;
};

static LARGE_INTEGER freq;
static HANDLE start_event;

static double now_ms(void)
{
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return t.QuadPart * 1000.0 / freq.QuadPart;
}

static void put_callee(struct work *w, int i, unsigned value)
{
    unsigned char *at = w->callees + i * SPACING;
    at[0] = 0xb8;                       /* mov eax, imm32 */
    memcpy(at + 1, &value, 4);
    at[5] = 0xc3;                       /* ret */
    w->values[i] = value;
}

static unsigned expected(struct work *w)
{
    unsigned sum = 0;
    for (int i = 0; i < CALLEES; i++) sum += w->values[i];
    return sum;
}

/* push ebx; xor ebx, ebx; { call callee; add ebx, eax } ...; mov eax, ebx; pop ebx; ret
 * (the same bytes in 32- and 64-bit code) */
static void build(struct work *w)
{
    unsigned char *p;

    w->mem = VirtualAlloc(NULL, 0x40000 + CALLEES * SPACING, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    w->callees = w->mem + 0x40000;
    for (int i = 0; i < CALLEES; i++) put_callee(w, i, (unsigned)(w->index * 100000 + i * 7 + 1));
    p = w->mem;
    *p++ = 0x53;
    *p++ = 0x31; *p++ = 0xdb;
    for (int i = 0; i < CALLEES; i++)
    {
        int rel = (int)((w->callees + i * SPACING) - (p + 5));
        *p++ = 0xe8;
        memcpy(p, &rel, 4); p += 4;
        *p++ = 0x01; *p++ = 0xc3;
    }
    *p++ = 0x89; *p++ = 0xd8;
    *p++ = 0x5b;
    *p++ = 0xc3;
    w->driver = (driver_t)w->mem;
}

static void check(struct work *w, const char *what)
{
    unsigned got = w->driver(), want = expected(w);
    if (got != want && w->bad++ < 4)
        printf("thread %d, %s: sum %u, expected %u\n", w->index, what, got, want);
}

static DWORD WINAPI worker(void *arg)
{
    struct work *w = arg;
    double t;

    build(w);
    WaitForSingleObject(start_event, INFINITE);

    t = now_ms();
    check(w, "first run");
    w->first_ms = now_ms() - t;

    t = now_ms();
    for (int run = 0; run < RUNS; run++) check(w, "later run");
    w->steady_ms = now_ms() - t;

    t = now_ms();
    for (int round = 1; round <= ROUNDS; round++)
    {
        for (int i = 0; i < CALLEES; i++) put_callee(w, i, w->values[i] + round * 3);
        check(w, "after rewrite");
    }
    w->rewrite_ms = now_ms() - t;
    return 0;
}

int main(void)
{
    static struct work work[THREADS];
    HANDLE threads[THREADS];
    double first = 0, steady = 0, rewrite = 0;
    long bad = 0;

    QueryPerformanceFrequency(&freq);
    start_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    for (int i = 0; i < THREADS; i++)
    {
        work[i].index = i;
        threads[i] = CreateThread(NULL, 0, worker, &work[i], 0, NULL);
    }
    Sleep(100);
    SetEvent(start_event);
    WaitForMultipleObjects(THREADS, threads, TRUE, INFINITE);

    for (int i = 0; i < THREADS; i++)
    {
        bad += work[i].bad;
        if (work[i].first_ms > first) first = work[i].first_ms;
        if (work[i].steady_ms > steady) steady = work[i].steady_ms;
        if (work[i].rewrite_ms > rewrite) rewrite = work[i].rewrite_ms;
    }
    if (bad)
    {
        printf("code-buffer-churn: FAILED, %ld wrong sums\n", bad);
        return 1;
    }
    printf("code-buffer-churn: ok %d blocks, first %.0f ms, steady %.0f ms, rewrites %.0f ms\n",
           THREADS * CALLEES * 2, first, steady, rewrite);
    return 0;
}
