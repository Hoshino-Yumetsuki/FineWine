/* Keep LFH groups out of holes left by ordinary blocks (runtime 0185). */
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "heap-lfh:%d: %s failed\n", __LINE__, #expr); return 1; } } while (0)

static void *region(const void *ptr)
{
    MEMORY_BASIC_INFORMATION info;
    if (!VirtualQuery(ptr, &info, sizeof(info)) || info.State != MEM_COMMIT) return NULL;
    return info.AllocationBase;
}

static int test_isolation(void)
{
    HANDLE heap = HeapCreate(0, 0, 0);
    PROCESS_HEAP_ENTRY entry = {0};
    unsigned char *small[2048], *guard, *large, *p;
    void *warm[18], *hole, *lfh;
    ULONG_PTR start;
    unsigned int i, count = 0;
    int saw_guard = 0, saw_lfh = 0, saw_large = 0;

    CHECK(heap);
    CHECK((hole = HeapAlloc(heap, 0, 0x7b0)));
    start = (ULONG_PTR)hole;
    CHECK((guard = HeapAlloc(heap, 0, 0x100)));
    memset(guard, 0x55, 0x100);
    for (i = 0; i < ARRAYSIZE(warm); i++) CHECK((warm[i] = HeapAlloc(heap, 0, 0x20)));
    CHECK(HeapFree(heap, 0, hole));

    for (i = 0; i < ARRAYSIZE(small); i++) {
        CHECK((small[i] = HeapAlloc(heap, 0, 0x20)));
        CHECK((ULONG_PTR)small[i] - start >= 0x7b0);
        memset(small[i], i, 0x20);
    }
    lfh = region(small[0]);
    CHECK(lfh && lfh != region(guard));
    CHECK(HeapValidate(heap, 0, small[0]) && HeapValidate(heap, 0, NULL));
    CHECK((large = HeapAlloc(heap, 0, 0x200000)));
    while (HeapWalk(heap, &entry)) {
        CHECK(++count < 4096);
        if ((entry.wFlags & PROCESS_HEAP_REGION) && entry.lpData == lfh) saw_lfh = 1;
        if (!(entry.wFlags & PROCESS_HEAP_ENTRY_BUSY)) continue;
        if (entry.lpData == guard && entry.cbData == 0x100) saw_guard = 1;
        if (entry.lpData == large && entry.cbData == 0x200000) saw_large = 1;
    }
    CHECK(GetLastError() == ERROR_NO_MORE_ITEMS && saw_guard && saw_lfh && saw_large);

    /* Return more full groups than the affinity cache holds. Keep the region live. */
    for (i = 1; i < ARRAYSIZE(small); i++) {
        CHECK(small[i][31] == (unsigned char)i);
        CHECK(HeapFree(heap, 0, small[i]));
    }
    for (i = 0; i < ARRAYSIZE(warm); i++) CHECK(HeapFree(heap, 0, warm[i]));
    CHECK((p = HeapReAlloc(heap, HEAP_ZERO_MEMORY, small[0], 0x500)));
    CHECK(region(p) != lfh && HeapSize(heap, 0, p) == 0x500);
    CHECK(p[0x20] == 0 && p[0x4ff] == 0 && guard[0xff] == 0x55);
    CHECK(HeapFree(heap, 0, p) && HeapFree(heap, 0, guard));
    CHECK(HeapValidate(heap, 0, NULL));
    CHECK(HeapDestroy(heap));
    CHECK(!region(lfh) && !region(large));
    return 0;
}

static int test_delay(void)
{
    HANDLE heap = HeapCreate(0, 0, 0);
    ULONG mode = 2;
    void *blocks[1100], *p;
    unsigned int i;

    CHECK(heap && HeapSetInformation(heap, HeapCompatibilityInformation, &mode, sizeof(mode)));
    for (i = 0; i < ARRAYSIZE(blocks); i++) {
        CHECK((blocks[i] = HeapAlloc(heap, 0, 0x20)));
        memset(blocks[i], 0x55, 0x20);
    }
    CHECK(region(blocks[64]) == region(blocks[0]));
    for (i = 0; i < ARRAYSIZE(blocks); i++) CHECK(HeapFree(heap, 0, blocks[i]));
    CHECK((p = HeapAlloc(heap, 0, 0x20)));
    CHECK(p != blocks[ARRAYSIZE(blocks) - 1]);
    CHECK(HeapValidate(heap, 0, NULL));
    CHECK(HeapDestroy(heap));
    return 0;
}

int main(void)
{
    HANDLE fixed = HeapCreate(0, 0, 0x10000);
    unsigned int i;
    void *p;

    CHECK(fixed);
    for (i = 0; i < 128; i++) {
        CHECK((p = HeapAlloc(fixed, 0, 0x20)));
        CHECK(region(p) == fixed);
    }
    CHECK(!HeapAlloc(fixed, 0, 0x10000));
    CHECK(HeapValidate(fixed, 0, NULL) && HeapDestroy(fixed));
    if (GetEnvironmentVariableA("WINE_HEAP_DELAY_FREE", NULL, 0)) return test_delay();
    return test_isolation();
}
