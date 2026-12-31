/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Short x64 CPU and Windows API workloads for fex-x64-bench.py. Keep the
 * same checked wait loops as bench.c, but not its long contention tests. */
#define main all_benchmarks
#include "bench.c"
#undef main

int main(void)
{
    enum { count = 50000 };
    LARGE_INTEGER counter;
    uint64_t sum = 0;
    setvbuf(stdout, NULL, _IONBF, 0);
    bench_integer();
    bench_hash();
    bench_float();
    bench_calls();

    HANDLE event = CreateEventW(NULL, FALSE, FALSE, NULL);
    HANDLE mutex = CreateMutexW(NULL, FALSE, NULL);
    HANDLE sem = CreateSemaphoreW(NULL, 1, 1, NULL);
    sync_check(event && mutex && sem, "create synchronisation objects");
    for (int pass = 0; pass < 3; ++pass) {
        double t = now_ms();
        for (int i = 0; i < 1000000; ++i) {
            if (!QueryPerformanceCounter(&counter)) return 1;
            sum += counter.QuadPart;
        }
        REPORT("QPC (1M)", t);
        t = now_ms(); sync_poll(event, count); REPORT("event poll (50k)", t);
        t = now_ms(); sync_event_pairs(event, count); REPORT("event pair (50k)", t);
        t = now_ms(); sync_mutex_pairs(mutex, count); REPORT("mutex pair (50k)", t);
        t = now_ms(); sync_semaphore_pairs(sem, count); REPORT("semaphore pair (50k)", t);
        t = now_ms();
        for (int i = 0; i < count; ++i) SwitchToThread();
        REPORT("SwitchToThread (50k)", t);
        t = now_ms();
        for (int i = 0; i < 4096; ++i) {
            void *p = VirtualAlloc(NULL, 65536, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
            sync_check(p != NULL, "VirtualAlloc");
            *(volatile char *)p = 1;
            sync_check(VirtualFree(p, 0, MEM_RELEASE), "VirtualFree");
        }
        REPORT("VirtualAlloc 64k (4096)", t);
        t = now_ms();
        for (int i = 0; i < 10000; ++i) {
            HANDLE h = CreateEventW(NULL, FALSE, FALSE, NULL);
            sync_check(h && CloseHandle(h), "create/close event");
        }
        REPORT("Create/close (10k)", t);
    }
    sink = sum;
    sync_check(CloseHandle(event) && CloseHandle(mutex) && CloseHandle(sem), "close synchronisation objects");
    return 0;
}
