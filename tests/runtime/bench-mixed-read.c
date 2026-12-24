/* x64/FEX: separate the cost of hot, checked reads from ordinary memory.
 * Build with x86_64-w64-mingw32-clang -O2. Set FINEWINE_MIXED_STATS=1 for
 * a diagnostic run, not for timings (the counters are atomic). */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "bench-mixed-read: %s failed at %d\n", #x, __LINE__); return 1; } } while (0)

typedef unsigned (*reader)(const BYTE *, unsigned);

static __attribute__((noinline)) unsigned scalar(const BYTE *p, unsigned n)
{
    unsigned sum = 0;
    for (unsigned i = 0; i < n; i++) sum += *(const volatile BYTE *)p;
    return sum;
}

static __attribute__((noinline)) unsigned vector(const BYTE *p, unsigned n)
{
    unsigned sum = 0, word;
    for (unsigned i = 0; i < n; i++)
    {
        __asm__ volatile("movdqu (%1), %%xmm0; movd %%xmm0, %0"
                         : "=r"(word) : "r"(p) : "xmm0", "memory");
        sum += word;
    }
    return sum;
}

/* Several loads per site before moving on, with more sites than the
 * original per-thread table can hold. Don't let the compiler fold them. */
static __attribute__((noinline)) unsigned many(const BYTE *p, unsigned n)
{
    unsigned sum = 0;
    for (unsigned i = 0; i < n; i++)
        __asm__ volatile(".rept 16\n\t"
                         "movzbl (%1), %%eax; addl %%eax, %0\n\t"
                         ".endr" : "+&r"(sum) : "r"(p) : "eax", "cc", "memory");
    return sum;
}

static int measure(const char *name, reader read_fn, const BYTE *p, unsigned loads)
{
    const unsigned n = 262144 / loads;
    LARGE_INTEGER frequency, start, end;
    CHECK(read_fn(p, 4096 / loads) == 4096 * 37);
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&start);
    unsigned sum = read_fn(p, n);
    QueryPerformanceCounter(&end);
    CHECK(sum == n * loads * 37);
    printf("%-34s %9.3f ms\n", name, 1000.0 * (end.QuadPart - start.QuadPart) / frequency.QuadPart);
    return 0;
}

/* Distinct guest instructions with the same 0023 index. Each function
 * returns the last byte read. The loop keeps the indirect call out of
 * the measured hot path. Use a separate guest page for each function. */
static int colliding_sites(BYTE *p)
{
    static const BYTE loop[] = {
        0x0f, 0xb6, 0x01,       /* movzx eax, byte ptr [rcx] */
        0xff, 0xca,             /* dec edx */
        0x75, 0xf9,             /* jnz loop */
        0xc3                    /* ret */
    };
    enum { sites = 8, stride = 16384, size = sites * stride };
    reader fn[sites];
    BYTE *mem = VirtualAlloc(NULL, 2 * size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    BYTE *code = (BYTE *)(((ULONG_PTR)mem + size - 1) & ~(ULONG_PTR)(size - 1));
    LARGE_INTEGER freq, start, end;
    DWORD old;
    CHECK(mem);
    for (unsigned i = 0; i < sites; ++i)
    {
        BYTE *base = code + i * stride;
        /* i in bits 14..16 cancels i in bits 0..2 of the old hash. */
        unsigned offset = 0x800 + i;
        CHECK(offset + sizeof(loop) <= stride);
        memcpy(base + offset, loop, sizeof(loop));
        fn[i] = (reader)(base + offset);
    }
    CHECK(VirtualProtect(code, size, PAGE_EXECUTE_READ, &old));
    CHECK(FlushInstructionCache(GetCurrentProcess(), code, size));
    for (unsigned i = 0; i < sites; ++i) CHECK(fn[i](p, 256) == 37);
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&start);
    for (unsigned i = 0; i < sites; ++i) CHECK(fn[i](p, 262144 / sites) == 37);
    QueryPerformanceCounter(&end);
    printf("%-34s %9.3f ms\n", "mixed colliding sites 256K",
           1000.0 * (end.QuadPart - start.QuadPart) / freq.QuadPart);
    /* Cool one slot using ordinary reads. All its neighbours must still
     * return current values, and the cooled slot has to work again too. */
    p[0x4000] = 91;
    CHECK(fn[1](p + 0x4000, 32768) == 91);
    *p = 63;
    for (unsigned i = 0; i < sites; ++i) CHECK(fn[i](p, 1024) == 63);
    CHECK(VirtualFree(mem, 0, MEM_RELEASE));
    return 0;
}

int main(void)
{
    BYTE *p = VirtualAlloc(NULL, 0x10000, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    DWORD old;
    CHECK(p);
    p[3] = p[0x4003] = 37;
    CHECK(VirtualProtect(p + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    CHECK(!measure("ordinary scalar 256K", scalar, p + 0x4003, 1));
    CHECK(!measure("mixed scalar 256K", scalar, p + 3, 1));
    CHECK(!measure("mixed vector 256K", vector, p + 3, 1));
    CHECK(!measure("mixed 16 sites 256K", many, p + 3, 16));
    CHECK(!colliding_sites(p + 3));
    CHECK(VirtualFree(p, 0, MEM_RELEASE));
    return 0;
}
