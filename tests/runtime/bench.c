/* bench.c: where the time goes in the FineWine stack.
 *
 * The same small workloads built four ways, so that each layer's cost can be read off by
 * comparing columns: a native Mac program (the hardware), an x86_64 Mac program (Rosetta, for
 * reference), a Windows ARM64 program (Wine alone) and a Windows x64 program (Wine and FEX).
 * The CPU tests are the same code everywhere; the Windows-only ones time system calls and
 * synchronisation. Prints one line per test, in milliseconds; lower is better.
 * Windows also has opt-in sync-detail, wait-any, wait-any-timed, wait-all and
 * data-reads [threads] groups with per-operation and CPU times.
 * Run by scripts/bench-finewine-runtime.sh. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#ifdef _WIN32
#include <windows.h>
static double now_ms(void) { LARGE_INTEGER c, f; QueryPerformanceCounter(&c); QueryPerformanceFrequency(&f); return 1000.0 * (double)c.QuadPart / (double)f.QuadPart; }
typedef HANDLE thread_t;
#define THREAD_FN(name) static DWORD WINAPI name(void *arg)
#define THREAD_RET return 0
static thread_t start_thread(LPTHREAD_START_ROUTINE fn, void *arg) { return CreateThread(NULL, 0, fn, arg, 0, NULL); }
static void join_thread(thread_t t) { WaitForSingleObject(t, INFINITE); CloseHandle(t); }
#else
#include <pthread.h>
#include <time.h>
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
typedef pthread_t thread_t;
#define THREAD_FN(name) static void *name(void *arg)
#define THREAD_RET return NULL
static thread_t start_thread(void *(*fn)(void *), void *arg) { pthread_t t; pthread_create(&t, NULL, fn, arg); return t; }
static void join_thread(thread_t t) { pthread_join(t, NULL); }
#endif

static volatile uint64_t sink;
#define REPORT(name, t0) printf("%-34s %9.1f ms\n", name, now_ms() - (t0))

/* Integer work with data-dependent branches. */
static void bench_integer(void)
{
    enum { N = 4000000 }; uint8_t *sieve = malloc(N); uint64_t count = 0;
    double t0 = now_ms();
    for (int rep = 0; rep < 6; rep++) {
        memset(sieve, 1, N);
        for (uint32_t i = 2; i * i < N; i++) if (sieve[i]) for (uint32_t j = i * i; j < N; j += i) sieve[j] = 0;
        for (uint32_t i = 2; i < N; i++) count += sieve[i];
    }
    sink = count; REPORT("integer (sieve)", t0); free(sieve);
}

/* Hashing: shifts, multiplies, no memory traffic. */
static void bench_hash(void)
{
    uint64_t h = 1469598103934665603ull; double t0 = now_ms();
    for (uint64_t i = 0; i < 300000000ull; i++) { h ^= i; h *= 1099511628211ull; h ^= h >> 29; }
    sink = h; REPORT("integer (hash loop)", t0);
}

/* Double-precision floating point. */
static void bench_float(void)
{
    enum { N = 220 }; static double a[N][N], b[N][N], c[N][N];
    for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) { a[i][j] = i * 0.5 + j; b[i][j] = i - j * 0.25; }
    double t0 = now_ms();
    for (int rep = 0; rep < 6; rep++)
        for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) { double s = 0; for (int k = 0; k < N; k++) s += a[i][k] * b[k][j]; c[i][j] = s; }
    sink = (uint64_t)c[N / 2][N / 2]; REPORT("floating point (matrix multiply)", t0);
}

/* The maths library: square roots, sines, as a game's physics or animation code would. */
static void bench_libm(void)
{
    double s = 0; double t0 = now_ms();
    for (int i = 1; i < 20000000; i++) s += sqrt((double)i) * sin(i * 0.001) + cosf(i * 0.002f);
    sink = (uint64_t)s; REPORT("maths library (sqrt, sin, cos)", t0);
}

/* Memory bandwidth and a cache-hostile pointer chase. */
static void bench_memory(void)
{
    enum { N = 64 << 20 }; char *a = malloc(N), *b = malloc(N);
    memset(a, 1, N); memset(b, 2, N);
    double t0 = now_ms();
    uint64_t sum = 0;
    for (int rep = 0; rep < 12; rep++) { memcpy(a, b, N); sum += (unsigned char)a[(rep * 4099) % N]; memset(b, rep, N); sum += (unsigned char)b[(rep * 8191) % N]; sink = sum; }
    REPORT("memory (copy and fill 64 MB)", t0);
    enum { M = 1 << 22 }; uint32_t *next = malloc(M * sizeof(*next)); uint32_t x = 12345;
    for (uint32_t i = 0; i < M; i++) next[i] = i;
    for (uint32_t i = M - 1; i > 0; i--) { x = x * 1664525u + 1013904223u; uint32_t j = x % i; uint32_t t = next[i]; next[i] = next[j]; next[j] = t; }
    t0 = now_ms(); uint32_t p = 0;
    for (int i = 0; i < 20000000; i++) p = next[p];
    sink = p; REPORT("memory (pointer chase)", t0); free(a); free(b); free(next);
}

/* Calls through pointers: what virtual calls and script interpreters do, and what a binary
 * translator finds hardest. */
typedef uint64_t (*op_fn)(uint64_t);
static uint64_t op_a(uint64_t v) { return v * 3 + 1; }
static uint64_t op_b(uint64_t v) { return v ^ (v >> 7); }
static uint64_t op_c(uint64_t v) { return v + 0x9e3779b9; }
static uint64_t op_d(uint64_t v) { return (v << 5) | (v >> 59); }
static void bench_calls(void)
{
    op_fn volatile table[4] = { op_a, op_b, op_c, op_d }; uint64_t v = 1; double t0 = now_ms();
    for (uint32_t i = 0; i < 200000000u; i++) v = table[(i ^ (uint32_t)v) & 3](v);
    sink = v; REPORT("indirect calls", t0);
}

/* Atomic operations, alone and fought over by four threads. On x64 every one of these is a
 * locked instruction, which the translator has to make atomic on ARM. */
static volatile long shared_counter;
static uint32_t padded[4 * 16];
THREAD_FN(atomic_worker)
{
    for (int i = 0; i < 20000000; i++) {
#ifdef _WIN32
        InterlockedIncrement(&shared_counter);
#else
        __sync_fetch_and_add(&shared_counter, 1);
#endif
    }
    THREAD_RET;
}
/* Four threads, each writing its own memory: plain stores, which is where emulating x86's
 * memory ordering costs, if it is being emulated. */
THREAD_FN(store_worker)
{
    volatile uint32_t *mine = (volatile uint32_t *)arg; uint32_t x = 1;
    for (int i = 0; i < 200000000; i++) { x = x * 1664525u + 1013904223u; *mine = x; x += *mine; }
    THREAD_RET;
}
static void bench_atomics(void)
{
    double t0 = now_ms(); atomic_worker(NULL); REPORT("atomics (one thread)", t0);
    thread_t t[4]; t0 = now_ms();
    for (int i = 0; i < 4; i++) t[i] = start_thread(atomic_worker, NULL);
    for (int i = 0; i < 4; i++) join_thread(t[i]);
    REPORT("atomics (four threads, contended)", t0);
    t0 = now_ms();
    for (int i = 0; i < 4; i++) t[i] = start_thread(store_worker, &padded[i * 16]);
    for (int i = 0; i < 4; i++) join_thread(t[i]);
    REPORT("plain loads and stores (4 threads)", t0);
}

#ifdef _WIN32
/* Two threads handing a baton back and forth with events: how game engines wake workers. */
static HANDLE ping, pong; enum { ROUNDS = 100000 };
THREAD_FN(ponger) { for (int i = 0; i < ROUNDS; i++) { WaitForSingleObject(ping, INFINITE); SetEvent(pong); } THREAD_RET; }
static void bench_sync(void)
{
    ping = CreateEventW(NULL, FALSE, FALSE, NULL); pong = CreateEventW(NULL, FALSE, FALSE, NULL);
    thread_t t = start_thread(ponger, NULL); double t0 = now_ms();
    for (int i = 0; i < ROUNDS; i++) { SetEvent(ping); WaitForSingleObject(pong, INFINITE); }
    REPORT("events (100k round trips)", t0); join_thread(t);

    HANDLE mutex = CreateMutexW(NULL, FALSE, NULL), sem = CreateSemaphoreW(NULL, 1, 1, NULL); t0 = now_ms();
    for (int i = 0; i < 1000000; i++) { WaitForSingleObject(mutex, INFINITE); ReleaseMutex(mutex); }
    REPORT("mutex (1M uncontended)", t0); t0 = now_ms();
    for (int i = 0; i < 1000000; i++) { WaitForSingleObject(sem, INFINITE); ReleaseSemaphore(sem, 1, NULL); }
    REPORT("semaphore (1M uncontended)", t0);
    CRITICAL_SECTION cs; InitializeCriticalSection(&cs); t0 = now_ms();
    for (int i = 0; i < 20000000; i++) { EnterCriticalSection(&cs); LeaveCriticalSection(&cs); }
    REPORT("critical section (20M)", t0);
    SRWLOCK srw = SRWLOCK_INIT; t0 = now_ms();
    for (int i = 0; i < 20000000; i++) { AcquireSRWLockExclusive(&srw); ReleaseSRWLockExclusive(&srw); }
    REPORT("SRW lock (20M)", t0);
}

/* Smaller, checked sync workloads for targeted comparisons, not part of the default run. */
enum { SYNC_WARMUP = 512, SYNC_OPS = 500000, SYNC_WORKER_OPS = 100000,
       SYNC_BATON_ROUNDS = 5000, SYNC_TIMEOUT_MS = 5000 };

static void sync_check(BOOL ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "sync-detail: %s failed (error %lu)\n", what, (unsigned long)GetLastError());
        exit(EXIT_FAILURE);
    }
}

static void sync_check_wait(DWORD result, DWORD expected, const char *what)
{
    sync_check(result != WAIT_FAILED, what);
    if (result != expected) {
        fprintf(stderr, "sync-detail: %s returned %#lx, expected %#lx\n",
                what, (unsigned long)result, (unsigned long)expected);
        exit(EXIT_FAILURE);
    }
}

static void sync_wait(HANDLE handle, DWORD timeout)
{
    sync_check_wait(WaitForSingleObject(handle, timeout), WAIT_OBJECT_0, "wait");
}

static void sync_wait_all(HANDLE *handles, DWORD count)
{
    sync_check_wait(WaitForMultipleObjects(count, handles, TRUE, SYNC_TIMEOUT_MS), WAIT_OBJECT_0, "wait for all workers");
}

struct sync_stamp { double wall_ms; uint64_t user, kernel; };

static uint64_t sync_ticks(FILETIME time)
{
    return (uint64_t)time.dwHighDateTime << 32 | time.dwLowDateTime;
}

static struct sync_stamp sync_cpu_time(void)
{
    FILETIME created, exited, kernel, user;
    sync_check(GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user), "GetProcessTimes");
    return (struct sync_stamp){0, sync_ticks(user), sync_ticks(kernel)};
}

static struct sync_stamp sync_start(void)
{
    struct sync_stamp start = sync_cpu_time();
    start.wall_ms = now_ms();
    return start;
}

static void sync_report(const char *name, struct sync_stamp start, unsigned count)
{
    double elapsed = now_ms() - start.wall_ms;
    struct sync_stamp end = sync_cpu_time();
    printf("%-34s %8.3f ms  %9.1f ns/op  %6.2f ms user  %6.2f ms kernel  (%u ops)\n",
           name, elapsed, elapsed * 1e6 / count,
           (end.user - start.user) / 1e4, (end.kernel - start.kernel) / 1e4, count);
}

static void sync_mutex_pairs(HANDLE mutex, unsigned count)
{
    for (unsigned i = 0; i < count; ++i) {
        sync_wait(mutex, 0);
        sync_check(ReleaseMutex(mutex), "ReleaseMutex");
    }
}

static void sync_semaphore_pairs(HANDLE sem, unsigned count)
{
    for (unsigned i = 0; i < count; ++i) {
        sync_wait(sem, 0);
        sync_check(ReleaseSemaphore(sem, 1, NULL), "ReleaseSemaphore");
    }
}

static void sync_event_pairs(HANDLE event, unsigned count)
{
    for (unsigned i = 0; i < count; ++i) {
        sync_check(SetEvent(event), "SetEvent");
        sync_wait(event, 0);
    }
}

static void sync_poll(HANDLE event, unsigned count)
{
    for (unsigned i = 0; i < count; ++i)
        sync_check_wait(WaitForSingleObject(event, 0), WAIT_TIMEOUT, "unsignaled event poll");
}

typedef BOOL (WINAPI *wait_on_address_fn)(volatile void *, void *, SIZE_T, DWORD);

static void sync_address_mismatches(wait_on_address_fn wait_on_address, unsigned count)
{
    LONG value = 1, compare = 0;
    for (unsigned i = 0; i < count; ++i)
        sync_check(wait_on_address(&value, &compare, sizeof(compare), 0), "WaitOnAddress mismatch");
}

/* Measure the two halves of the address-wait machinery separately: SRW locks
 * on idle memory, then the alert delivered before a thread can go to sleep. */
static void sync_fast_paths(void)
{
    typedef LONG (WINAPI *alert_fn)(HANDLE);
    typedef LONG (WINAPI *wait_alert_fn)(const void *, const LARGE_INTEGER *);
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    alert_fn alert = (alert_fn)GetProcAddress(ntdll, "NtAlertThreadByThreadId");
    wait_alert_fn wait_alert = (wait_alert_fn)GetProcAddress(ntdll, "NtWaitForAlertByThreadId");
    HANDLE self = (HANDLE)(ULONG_PTR)GetCurrentThreadId();
    LARGE_INTEGER zero = {0};
    SRWLOCK lock = SRWLOCK_INIT;
    struct sync_stamp start;

    for (unsigned pass = 0; pass < 2; ++pass) {
        unsigned count = pass ? SYNC_OPS : SYNC_WARMUP;
        start = sync_start();
        for (unsigned i = 0; i < count; ++i) {
            AcquireSRWLockExclusive(&lock);
            ReleaseSRWLockExclusive(&lock);
        }
        if (pass) sync_report("SRW exclusive pair", start, count);
        start = sync_start();
        for (unsigned i = 0; i < count; ++i) {
            AcquireSRWLockShared(&lock);
            ReleaseSRWLockShared(&lock);
        }
        if (pass) sync_report("SRW shared pair", start, count);
        if (!alert || !wait_alert) continue;
        start = sync_start();
        for (unsigned i = 0; i < count; ++i) {
            sync_check_wait(alert(self), 0, "NtAlertThreadByThreadId");
            sync_check_wait(wait_alert(NULL, &zero), 0x101 /* STATUS_ALERTED */, "pending alert");
        }
        if (pass) sync_report("thread alert + consume (0 ms)", start, count);
        start = sync_start();
        for (unsigned i = 0; i < count; ++i)
            sync_check_wait(wait_alert(NULL, &zero), WAIT_TIMEOUT, "empty alert poll");
        if (pass) sync_report("thread alert poll (0 ms)", start, count);
    }
}

struct sync_mutex_worker { HANDLE mutex, ready, go, done; };

THREAD_FN(sync_mutex_worker)
{
    const struct sync_mutex_worker *worker = arg;
    sync_mutex_pairs(worker->mutex, SYNC_WARMUP);
    sync_check(SetEvent(worker->ready), "SetEvent ready");
    sync_wait(worker->go, SYNC_TIMEOUT_MS);
    sync_mutex_pairs(worker->mutex, SYNC_WORKER_OPS);
    sync_check(SetEvent(worker->done), "SetEvent worker done");
    THREAD_RET;
}

static void sync_parallel_mutexes(const HANDLE *mutexes, unsigned stride, const char *name)
{
    enum { WORKERS = 4 };
    HANDLE go = CreateEventW(NULL, TRUE, FALSE, NULL);
    HANDLE ready[WORKERS], done[WORKERS], threads[WORKERS];
    struct sync_mutex_worker worker[WORKERS];
    sync_check(go != NULL, "CreateEventW start gate");
    for (unsigned i = 0; i < WORKERS; ++i) {
        ready[i] = CreateEventW(NULL, FALSE, FALSE, NULL);
        sync_check(ready[i] != NULL, "CreateEventW worker ready");
        done[i] = CreateEventW(NULL, FALSE, FALSE, NULL);
        sync_check(done[i] != NULL, "CreateEventW worker done");
        worker[i] = (struct sync_mutex_worker){mutexes[i * stride], ready[i], go, done[i]};
        threads[i] = start_thread(sync_mutex_worker, &worker[i]);
        sync_check(threads[i] != NULL, "CreateThread mutex worker");
    }
    sync_wait_all(ready, WORKERS);
    struct sync_stamp start = sync_start();
    sync_check(SetEvent(go), "SetEvent start gate");
    sync_wait_all(done, WORKERS);
    sync_report(name, start, WORKERS * SYNC_WORKER_OPS);
    sync_wait_all(threads, WORKERS);
    for (unsigned i = 0; i < WORKERS; ++i) {
        sync_check(CloseHandle(ready[i]), "CloseHandle worker ready");
        sync_check(CloseHandle(done[i]), "CloseHandle worker done");
        sync_check(CloseHandle(threads[i]), "CloseHandle mutex worker");
    }
    sync_check(CloseHandle(go), "CloseHandle start gate");
}

struct sync_baton { HANDLE ping, pong; };

THREAD_FN(sync_baton_worker)
{
    const struct sync_baton *baton = arg;
    for (unsigned i = 0; i < SYNC_WARMUP + SYNC_BATON_ROUNDS; ++i) {
        sync_wait(baton->ping, SYNC_TIMEOUT_MS);
        sync_check(SetEvent(baton->pong), "SetEvent pong");
    }
    THREAD_RET;
}

static void sync_baton_rounds(const struct sync_baton *baton, unsigned count)
{
    for (unsigned i = 0; i < count; ++i) {
        sync_check(SetEvent(baton->ping), "SetEvent ping");
        sync_wait(baton->pong, SYNC_TIMEOUT_MS);
    }
}

/* One op is one wait, plus a release for the mixed WaitAll case. */
static void bench_multi_case(const HANDLE *handles, unsigned count, BOOL all, DWORD timeout,
                             DWORD expected, HANDLE mutex, const char *label)
{
    char name[64];
    snprintf(name, sizeof(name), "%s %u (%s, %lu ms)", all ? "WaitAll" : "WaitAny", count, label, timeout);
    for (unsigned pass = 0; pass < 2; ++pass) {
        unsigned ops = pass ? SYNC_OPS : SYNC_WARMUP;
        struct sync_stamp start = sync_start();
        for (unsigned i = 0; i < ops; ++i) {
            sync_check_wait(WaitForMultipleObjects(count, handles, all, timeout), expected, name);
            if (mutex) sync_check(ReleaseMutex(mutex), "ReleaseMutex WaitAll");
        }
        if (pass) sync_report(name, start, ops);
    }
}

static void bench_multi(BOOL all, DWORD timeout)
{
    static const unsigned sizes[] = {2, 8, MAXIMUM_WAIT_OBJECTS};
    HANDLE handles[MAXIMUM_WAIT_OBJECTS];
    HANDLE mutex = all ? CreateMutexW(NULL, FALSE, NULL) : NULL;
    if (all) sync_check(mutex != NULL, "CreateMutexW WaitAll");
    for (unsigned i = 0; i < MAXIMUM_WAIT_OBJECTS; ++i) {
        handles[i] = CreateEventW(NULL, TRUE, all, NULL);
        sync_check(handles[i] != NULL, "CreateEventW multi-wait");
    }
    for (unsigned s = 0; s < ARRAYSIZE(sizes); ++s) {
        unsigned count = sizes[s];
        if (all) bench_multi_case(handles, count, TRUE, 0, WAIT_OBJECT_0, NULL, "ready");
        if (timeout && count > 2) {
            sync_check(SetEvent(handles[1]), "set second event");
            bench_multi_case(handles, count, FALSE, timeout, WAIT_OBJECT_0 + 1, NULL, "second");
            sync_check(ResetEvent(handles[1]), "reset second event");
        }
        for (unsigned end = 0; end < 2; ++end) {
            unsigned index = end ? count - 1 : 0;
            HANDLE event = handles[index];
            sync_check(all ? ResetEvent(event) : SetEvent(event), "change wait event");
            bench_multi_case(handles, count, all, timeout, all ? WAIT_TIMEOUT : WAIT_OBJECT_0 + index, NULL,
                             all ? (end ? "last clear" : "first clear") : (end ? "last" : "first"));
            sync_check(all ? SetEvent(event) : ResetEvent(event), "restore wait event");
        }
        if (all) {
            HANDLE last = handles[count - 1];
            handles[count - 1] = mutex;
            bench_multi_case(handles, count, TRUE, 0, WAIT_OBJECT_0, mutex, "mutex + release");
            handles[count - 1] = last;
        } else if (!timeout) bench_multi_case(handles, count, FALSE, 0, WAIT_TIMEOUT, NULL, "miss");
    }
    if (mutex) sync_check(CloseHandle(mutex), "CloseHandle WaitAll mutex");
    for (unsigned i = 0; i < MAXIMUM_WAIT_OBJECTS; ++i)
        sync_check(CloseHandle(handles[i]), "CloseHandle multi-wait event");
}

static void bench_sync_detail(void)
{
    enum { HANDLE_STRIDE = 32, MUTEXES = 3 * HANDLE_STRIDE + 1 };
    HANDLE mutexes[MUTEXES], sem, event, worker;
    struct sync_baton baton;
    struct sync_stamp start;
    HMODULE kernelbase = GetModuleHandleW(L"kernelbase.dll");
    sync_check(kernelbase != NULL, "GetModuleHandleW kernelbase.dll");
    wait_on_address_fn wait_on_address = (wait_on_address_fn)GetProcAddress(kernelbase, "WaitOnAddress");
    sync_check(wait_on_address != NULL, "GetProcAddress WaitOnAddress");

    /* Keep intervening mutex handles live so they cannot be reused between worker handles. */
    for (unsigned i = 0; i < MUTEXES; ++i) {
        mutexes[i] = CreateMutexW(NULL, FALSE, NULL);
        sync_check(mutexes[i] != NULL, "CreateMutexW");
    }
    sem = CreateSemaphoreW(NULL, 1, 1, NULL);
    sync_check(sem != NULL, "CreateSemaphoreW");
    event = CreateEventW(NULL, FALSE, FALSE, NULL);
    sync_check(event != NULL, "CreateEventW");

    puts("sync-detail: op = pair, call, or baton round trip as named; CPU ms sum this process's threads (OS granularity).");
    sync_mutex_pairs(mutexes[0], SYNC_WARMUP);
    start = sync_start();
    sync_mutex_pairs(mutexes[0], SYNC_OPS);
    sync_report("mutex wait/release pair", start, SYNC_OPS);
    sync_semaphore_pairs(sem, SYNC_WARMUP);
    start = sync_start();
    sync_semaphore_pairs(sem, SYNC_OPS);
    sync_report("semaphore wait/release pair", start, SYNC_OPS);
    sync_event_pairs(event, SYNC_WARMUP);
    start = sync_start();
    sync_event_pairs(event, SYNC_OPS);
    sync_report("auto event set/consume pair", start, SYNC_OPS);
    sync_poll(event, SYNC_WARMUP);
    start = sync_start();
    sync_poll(event, SYNC_OPS);
    sync_report("unsignaled event poll (0 ms)", start, SYNC_OPS);

    /* Separately measure signaling without a wait or a state transition. */
    sync_check(SetEvent(event), "SetEvent");
    for (unsigned i = 0; i < SYNC_WARMUP; ++i) sync_check(SetEvent(event), "SetEvent");
    start = sync_start();
    for (unsigned i = 0; i < SYNC_OPS; ++i) sync_check(SetEvent(event), "SetEvent");
    sync_report("SetEvent (already signaled)", start, SYNC_OPS);
    sync_wait(event, 0);

    /* A relative timeout should not require a clock read on a ready object. */
    HANDLE ready = CreateEventW(NULL, TRUE, TRUE, NULL);
    sync_check(ready != NULL, "CreateEventW ready");
    for (unsigned i = 0; i < SYNC_WARMUP; ++i) sync_wait(ready, SYNC_TIMEOUT_MS);
    start = sync_start();
    for (unsigned i = 0; i < SYNC_OPS; ++i) sync_wait(ready, SYNC_TIMEOUT_MS);
    sync_report("ready event wait (finite)", start, SYNC_OPS);
    sync_check(CloseHandle(ready), "CloseHandle ready");

    sync_address_mismatches(wait_on_address, SYNC_WARMUP);
    start = sync_start();
    sync_address_mismatches(wait_on_address, SYNC_OPS);
    sync_report("WaitOnAddress mismatch", start, SYNC_OPS);

    sync_fast_paths();
    sync_parallel_mutexes(mutexes, 1, "4 mutex pairs (nearby handles)");
    sync_parallel_mutexes(mutexes, HANDLE_STRIDE, "4 mutex pairs (spaced handles)");

    baton.ping = CreateEventW(NULL, FALSE, FALSE, NULL);
    sync_check(baton.ping != NULL, "CreateEventW ping");
    baton.pong = CreateEventW(NULL, FALSE, FALSE, NULL);
    sync_check(baton.pong != NULL, "CreateEventW pong");
    worker = start_thread(sync_baton_worker, &baton);
    sync_check(worker != NULL, "CreateThread baton worker");
    sync_baton_rounds(&baton, SYNC_WARMUP);
    start = sync_start();
    sync_baton_rounds(&baton, SYNC_BATON_ROUNDS);
    sync_report("auto event baton round trip", start, SYNC_BATON_ROUNDS);
    sync_wait(worker, SYNC_TIMEOUT_MS);

    sync_check(CloseHandle(worker), "CloseHandle baton worker");
    sync_check(CloseHandle(baton.pong), "CloseHandle pong");
    sync_check(CloseHandle(baton.ping), "CloseHandle ping");
    sync_check(CloseHandle(event), "CloseHandle event");
    sync_check(CloseHandle(sem), "CloseHandle semaphore");
    for (unsigned i = 0; i < MUTEXES; ++i)
        sync_check(CloseHandle(mutexes[i]), "CloseHandle mutex");
}

/* Measure data-only operations with an idle guest thread population. */
enum { DATA_THREADS = 256, DATA_WARMUP = 64, DATA_OPS = 2048, DATA_SIZE = 4096 };
struct data_gate { HANDLE ready, stop; };

THREAD_FN(data_worker)
{
    const struct data_gate *gate = arg;
    /* One semaphore credit per worker, even when several arrive together. */
    return SignalObjectAndWait(gate->ready, gate->stop, 30000, FALSE);
}

/* Share a timeout across the whole group, including groups larger than WaitAll allows. */
static BOOL data_wait(HANDLE handle, ULONGLONG deadline)
{
    ULONGLONG now = GetTickCount64();
    return WaitForSingleObject(handle, now < deadline ? (DWORD)(deadline - now) : 0) == WAIT_OBJECT_0;
}

static const char *data_views(HANDLE mapping, const BYTE *pattern)
{
    for (unsigned pass = 0; pass < 2; ++pass) {
        unsigned count = pass ? DATA_OPS : DATA_WARMUP;
        struct sync_stamp start = sync_start();
        for (unsigned i = 0; i < count; ++i) {
            const BYTE *view = MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, DATA_SIZE);
            if (!view) return "MapViewOfFile failed";
            int mismatch = memcmp(view, pattern, DATA_SIZE);
            if (!UnmapViewOfFile(view)) return "UnmapViewOfFile failed";
            if (mismatch) return "incorrect MapViewOfFile contents";
        }
        if (pass) sync_report("MapViewOfFile/check/unmap (4 KiB)", start, count);
    }
    return NULL;
}

static const char *data_cases(HANDLE file)
{
    BYTE pattern[DATA_SIZE], buf[DATA_SIZE];
    DWORD n;
    for (unsigned i = 0; i < DATA_SIZE; ++i) pattern[i] = (BYTE)(i ^ (i >> 8));
    if (!WriteFile(file, pattern, DATA_SIZE, &n, NULL) || n != DATA_SIZE)
        return "could not write the 4 KiB test block";

    for (unsigned pass = 0; pass < 2; ++pass) {
        unsigned count = pass ? DATA_OPS : DATA_WARMUP;
        struct sync_stamp start = sync_start();
        for (unsigned i = 0; i < count; ++i) {
            buf[0] = 0xff; /* A stale buffer must not pass as another successful read. */
            if (SetFilePointer(file, 0, NULL, FILE_BEGIN) != 0) return "SetFilePointer failed";
            if (!ReadFile(file, buf, DATA_SIZE, &n, NULL)) return "ReadFile failed";
            if (n != DATA_SIZE || memcmp(buf, pattern, DATA_SIZE)) return "incorrect ReadFile result";
        }
        if (pass) sync_report("seek + ReadFile + check (4 KiB)", start, count);

        start = sync_start();
        for (unsigned i = 0; i < count; ++i) {
            BYTE *page = VirtualAlloc(NULL, DATA_SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
            if (!page) return "VirtualAlloc failed";
            *(volatile BYTE *)page = 1;
            if (!VirtualFree(page, 0, MEM_RELEASE)) return "VirtualFree failed";
        }
        if (pass) sync_report("VirtualAlloc/touch/free (4 KiB)", start, count);
    }

    HANDLE mapping = CreateFileMappingW(file, NULL, PAGE_READONLY, 0, 0, NULL);
    if (!mapping) return "CreateFileMappingW failed";
    const char *error = data_views(mapping, pattern);
    if (!CloseHandle(mapping)) return "cannot close file mapping";
    return error;
}

static int bench_data_reads(int argc, char **argv)
{
    const char *arg = argc > 2 ? argv[2] : "0", *error = NULL;
    char *end;
    unsigned long count = strtoul(arg, &end, 10);
    HANDLE workers[DATA_THREADS], file;
    struct data_gate gate;
    unsigned started = 0;
    WCHAR dir[MAX_PATH], path[MAX_PATH];
    ULONGLONG deadline;
    if (argc > 3 || *arg < '0' || *arg > '9' || *end || count > DATA_THREADS) {
        fprintf(stderr, "usage: %s data-reads [threads (0-%u)]\n", argv[0], (unsigned)DATA_THREADS);
        return EXIT_FAILURE;
    }

    /* A nonzero unique ID requests only a name. CREATE_NEW owns creation exclusively. */
    DWORD len = GetTempPathW(ARRAYSIZE(dir), dir);
    if (!len || len > MAX_PATH - 14 || !GetTempFileNameW(dir, L"fwd", GetCurrentProcessId() | 1, path)) {
        fprintf(stderr, "data-reads: cannot get a temporary file name\n");
        return EXIT_FAILURE;
    }
    file = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (file == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "data-reads: CreateFileW failed (error %lu)\n", GetLastError());
        return EXIT_FAILURE;
    }

    gate.ready = CreateSemaphoreW(NULL, 0, DATA_THREADS, NULL);
    gate.stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!gate.ready || !gate.stop) { error = "cannot create worker gates"; goto done; }
    for (; started < count; ++started) {
        workers[started] = start_thread(data_worker, &gate);
        if (!workers[started]) { error = "CreateThread failed"; goto done; }
    }
    deadline = GetTickCount64() + SYNC_TIMEOUT_MS;
    for (unsigned i = 0; i < started; ++i) {
        if (!data_wait(gate.ready, deadline)) { error = "workers did not become ready"; goto done; }
    }
    printf("data-reads: %u parked threads\n", started);
    error = data_cases(file);

done:
    if (started && !SetEvent(gate.stop)) error = "cannot release workers";
    if (!CloseHandle(file)) error = "cannot close temporary file";
    deadline = GetTickCount64() + SYNC_TIMEOUT_MS;
    for (unsigned i = 0; i < started; ++i) {
        DWORD code;
        if (!data_wait(workers[i], deadline)) {
            /* Do not close the shared gates while a worker can still use them. */
            fprintf(stderr, "data-reads: worker did not exit\n");
            exit(EXIT_FAILURE);
        }
        if (!GetExitCodeThread(workers[i], &code) || code != WAIT_OBJECT_0) error = "worker wait failed";
        if (!CloseHandle(workers[i])) error = "cannot close worker handle";
    }
    if (gate.stop && !CloseHandle(gate.stop)) error = "cannot close stop event";
    if (gate.ready && !CloseHandle(gate.ready)) error = "cannot close ready semaphore";
    if (error) fprintf(stderr, "data-reads: %s\n", error);
    return error ? EXIT_FAILURE : EXIT_SUCCESS;
}

/* Calls into Windows: timers a game reads every frame, and calls that have to reach Wine's
 * Unix side or its server. */
static void bench_system(void)
{
    LARGE_INTEGER c; uint64_t s = 0; double t0 = now_ms();
    for (int i = 0; i < 5000000; i++) { QueryPerformanceCounter(&c); s += c.QuadPart; }
    REPORT("QueryPerformanceCounter (5M)", t0); t0 = now_ms();
    for (int i = 0; i < 5000000; i++) s += GetTickCount64();
    REPORT("GetTickCount64 (5M)", t0); t0 = now_ms();
    for (int i = 0; i < 200000; i++) { void *p = VirtualAlloc(NULL, 65536, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE); *(char *)p = 1; VirtualFree(p, 0, MEM_RELEASE); }
    REPORT("VirtualAlloc and free (200k)", t0); t0 = now_ms();
    for (int i = 0; i < 2000000; i++) { void *p = HeapAlloc(GetProcessHeap(), 0, 64 + (i & 255)); HeapFree(GetProcessHeap(), 0, p); }
    REPORT("heap alloc and free (2M)", t0); t0 = now_ms();
    for (int i = 0; i < 300000; i++) { HANDLE e = CreateEventW(NULL, FALSE, FALSE, NULL); CloseHandle(e); }
    REPORT("create and close a handle (300k)", t0); t0 = now_ms();
    for (int i = 0; i < 1000000; i++) SwitchToThread();
    REPORT("SwitchToThread (1M)", t0);
    char path[MAX_PATH], buf[4096]; GetTempPathA(sizeof(path), path); strcat(path, "finewine-bench.tmp");
    HANDLE f = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_FLAG_DELETE_ON_CLOSE, NULL); DWORD n;
    memset(buf, 7, sizeof(buf)); t0 = now_ms();
    for (int i = 0; i < 100000; i++) { SetFilePointer(f, 0, NULL, FILE_BEGIN); WriteFile(f, buf, sizeof(buf), &n, NULL); SetFilePointer(f, 0, NULL, FILE_BEGIN); ReadFile(f, buf, sizeof(buf), &n, NULL); }
    REPORT("file write and read 4 KB (100k)", t0); CloseHandle(f);
    sink = s;
}

/* Code that is generated and then run, over and over: what a game's script JIT, or a .NET
 * runtime, does. Each round writes new code into a writable and executable page and calls it. */
static void bench_jit(void)
{
    unsigned char *page = VirtualAlloc(NULL, 65536, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    if (!page) { printf("%-34s unavailable\n", "generated code (20k rewrites)"); return; }
    double t0 = now_ms(); uint64_t s = 0;
    for (uint32_t i = 0; i < 20000; i++) {
#if defined(_M_X64) || defined(__x86_64__) || defined(_M_IX86) || defined(__i386__)
        page[0] = 0xB8; memcpy(page + 1, &i, 4); page[5] = 0xC3;                       /* mov eax, i; ret */
#else
        uint32_t code[2] = { 0x52800000u | ((i & 0xFFFF) << 5), 0xD65F03C0u };         /* movz w0, #i; ret */
        memcpy(page, code, sizeof(code));
#endif
        FlushInstructionCache(GetCurrentProcess(), page, 16);
        s += ((uint32_t (*)(void))page)();
    }
    sink = s; REPORT("generated code (20k rewrites)", t0);
}
#endif

/* With an argument, runs only the group of tests of that name. */
int main(int argc, char **argv)
{
    const char *only = argc > 1 ? argv[1] : NULL;
#define GROUP(name, fn) if (!only || !strcmp(only, name)) fn()
    setvbuf(stdout, NULL, _IONBF, 0);
    GROUP("integer", bench_integer); GROUP("hash", bench_hash); GROUP("float", bench_float); GROUP("libm", bench_libm);
    GROUP("memory", bench_memory); GROUP("calls", bench_calls); GROUP("atomics", bench_atomics);
#ifdef _WIN32
    GROUP("system", bench_system); GROUP("sync", bench_sync); GROUP("jit", bench_jit);
    if (only && !strcmp(only, "sync-detail")) bench_sync_detail();
    if (only && !strcmp(only, "wait-any")) bench_multi(FALSE, 0);
    if (only && !strcmp(only, "wait-any-timed")) bench_multi(FALSE, SYNC_TIMEOUT_MS);
    if (only && !strcmp(only, "wait-all")) bench_multi(TRUE, 0);
    if (only && !strcmp(only, "data-reads")) return bench_data_reads(argc, argv);
#endif
    return 0;
}
