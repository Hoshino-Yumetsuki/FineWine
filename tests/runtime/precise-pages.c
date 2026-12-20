/* A 4K page of a program's image set to PAGE_NOACCESS must fault when read, even when it shares
 * a 16K host page (Apple silicon) with pages that stay accessible; the accessible ones must keep
 * working, for loads and stores. Copy protection that decrypts its image 4K piece by piece on
 * first touch depends on it (Silver Palace). Atomic operations, concurrent writes and accesses
 * across page boundaries must not remove the protection or expose a partial store.
 *
 * Prints "precise-pages: ok" or what went wrong. With FINEWINE_PRECISE_PAGES=0 the no-access
 * read does not fault on a 16K-page Mac; the test then prints "precise-pages: off". */
#include <windows.h>
#include <stdio.h>

static unsigned char area[0x10000 + 0x4000] = { 1 };   /* in the image's .data */
static unsigned char *block;
static volatile LONG faults;
static volatile LONG partial;
static volatile ULONG_PTR wanted;
static volatile ULONG_PTR kind;

static DWORD WINAPI increment(void *arg)
{
    for (int i = 0; i < 256; i++) InterlockedIncrement((LONG *)arg);
    return 0;
}

static LONG CALLBACK handler(EXCEPTION_POINTERS *ptrs)
{
    EXCEPTION_RECORD *rec = ptrs->ExceptionRecord;
    DWORD old;
    unsigned char *addr;

    if (rec->ExceptionCode != EXCEPTION_ACCESS_VIOLATION || rec->NumberParameters < 2 ||
        rec->ExceptionInformation[0] != kind || rec->ExceptionInformation[1] != wanted)
        return EXCEPTION_CONTINUE_SEARCH;
    addr = (unsigned char *)wanted;
    if (kind == EXCEPTION_WRITE_FAULT && *(volatile BYTE *)(addr - 1) != 0x10) partial++;
    faults++;
    if (!VirtualProtect(addr, 1, PAGE_READWRITE, &old)) return EXCEPTION_CONTINUE_SEARCH;
    return EXCEPTION_CONTINUE_EXECUTION;
}

int main(void)
{
    volatile unsigned char *v;
    unsigned int i, sum = 0;
    DWORD old;
    LONG value;
    HANDLE threads[8];
    typedef struct { ULONG64 value; } __attribute__((packed)) unaligned;

    block = (unsigned char *)(((ULONG_PTR)area + 0x3fff) & ~(ULONG_PTR)0x3fff);
    v = block;
    for (i = 0; i < 0x4000; i++) block[i] = (unsigned char)(i >> 12) + 0x10;   /* 0x10..0x13 per piece */

    AddVectoredExceptionHandler(1, handler);
    if (!VirtualProtect(block + 0x1000, 0x1000, PAGE_NOACCESS, &old))
    {
        printf("precise-pages: VirtualProtect failed %lu\n", GetLastError());
        return 1;
    }

    /* the accessible pieces keep working while their host page is locked */
    if (v[0] != 0x10 || v[0x2fff] != 0x12 || v[0x3000] != 0x13)
    {
        printf("precise-pages: accessible pieces read %#x %#x %#x\n", v[0], v[0x2fff], v[0x3000]);
        return 1;
    }
    v[0x10] = 0x55; v[0x2010] = 0x66;
    *(volatile ULONG64 *)(block + 0x3ff8) = 0x1122334455667788ull;
    if (v[0x10] != 0x55 || v[0x2010] != 0x66 || *(volatile ULONG64 *)(block + 0x3ff8) != 0x1122334455667788ull)
    {
        printf("precise-pages: stores to accessible pieces were lost\n");
        return 1;
    }
    if (faults)
    {
        printf("precise-pages: %ld faults from accessible pieces\n", faults);
        return 1;
    }

    /* the no-access piece faults once, then reads what it holds */
    wanted = (ULONG_PTR)(block + 0x1800);
    sum = v[0x1800];
    if (!faults)
    {
        printf(sum == 0x11 ? "precise-pages: off\n" : "precise-pages: read %#x without a fault\n", sum);
        return sum == 0x11 ? 0 : 1;
    }
    if (faults != 1 || sum != 0x11)
    {
        printf("precise-pages: %ld faults, read %#x\n", faults, sum);
        return 1;
    }

    if (!VirtualProtect(block + 0x1000, 0x1000, PAGE_NOACCESS, &old)) return 1;
    value = InterlockedIncrement((LONG *)(block + 0x2100));
    if (value != 0x12121213)
    {
        printf("precise-pages: atomic increment gave %#lx\n", value);
        return 1;
    }
    for (i = 0; i < 8; i++)
        if (!(threads[i] = CreateThread(NULL, 0, increment, block + 0x2100, 0, NULL))) return 1;
    if (WaitForMultipleObjects(8, threads, TRUE, 10000) != WAIT_OBJECT_0) return 1;
    for (i = 0; i < 8; i++) CloseHandle(threads[i]);
    value = InterlockedCompareExchange((LONG *)(block + 0x2100), 42, 0x12121213 + 8 * 256);
    if (value != 0x12121213 + 8 * 256 || *(volatile LONG *)(block + 0x2100) != 42 ||
        v[0x1800] != 0x11 || faults != 2)
    {
        printf("precise-pages: after atomics %#lx, faults %ld\n", value, faults);
        return 1;
    }

    /* A store straddling the protected piece must fault before changing either half. */
    if (!VirtualProtect(block + 0x1000, 0x1000, PAGE_NOACCESS, &old)) return 1;
    wanted = (ULONG_PTR)(block + 0x1000);
    kind = EXCEPTION_WRITE_FAULT;
    ((volatile unaligned *)(block + 0xffc))->value = 0x9876543210abcdefull;
    if (faults != 3 || partial || ((volatile unaligned *)(block + 0xffc))->value != 0x9876543210abcdefull)
    {
        printf("precise-pages: split write: %ld faults, %ld partial\n", faults, partial);
        return 1;
    }
    /* Cross a 16K boundary while both host pages contain a protected 4K piece. */
    if (!VirtualProtect(block + 0x1000, 0x1000, PAGE_NOACCESS, &old) ||
        !VirtualProtect(block + 0x5000, 0x1000, PAGE_NOACCESS, &old)) return 1;
    ((volatile unaligned *)(block + 0x3ffc))->value = 0xdeadbeef12345678ull;
    if (*(volatile DWORD *)(block + 0x3ffc) != 0x12345678 || *(volatile DWORD *)(block + 0x4000) != 0xdeadbeef ||
        ((volatile unaligned *)(block + 0x3ffc))->value != 0xdeadbeef12345678ull) return 1;
    /* Revoke a previously cached write permission. */
    v[0x2fff] = 0x10;
    v[0x3000] = 0x55;
    if (!VirtualProtect(block + 0x3000, 0x1000, PAGE_READONLY, &old)) return 1;
    wanted = (ULONG_PTR)(block + 0x3000);
    v[0x3000] = 0x66;
    if (faults != 4 || v[0x3000] != 0x66) return 1;
    wanted = (ULONG_PTR)(block + 0x1800);
    kind = EXCEPTION_READ_FAULT;
    if (v[0x1800] != 0x11 || faults != 5) return 1;
    wanted = (ULONG_PTR)(block + 0x5000);
    if (v[0x5000] != 0 || faults != 6) return 1;
    printf("precise-pages: ok\n");
    return 0;
}
