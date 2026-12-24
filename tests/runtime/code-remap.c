/* x64 code can live in private memory or a mapped data section, with no PE header.
 * Reuse the same address without flushing, and check that ordinary protection faults
 * still reach the program. Nothing in this test depends on a game or its loader. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

#define SIZE 0x10000
#define REPLACEMENT_SIZE (145u * 1024 * 1024)
#define CHECK(expr) do { if (!(expr)) { printf("code-remap: line %d: %s (error %lu)\n", \
    __LINE__, #expr, GetLastError()); return 1; } } while (0)

typedef unsigned (*function)(void);
typedef void *(WINAPI *alloc2_fn)(HANDLE, void *, SIZE_T, ULONG, ULONG, MEM_EXTENDED_PARAMETER *, ULONG);
static BYTE *base;
static volatile LONG faults;
static volatile ULONG_PTR expected, address;

static LONG CALLBACK handler(EXCEPTION_POINTERS *ep)
{
    EXCEPTION_RECORD *r = ep->ExceptionRecord;
    DWORD old;
    if (r->ExceptionCode != EXCEPTION_ACCESS_VIOLATION || r->NumberParameters < 2 ||
        r->ExceptionInformation[0] != expected || r->ExceptionInformation[1] != address || faults++)
        return EXCEPTION_CONTINUE_SEARCH;
    if (!VirtualProtect((void *)address, 0x1000, PAGE_EXECUTE_READWRITE, &old))
        return EXCEPTION_CONTINUE_SEARCH;
    return EXCEPTION_CONTINUE_EXECUTION;
}

static unsigned run(BYTE *code, unsigned value)
{
    function volatile fn = (function)code;
    code[0] = 0xb8; /* mov eax, immediate; ret */
    memcpy(code + 1, &value, sizeof(value));
    code[5] = 0xc3;
    return fn();
}

/* Keep flags, an XMM register and the argument live across the checks. Exercise
 * both a page locked after translation and code first seen with a locked neighbour. */
static int mixed_code(void)
{
    static const BYTE code[] = {
        0x66, 0x0f, 0x6e, 0xc1,   /* movd xmm0,ecx */
        0x83, 0xf9, 0x2a,         /* cmp ecx,42 */
        0x66, 0x0f, 0x7e, 0xc0,   /* movd eax,xmm0 */
        0x83, 0xd0, 0x01,         /* adc eax,1 */
        0xc3
    };
    const SIZE_T distance = 4 * 1024 * 1024;
    BYTE *mem = VirtualAlloc(NULL, distance + SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    DWORD old;
    CHECK(mem);
    for (unsigned i = 0; i < 2; i++)
    {
        BYTE *p = mem + i * distance;
        unsigned (*volatile fn)(unsigned) = (void *)p;
        memcpy(p, code, sizeof(code));
        if (!i) CHECK(fn(41) == 43);
        CHECK(VirtualProtect(p + 0x1000, 0x1000, PAGE_NOACCESS, &old));
        CHECK(fn(41) == 43 && fn(43) == 44);
    }
    for (unsigned i = 0; i < 32; i++)
    {
        BYTE *p = mem + (i & 1) * distance;
        unsigned (*volatile fn)(unsigned) = (void *)p;
        p[13] = i;
        CHECK(fn(41) == 42 + i && fn(43) == 43 + i);
        CHECK(fn(42) == 42 + i);
    }
    CHECK(VirtualProtect(mem, 0x1000, PAGE_NOACCESS, &old));
    expected = EXCEPTION_EXECUTE_FAULT;
    address = (ULONG_PTR)mem;
    faults = 0;
    unsigned (*volatile fn)(unsigned) = (void *)mem;
    CHECK(fn(41) == 72 && faults == 1);
    CHECK(VirtualProtect(mem + 0x1000, 0x1000, PAGE_READWRITE, &old));
    mem[13] = 9;
    CHECK(fn(41) == 51);
    CHECK(VirtualFree(mem, 0, MEM_RELEASE));
    return 0;
}

/* One translated load sees both ordinary and mixed pages. Keep live flags,
 * a vector and a scaled index across it; test zero extension separately. */
static __attribute__((noinline)) ULONG64 indexed_read(const BYTE *p, ULONG64 index)
{
    ULONG64 result;
    __asm__ volatile("movq %2, %%xmm0\n\t"
                     "stc\n\t"
                     "movq (%1,%2,4), %0\n\t"
                     "movq %%xmm0, %%r10\n\t"
                     "adcq %%r10, %0"
                     : "=&r"(result) : "r"(p), "r"(index) : "cc", "memory", "xmm0", "r10");
    return result;
}

static __attribute__((noinline)) void vector_read(const BYTE *src, BYTE *dst)
{
    __asm__ volatile("movdqu (%0), %%xmm1\n\t"
                     "movdqu %%xmm1, (%1)"
                     : : "r"(src), "r"(dst) : "memory", "xmm1");
}

/* The first few reads run in the signal handler. A handoff inside this
 * loop must not replay a load, an increment, or a conditional branch. */
static __attribute__((noinline)) ULONG64 sum_reads(const BYTE *src)
{
    ULONG64 sum = 0;
    unsigned count = 256;
    __asm__ volatile("1: movzbq (%2), %%rax\n\t"
                     "addq %%rax, %0\n\t"
                     "decl %1\n\t"
                     "jnz 1b"
                     : "+&r"(sum), "+&r"(count) : "r"(src) : "rax", "cc", "memory");
    return sum;
}

/* Exercise Wine's private checked read directly. A failed copy-out must
 * leave neither a pinned mapping nor a stale exception jump buffer. */
static int checked_reads(void)
{
    typedef LONG (WINAPI *query_fn)(HANDLE, const void *, ULONG, void *, SIZE_T, SIZE_T *);
    query_fn query = (query_fn)GetProcAddress(GetModuleHandleA("ntdll.dll"), "NtQueryVirtualMemory");
    const ULONG mixed = 0x4659;
    HANDLE process = GetCurrentProcess();
    BYTE *p = VirtualAlloc(NULL, SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    BYTE result[18], pattern[16];
    DWORD old;

    CHECK(p && query);
    for (unsigned i = 0; i < sizeof(pattern); i++) pattern[i] = 17 + i * 13;
    memcpy(p + 3, pattern, sizeof(pattern));
    CHECK(VirtualProtect(p + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    CHECK(VirtualProtect(p + 0x4000, 0x4000, PAGE_NOACCESS, &old));
    CHECK(*(volatile BYTE *)(p + 3) == pattern[0]); /* populate the alias */
    for (SIZE_T len = 1; len <= sizeof(pattern); len *= 2)
    {
        memset(result, 0xcc, sizeof(result));
        CHECK(query(process, p + 3, mixed, p + 0x4000, len, NULL) == (LONG)0xc0000005);
        CHECK(!query(process, p + 3, mixed, result + 1, len, NULL));
        CHECK(result[0] == 0xcc && result[len + 1] == 0xcc);
        CHECK(!memcmp(result + 1, pattern, len));
    }
    CHECK(query(process, p + 3, mixed, result, 3, NULL) == (LONG)0xc000000d);
    CHECK(query(process, p + 0xfff, mixed, result, 2, NULL) == (LONG)0xc000000d);
    CHECK(query(process, p + 0x1000, mixed, result, 1, NULL) == (LONG)0xc0000225);
    CHECK(VirtualProtect(p, 0x1000, PAGE_NOACCESS, &old));
    CHECK(*(volatile BYTE *)(p + 0x2000) == 0); /* cache the new permission mask */
    CHECK(query(process, p + 3, mixed, result, 1, NULL) == (LONG)0xc0000225);
    CHECK(VirtualFree(p, 0, MEM_RELEASE));
    return 0;
}

static volatile LONG progress, stop_reading;

static DWORD WINAPI read_loop(void *arg)
{
    volatile BYTE *src = arg;
    while (!stop_reading)
    {
        if (*src != 37) return 1;
        InterlockedIncrement(&progress);
    }
    return 0;
}

/* Suspend a reader with a hot load, then force the next read to renew its
 * alias. Neither a stale permission nor a lost suspend may stall the loop. */
static int suspend_reader(void)
{
    BYTE *mem = VirtualAlloc(NULL, SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    DWORD old, status;
    HANDLE thread;
    CHECK(mem);
    *mem = 37;
    CHECK(VirtualProtect(mem + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    thread = CreateThread(NULL, 0, read_loop, mem, 0, NULL);
    CHECK(thread);
    LONG before = 0;
    for (int i = 0; i < 16; i++)
    {
        CONTEXT ctx = {0};
        ctx.ContextFlags = CONTEXT_FULL;
        for (int wait = 0; progress - before < 32; wait++)
        {
            CHECK(wait < 1000 && WaitForSingleObject(thread, 1) == WAIT_TIMEOUT);
        }
        CHECK(SuspendThread(thread) == 0);
        CHECK(GetThreadContext(thread, &ctx));
        before = progress;
        CHECK(VirtualProtect(mem + 0x2000, 0x1000, i & 1 ? PAGE_READWRITE : PAGE_READONLY, &old));
        CHECK(before == progress);
        CHECK(ResumeThread(thread) == 1);
    }
    stop_reading = 1;
    CHECK(WaitForSingleObject(thread, 5000) == WAIT_OBJECT_0);
    CHECK(GetExitCodeThread(thread, &status) && !status);
    CloseHandle(thread);
    CHECK(VirtualFree(mem, 0, MEM_RELEASE));
    return 0;
}

static int mixed_vectors(void)
{
    BYTE *mem = VirtualAlloc(NULL, SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    BYTE pattern[16], result[16];
    DWORD old;
    CHECK(mem);
    for (unsigned i = 0; i < sizeof(pattern); i++) pattern[i] = 7 + 13 * i;
    memcpy(mem + 3, pattern, sizeof(pattern));
    memcpy(mem + 0xff9, pattern, sizeof(pattern));
    CHECK(VirtualProtect(mem + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    CHECK(sum_reads(mem + 3) == 256 * pattern[0]);
    mem[0x4003] = 19;
    for (unsigned i = 0; i < 80; i++) CHECK(sum_reads(mem + 0x4003) == 256 * 19);
    CHECK(sum_reads(mem + 3) == 256 * pattern[0]);
    mem[0x4003] = 0;
    for (unsigned i = 0; i < 64; i++)
    {
        BYTE *src = mem + (i & 1 ? 0x4003 : 3);
        vector_read(src, result);
        CHECK(!memcmp(result, i & 1 ? (BYTE[16]){0} : pattern, sizeof(result)));
    }
    expected = EXCEPTION_READ_FAULT;
    address = (ULONG_PTR)(mem + 0x1000);
    faults = 0;
    vector_read(mem + 0xff9, result);
    CHECK(faults == 1 && !memcmp(result, pattern, sizeof(result)));
    CHECK(VirtualProtect(mem + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    CHECK(VirtualProtect(mem, 0x1000, PAGE_NOACCESS, &old));
    vector_read(mem + 0x2003, result);
    CHECK(!memcmp(result, (BYTE[16]){0}, sizeof(result)));
    address = (ULONG_PTR)(mem + 3);
    faults = 0;
    vector_read(mem + 3, result);
    CHECK(faults == 1 && !memcmp(result, pattern, sizeof(result)));
    CHECK(VirtualFree(mem, 0, MEM_RELEASE));
    return 0;
}

static int mixed_reads(void)
{
    const ULONG64 pattern = 0x8877665544332211ull;
    BYTE *mem = VirtualAlloc(NULL, SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE);
    DWORD old;
    CHECK(mem);
    memcpy(mem + 5, &pattern, sizeof(pattern));
    memcpy(mem + 0xffc, &pattern, sizeof(pattern));
    CHECK(VirtualProtect(mem + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    for (int i = 0; i < 32; i++)
    {
        ULONG64 a, b, c;
        CHECK(indexed_read(mem + (i & 1 ? 0x4001 : 1), 1) == (i & 1 ? 2 : pattern + 2));
        __asm__ volatile("movzbq 4(%3), %0\n\t"
                         "movzwq 3(%3), %1\n\t"
                         "movl -7(%3), %k2"
                         : "=&r"(a), "=&r"(b), "=r"(c) : "r"(mem + 8) : "memory");
        CHECK(a == 0x88 && b == 0x8877 && c == 0);
    }
    expected = EXCEPTION_READ_FAULT;
    address = (ULONG_PTR)(mem + 0x1000);
    faults = 0;
    CHECK(indexed_read(mem + 0xff8, 1) == pattern + 2 && faults == 1);
    CHECK(VirtualProtect(mem + 0x1000, 0x1000, PAGE_NOACCESS, &old));
    CHECK(indexed_read(mem + 1, 1) == pattern + 2);
    CHECK(VirtualProtect(mem, 0x1000, PAGE_NOACCESS, &old));
    CHECK(indexed_read(mem + 0x2001, 1) == 2);
    address = (ULONG_PTR)(mem + 5);
    faults = 0;
    CHECK(indexed_read(mem + 1, 1) == pattern + 2 && faults == 1);
    CHECK(VirtualFree(mem, 0, MEM_RELEASE));
    return 0;
}

int main(int argc, char **argv)
{
    /* Keep direct queries out of the JIT promotion counters. */
    if (argc == 2 && !strcmp(argv[1], "--checked-reads"))
    {
        CHECK(!checked_reads());
        puts("checked-reads: ok");
        return 0;
    }
    HANDLE process = GetCurrentProcess();
    alloc2_fn alloc2 = (alloc2_fn)GetProcAddress(GetModuleHandleA("kernelbase.dll"), "VirtualAlloc2");
    MEMORY_BASIC_INFORMATION info;
    DWORD old;
    function volatile fn;
    CHECK(alloc2);
    CHECK(AddVectoredExceptionHandler(1, handler));
    CHECK(!mixed_code());
    CHECK(!mixed_reads());
    CHECK(!mixed_vectors());
    CHECK(!suspend_reader());
    /* Touch only a few pages of the large replacement. A truncated range or stale
     * translation at either end must fail even if the entry point still works. */
    base = alloc2(process, NULL, REPLACEMENT_SIZE, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER, PAGE_NOACCESS, NULL, 0);
    CHECK(base);
    for (unsigned i = 1; i <= 3; i++)
    {
        CHECK(alloc2(process, base, REPLACEMENT_SIZE, MEM_RESERVE | MEM_COMMIT | MEM_REPLACE_PLACEHOLDER,
                     PAGE_EXECUTE_READWRITE, NULL, 0) == base);
        CHECK(run(base, i) == i);
        CHECK(run(base + REPLACEMENT_SIZE / 2, i + 100) == i + 100);
        CHECK(run(base + REPLACEMENT_SIZE - 0x1000, i + 200) == i + 200);
        /* Cache a page well beyond the first 16 MiB before releasing the whole view. */
        CHECK(VirtualProtect(base + REPLACEMENT_SIZE - 0x2000, 0x1000, PAGE_NOACCESS, &old));
        volatile BYTE *tail = base + REPLACEMENT_SIZE - 1;
        CHECK(*tail == 0);
        *tail = i;
        CHECK(*tail == i);
        CHECK(VirtualQuery(base, &info, sizeof(info)) && info.Protect == PAGE_EXECUTE_READWRITE);
        CHECK(VirtualProtect(base + 0x1000, 0x1000, PAGE_NOACCESS, &old));
        CHECK(run(base, i + 10) == i + 10);
        address = (ULONG_PTR)base + 0x1000;
        expected = EXCEPTION_READ_FAULT;
        faults = 0;
        CHECK(*(volatile BYTE *)address == 0 && faults == 1);
        CHECK(VirtualFree(base, REPLACEMENT_SIZE, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER));
    }
    CHECK(VirtualFree(base, 0, MEM_RELEASE));

    for (unsigned i = 1; i <= 3; i++)
    {
        HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_EXECUTE_READWRITE, 0, SIZE, NULL);
        CHECK(section);
        CHECK(MapViewOfFileEx(section, FILE_MAP_WRITE | FILE_MAP_EXECUTE, 0, 0, SIZE, base) == base);
        CHECK(run(base, 20 + i) == 20 + i);
        CHECK(UnmapViewOfFile(base));
        CloseHandle(section);
    }

    CHECK(VirtualAlloc(base, SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE) == base);
    CHECK(run(base, 42) == 42);
    fn = (function)base;
    CHECK(VirtualProtect(base, SIZE, PAGE_EXECUTE_READ, &old));
    CHECK(fn() == 42);
    expected = EXCEPTION_WRITE_FAULT;
    address = (ULONG_PTR)base + 1;
    faults = 0;
    *(volatile BYTE *)address = 43;
    CHECK(faults == 1 && fn() == 43);
    expected = EXCEPTION_EXECUTE_FAULT;
    address = (ULONG_PTR)base;
    CHECK(VirtualProtect(base, SIZE, PAGE_READWRITE, &old));
    faults = 0;
    CHECK(fn() == 43 && faults == 1);
    CHECK(VirtualProtect(base, SIZE, PAGE_NOACCESS, &old));
    faults = 0;
    CHECK(fn() == 43 && faults == 1);
    CHECK(VirtualFree(base, 0, MEM_RELEASE));
    puts("code-remap: ok");
    return 0;
}
