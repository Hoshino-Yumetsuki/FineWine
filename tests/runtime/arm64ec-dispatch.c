/* Build for x64 with x86_64-w64-mingw32-clang -O2. Run under both the old and
 * new ARM64EC runtimes. The register-indirect reads use the original fault path. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

#if !defined(__x86_64__) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "arm64ec-dispatch: line %d: %s\n", \
    __LINE__, #expr); return 1; } } while (0)

static DWORD indirect(ULONG_PTR address)
{
    DWORD word;
    __asm__ volatile("movl (%1), %0" : "=r"(word) : "r"(address) : "memory");
    return word;
}

/* Each leaf starts at the instruction that must fault. Return only from that
 * instruction's own continuation. The writes target the unused end of the page. */
extern void store_word(void), update_word(void), split_load(void);
extern const BYTE after_store[], after_update[], after_split[];
__asm__(".text\n"
        ".globl store_word, after_store, update_word, after_update, split_load, after_split\n"
        "store_word: movl $0, 0x7ffe0ffc\n"
        "after_store: ret\n"
        "update_word: orl $0, 0x7ffe0ffc\n"
        "after_update: ret\n"
        "split_load: movl 0x7ffe0ffe, %eax\n"
        "after_split: ret\n");

static const struct fault_case {
    void (*call)(void);
    const BYTE *resume;
    ULONG_PTR access, address;
} cases[] = {
    {store_word, after_store, EXCEPTION_WRITE_FAULT, 0x7ffe0ffc},
    {update_word, after_update, EXCEPTION_WRITE_FAULT, 0x7ffe0ffc},
    {split_load, after_split, EXCEPTION_READ_FAULT, 0x7ffe0ffe},
};
static const struct fault_case *volatile armed;
static volatile LONG hits;

static LONG CALLBACK handler(EXCEPTION_POINTERS *ep)
{
    const struct fault_case *test = armed;
    const EXCEPTION_RECORD *r = ep->ExceptionRecord;
    if (!test || hits || r->ExceptionCode != EXCEPTION_ACCESS_VIOLATION ||
        (r->ExceptionFlags & EXCEPTION_NONCONTINUABLE) || r->NumberParameters < 2 ||
        r->ExceptionAddress != (void *)test->call || ep->ContextRecord->Rip != (DWORD64)test->call ||
        r->ExceptionInformation[0] != test->access || r->ExceptionInformation[1] != test->address)
        return EXCEPTION_CONTINUE_SEARCH;
    ++hits;
    ep->ContextRecord->Rip = (DWORD64)test->resume;
    return EXCEPTION_CONTINUE_EXECUTION;
}

int main(void)
{
    typedef LONG (WINAPI *query_fn)(HANDLE, const void *, ULONG, void *, SIZE_T, SIZE_T *);
    query_fn query = (query_fn)(void *)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtQueryVirtualMemory");
    MEMORY_BASIC_INFORMATION info;
    const ULONG shared = 0x465b;
    ULONG_PTR page = 0, guest;
    SIZE_T returned = 0;
    volatile DWORD local = 0x6a5f3210;
    DWORD word, selector;
    BYTE branch;
    LONG status;
    void *handler_cookie;

    /* Exercise the real x64 export, including both arguments on the stack. */
    CHECK(query);
    CHECK(!query(GetCurrentProcess(), &shared, 0, &info, sizeof(info), &returned));
    CHECK(returned == sizeof(info) && info.State == MEM_COMMIT);
    returned = 0;
    status = query(GetCurrentProcess(), NULL, shared, &page, sizeof(page), &returned);
    if (status == (LONG)0xc0000003) puts("arm64ec-dispatch: legacy runtime"); /* invalid info class */
    else
    {
        CHECK(!status && page && returned == sizeof(page));
        CHECK(indirect(page + 0x26c) == indirect(0x7ffe026c));
        CHECK(query(GetCurrentThread(), NULL, shared, &page, sizeof(page), NULL) == (LONG)0xc0000008);
        CHECK(query(GetCurrentProcess(), NULL, shared, &page, sizeof(page) - 1, NULL) == (LONG)0xc000000d);
        CHECK(query(GetCurrentProcess(), NULL, shared, (void *)1, sizeof(page), NULL) == (LONG)0xc0000005);
    }

    __asm__ volatile("leaq 0x7ffe0308, %0" : "=r"(guest));
    CHECK(guest == 0x7ffe0308);
    __asm__ volatile("testb $1, 0x7ffe0308; setnz %0" : "=q"(branch) : : "cc", "memory");
    __asm__ volatile("movzbl 0x7ffe0308, %0" : "=r"(selector) : : "memory");
    CHECK(selector == (BYTE)indirect(guest) && branch == (selector & 1));
    __asm__ volatile("movl 0x7ffe026c, %0" : "=r"(word) : : "memory");
    CHECK(word == indirect(0x7ffe026c));
    __asm__ volatile("movl 0x7ffe0ffc, %0" : "=r"(word) : : "memory");
    CHECK(word == indirect(0x7ffe0ffc));
    /* A displacement in the page is not necessarily an address in the page. */
    __asm__ volatile("movl 0x7ffe026c(%1), %0" : "=r"(word) : "r"((ULONG_PTR)&local - 0x7ffe026c) : "memory");
    CHECK(word == local);

    handler_cookie = AddVectoredExceptionHandler(1, handler);
    CHECK(handler_cookie);
    for (unsigned i = 0; i < ARRAYSIZE(cases); ++i)
    {
        hits = 0;
        armed = &cases[i];
        cases[i].call();
        armed = NULL;
        CHECK(hits == 1);
    }
    CHECK(RemoveVectoredExceptionHandler(handler_cookie));
    puts("arm64ec-dispatch: ok");
    return 0;
}
