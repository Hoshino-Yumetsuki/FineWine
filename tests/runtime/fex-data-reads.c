/* File reads and remapped views can replace translated x86 or x64 code.
 * Both the reader and a parked thread must see it without an explicit flush. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

#if (!defined(__i386__) && !defined(__x86_64__)) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for x86 or x64
#endif

#define PAGE_BYTES 4096
#define SPAN 0x4000 /* Keep separate protections on separate 16K host pages. */
#define VIEW_BYTES 0x10000 /* Windows file mapping offset granularity. */
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "fex-data-reads: line %d: %s (error %lu)\n", \
    __LINE__, #expr, GetLastError()); return 1; } } while (0)

typedef unsigned (*function)(void);
static function volatile fn;
static HANDLE go, done, thread;
static volatile unsigned result;

static DWORD WINAPI worker(void *arg)
{
    (void)arg;
    for (;;)
    {
        CHECK(WaitForSingleObject(go, INFINITE) == WAIT_OBJECT_0);
        if (!fn) return 0;
        result = fn();
        CHECK(SetEvent(done));
    }
}

static int run(unsigned expected)
{
    HANDLE waits[] = {done, thread};
    CHECK(SetEvent(go));
    CHECK(WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, INFINITE) == WAIT_OBJECT_0);
    CHECK(result == expected);
    CHECK(fn() == expected);
    return 0;
}

/* Returning a distinct value from the fault handler's continuation keeps the
 * page non-executable while the other thread tries the same address. */
static unsigned denied(void)
{
    return ~0u;
}

static LONG CALLBACK execute_fault(EXCEPTION_POINTERS *ep)
{
    const EXCEPTION_RECORD *r = ep->ExceptionRecord;
    if (r->ExceptionCode != EXCEPTION_ACCESS_VIOLATION || r->NumberParameters < 2 ||
        r->ExceptionInformation[0] != EXCEPTION_EXECUTE_FAULT ||
        r->ExceptionInformation[1] != (ULONG_PTR)fn || r->ExceptionAddress != (void *)fn)
        return EXCEPTION_CONTINUE_SEARCH;
#ifdef _WIN64
    ep->ContextRecord->Rip = (ULONG_PTR)denied;
#else
    ep->ContextRecord->Eip = (ULONG_PTR)denied;
#endif
    return EXCEPTION_CONTINUE_EXECUTION;
}

static int check_not_executable(void)
{
    void *handler = AddVectoredExceptionHandler(1, execute_fault);
    CHECK(handler);
    CHECK(!run(~0u));
    CHECK(RemoveVectoredExceptionHandler(handler));
    return 0;
}

static void emit(BYTE *p, unsigned value)
{
    p[0] = 0xb8; /* mov eax, immediate; ret */
    memcpy(p + 1, &value, sizeof(value));
    p[5] = 0xc3;
}

static int load(HANDLE file, BYTE *dst, BYTE *code, unsigned value)
{
    BYTE page[PAGE_BYTES];
    DWORD n;
    memset(page, value, sizeof(page));
    emit(page + (code - dst), value);
    CHECK(SetFilePointer(file, 0, NULL, FILE_BEGIN) == 0);
    CHECK(WriteFile(file, page, sizeof(page), &n, NULL) && n == sizeof(page));
    CHECK(SetFilePointer(file, 0, NULL, FILE_BEGIN) == 0);
    CHECK(ReadFile(file, dst, sizeof(page), &n, NULL) && n == sizeof(page));
    CHECK(!memcmp(dst, page, sizeof(page)));
    return 0;
}

static const BYTE *data;

static unsigned read_view(void)
{
    return data[VIEW_BYTES - 1];
}

static int mapped_reuse(HANDLE file)
{
    const DWORD rx = FILE_MAP_READ | FILE_MAP_EXECUTE;
    HANDLE text, mapping;
    BYTE *p, *base;
    DWORD n;

    CHECK(SetFilePointer(file, VIEW_BYTES - 1, NULL, FILE_BEGIN) == VIEW_BYTES - 1);
    CHECK(WriteFile(file, "D", 1, &n, NULL) && n == 1);
    mapping = CreateFileMappingW(file, NULL, PAGE_READONLY, 0, 0, NULL);
    CHECK(mapping);

    /* Prepare both functions before either runs. Never write to the tested address. */
    text = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_EXECUTE_READWRITE, 0, 2 * VIEW_BYTES, NULL);
    CHECK(text);
    p = MapViewOfFile(text, FILE_MAP_WRITE, 0, 0, 0);
    CHECK(p);
    emit(p, 6);
    emit(p + VIEW_BYTES, 7);
    base = MapViewOfFile(text, rx, 0, 0, VIEW_BYTES);
    CHECK(base);
    CHECK(UnmapViewOfFile(p));
    fn = (function)base;
    CHECK(!run(6));
    CHECK(UnmapViewOfFile(base));

    data = MapViewOfFileEx(mapping, FILE_MAP_READ, 0, 0, VIEW_BYTES, base);
    CHECK(data == base);
    CHECK(!check_not_executable());
    fn = read_view;
    CHECK(!run('D'));
    CHECK(UnmapViewOfFile(data));

    CHECK(MapViewOfFileEx(text, rx, 0, VIEW_BYTES, VIEW_BYTES, base) == base);
    fn = (function)base;
    CHECK(!run(7));
    CHECK(UnmapViewOfFile(base));
    CHECK(CloseHandle(text));
    CHECK(CloseHandle(mapping));
    return 0;
}

int main(void)
{
    WCHAR dir[MAX_PATH], path[MAX_PATH];
    DWORD len = GetTempPathW(ARRAYSIZE(dir), dir), old, n, status;
    BYTE *base, *code, saved[6];
    HANDLE file;
    CHECK(len && len <= MAX_PATH - 14);
    CHECK(GetTempFileNameW(dir, L"fwr", GetCurrentProcessId() | 1, path));
    file = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_FLAG_DELETE_ON_CLOSE, NULL);
    CHECK(file != INVALID_HANDLE_VALUE);
    base = VirtualAlloc(NULL, 2 * SPAN, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    CHECK(base);
    code = base + SPAN;
    fn = (function)code;
    go = CreateEventW(NULL, FALSE, FALSE, NULL);
    done = CreateEventW(NULL, FALSE, FALSE, NULL);
    CHECK(go && done);
    thread = CreateThread(NULL, 0, worker, NULL, 0, NULL);
    CHECK(thread);

    /* Reuse a data buffer, then cache its code on both threads. */
    CHECK(!load(file, code, code, 1));
    CHECK(!load(file, code, code, 2));
    CHECK(VirtualProtect(code, SPAN, PAGE_EXECUTE_READWRITE, &old));
    CHECK(!run(2));
    CHECK(!load(file, code, code, 3));
    CHECK(!run(3));
    /* The read starts on a data page, but ends on the cached code page. */
    CHECK(!load(file, code - PAGE_BYTES / 2, code, 4));
    CHECK(!run(4));

    /* A denied read must not overwrite the function with the file's prefix. */
    memcpy(saved, code, sizeof(saved));
    CHECK(VirtualProtect(code, SPAN, PAGE_NOACCESS, &old));
    CHECK(SetFilePointer(file, 0, NULL, FILE_BEGIN) == 0);
    CHECK(!ReadFile(file, code, PAGE_BYTES, &n, NULL) && !n);
    CHECK(VirtualProtect(code, SPAN, PAGE_EXECUTE_READ, &old));
    CHECK(!memcmp(saved, code, sizeof(saved)));
    CHECK(!run(4));

    /* Keep the address reserved while replacing the backing pages with data. */
    CHECK(VirtualFree(code, SPAN, MEM_DECOMMIT));
    CHECK(!check_not_executable());
    CHECK(VirtualAlloc(code, SPAN, MEM_COMMIT, PAGE_READWRITE) == code);
    CHECK(!load(file, code, code, 5));
    CHECK(VirtualProtect(code, SPAN, PAGE_EXECUTE_READ, &old));
    CHECK(!run(5));

    /* The first span has no translated code, but a decoder can remember
     * permission for both spans from the call in the second one. */
    CHECK(VirtualProtect(base, 2 * SPAN, PAGE_EXECUTE_READ, &old));
    CHECK(!run(5));
    CHECK(VirtualFree(base, SPAN, MEM_DECOMMIT));
    CHECK(VirtualAlloc(base, SPAN, MEM_COMMIT, PAGE_READWRITE) == base);
    emit(base, 8);
    fn = (function)base;
    CHECK(!check_not_executable());
    CHECK(!mapped_reuse(file));

    fn = NULL;
    CHECK(SetEvent(go));
    CHECK(WaitForSingleObject(thread, INFINITE) == WAIT_OBJECT_0);
    CHECK(GetExitCodeThread(thread, &status) && !status);
    CloseHandle(thread);
    CloseHandle(done);
    CloseHandle(go);
    CHECK(VirtualFree(base, 0, MEM_RELEASE));
    CHECK(CloseHandle(file));
    puts("fex-data-reads: ok");
    return 0;
}
