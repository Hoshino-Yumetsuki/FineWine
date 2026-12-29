/* MEM_RESET gives the memory back to macOS and touches nothing else (runtime patch 0168).
 *
 * With FINEWINE_ZERO_PAGES=1, which FineWine sets for every prefix by default, a program's memory
 * is a private mapping of a file. madvise() answers success there and frees nothing, so the call's
 * result says nothing: the test script reads this process's footprint at each stop instead.
 *
 * "mem-reset hold" writes 256 MB, prints "dirty" and waits for a line, resets it, prints "reset"
 * and waits again, writes it once more, prints "rewritten" and waits.
 * Without arguments it checks what must not change: the 4K pages just outside the range, the bytes
 * that share a page with a range that starts or ends inside one, the protection of read-only,
 * no-access and guard pages and what read-only ones hold, and memory shared through a section,
 * which must stay shared. Built for ARM64 it also checks that a code buffer turned into MAP_JIT
 * memory (runtime patch 0170) still runs code after a reset.
 *
 * Prints "mem-reset: ok" when every check passed.
 * Build: x86_64-w64-mingw32-clang (or aarch64-) -O1 -o mem-reset.exe mem-reset.c */
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define BIG  (256 * 1024 * 1024)
#define PART (1024 * 1024)
#define PAGE 4096

static int failed;

static void check( int ok, const char *what )
{
    if (ok) return;
    printf( "mem-reset: FAILED, %s\n", what );
    failed = 1;
}

static int all_bytes( const char *p, size_t n, char want )
{
    size_t i;
    for (i = 0; i < n; i++) if (p[i] != want) return 0;
    return 1;
}

static void stop( const char *stage )
{
    char line[16];
    printf( "%s\n", stage );
    fflush( stdout );
    if (!fgets( line, sizeof(line), stdin )) ExitProcess( 3 );
}

static DWORD protection( const char *p )
{
    MEMORY_BASIC_INFORMATION info;
    return VirtualQuery( p, &info, sizeof(info) ) ? info.Protect : 0;
}

static volatile LONG guard_hits;

/* the first touch takes the guard off, so the read that faulted can simply go on */
static LONG CALLBACK count_guard( EXCEPTION_POINTERS *ptrs )
{
    if (ptrs->ExceptionRecord->ExceptionCode != STATUS_GUARD_PAGE_VIOLATION) return EXCEPTION_CONTINUE_SEARCH;
    InterlockedIncrement( &guard_hits );
    return EXCEPTION_CONTINUE_EXECUTION;
}

static int guard_faults( volatile char *p )
{
    void *handler = AddVectoredExceptionHandler( TRUE, count_guard );
    LONG before = guard_hits;
    (void)*p;
    RemoveVectoredExceptionHandler( handler );
    return guard_hits == before + 1;
}

static void hold(void)
{
    char *p = VirtualAlloc( NULL, BIG, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE );

    if (!p) { check( 0, "no memory" ); return; }
    memset( p, 0x5a, BIG );
    stop( "dirty" );
    check( VirtualAlloc( p, BIG, MEM_RESET, PAGE_READWRITE ) == p, "MEM_RESET of 256 MB" );
    stop( "reset" );
    memset( p, 0x33, BIG );
    check( all_bytes( p, BIG, 0x33 ), "writing after MEM_RESET" );
    stop( "rewritten" );
    VirtualFree( p, 0, MEM_RELEASE );
}

static void edges(void)
{
    char *p = VirtualAlloc( NULL, PART, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE );
    size_t first, last;

    if (!p) { check( 0, "no memory" ); return; }
    for (first = 0; first < 8; first++)
        for (last = 1; last < 9; last++)
        {
            char *start = p + first * PAGE, *end = p + PART - last * PAGE;
            memset( p, 0x5a, PART );
            check( VirtualAlloc( start, end - start, MEM_RESET, PAGE_READWRITE ) != NULL, "MEM_RESET of a part" );
            check( all_bytes( p, start - p, 0x5a ), "a page before the range changed" );
            check( all_bytes( end, p + PART - end, 0x5a ), "a page after the range changed" );
        }
    VirtualFree( p, 0, MEM_RELEASE );
}

static void inside_a_page(void)
{
    static const size_t cuts[] = { 1, 100, PAGE - 1, PAGE + 1, 4 * PAGE - 1 };
    char *p = VirtualAlloc( NULL, PART, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE );
    size_t i;

    if (!p) { check( 0, "no memory" ); return; }
    for (i = 0; i < sizeof(cuts) / sizeof(cuts[0]); i++)
    {
        char *start = p + cuts[i], *end = p + PART - cuts[i];
        memset( p, 0x5a, PART );
        check( VirtualAlloc( start, end - start, MEM_RESET, PAGE_READWRITE ) != NULL, "MEM_RESET inside a page" );
        check( all_bytes( p, cuts[i], 0x5a ), "bytes before a range that starts inside a page changed" );
        check( all_bytes( end, cuts[i], 0x5a ), "bytes after a range that ends inside a page changed" );
    }
    VirtualFree( p, 0, MEM_RELEASE );
}

static void protections(void)
{
    char *p = VirtualAlloc( NULL, PART, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE );
    char *ro = p + 0x20000, *none = p + 0x40000, *guard = p + 0x60000, *small = p + 0x81000;
    DWORD old;
    BOOL small_writable;

    if (!p) { check( 0, "no memory" ); return; }
    memset( p, 0x5a, PART );
    VirtualProtect( ro, 0x4000, PAGE_READONLY, &old );
    VirtualProtect( none, 0x4000, PAGE_NOACCESS, &old );
    VirtualProtect( guard, 0x4000, PAGE_READWRITE | PAGE_GUARD, &old );
    VirtualProtect( small, PAGE, PAGE_READONLY, &old );   /* shares a 16K page with writable ones */
    small_writable = !IsBadWritePtr( small, 1 );  /* the runtime may not enforce it to the 4K */
    VirtualAlloc( p, PART, MEM_RESET, PAGE_READWRITE );
    check( protection( ro ) == PAGE_READONLY, "a read-only page lost its protection" );
    check( protection( none ) == PAGE_NOACCESS, "a no-access page lost its protection" );
    check( protection( guard ) == (PAGE_READWRITE | PAGE_GUARD), "a guard page lost its protection" );
    check( protection( small ) == PAGE_READONLY, "a 4K read-only page lost its protection" );
    check( IsBadWritePtr( ro, 1 ), "a read-only page can be written" );
    check( all_bytes( ro, 0x4000, 0x5a ) && all_bytes( small, PAGE, 0x5a ), "a read-only page lost its contents" );
    check( IsBadReadPtr( none, 1 ), "a no-access page can be read" );
    check( guard_faults( guard ), "a guard page did not fault" );
    check( small_writable == !IsBadWritePtr( small, 1 ), "a 4K read-only page became writable" );
    memset( p, 0x33, 0x20000 );
    memset( p + 0x90000, 0x33, PART - 0x90000 );
    check( all_bytes( p, 0x20000, 0x33 ) && all_bytes( p + 0x90000, PART - 0x90000, 0x33 ), "writing around them" );
    VirtualFree( p, 0, MEM_RELEASE );
}

static void shared(void)
{
    HANDLE section = CreateFileMappingA( INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, PART, NULL );
    char *a = section ? MapViewOfFile( section, FILE_MAP_WRITE, 0, 0, 0 ) : NULL;
    char *b = section ? MapViewOfFile( section, FILE_MAP_WRITE, 0, 0, 0 ) : NULL;

    if (!a || !b) { check( 0, "no section" ); return; }
    memset( a, 0x5a, PART );
    VirtualAlloc( a, PART, MEM_RESET, PAGE_READWRITE );
    memset( a, 0x33, PART );
    check( all_bytes( b, PART, 0x33 ), "a section is no longer shared after MEM_RESET" );
    UnmapViewOfFile( a );
    UnmapViewOfFile( b );
    CloseHandle( section );
}

#ifdef __aarch64__
static void code_buffer(void)
{
    typedef LONG (WINAPI *query_t)( HANDLE, const void *, int, void *, SIZE_T, SIZE_T * );
    const int jit = 0x465a;  /* MemoryFineWineJit: 1 converts, 2 and 3 open and close a write scope */
    query_t query = (query_t)GetProcAddress( GetModuleHandleA( "ntdll" ), "NtQueryVirtualMemory" );
    HANDLE self = GetCurrentProcess();
    ULONG op = 0;
    DWORD *code, old;

    if (query( self, NULL, jit, &op, sizeof(op), NULL )) return;  /* no MAP_JIT here */
    code = VirtualAlloc( NULL, 0x10000, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE );
    op = 1;
    if (!code || query( self, code, jit, &op, sizeof(op), NULL )) { check( 0, "no code buffer" ); return; }
    VirtualProtect( code, 0x10000, PAGE_READWRITE, &old );
    VirtualAlloc( code, 0x10000, MEM_RESET, PAGE_READWRITE );
    VirtualProtect( code, 0x10000, PAGE_EXECUTE_READWRITE, &old );
    op = 2;
    query( self, code, jit, &op, sizeof(op), NULL );
    code[0] = 0x52800540;  /* mov w0, #42 */
    code[1] = 0xd65f03c0;  /* ret */
    op = 3;
    query( self, code, jit, &op, sizeof(op), NULL );
    FlushInstructionCache( self, code, 8 );
    check( ((int (*)(void))code)() == 42, "a code buffer does not run after MEM_RESET" );
    VirtualFree( code, 0, MEM_RELEASE );
}
#endif

int main( int argc, char **argv )
{
    if (argc > 1 && !strcmp( argv[1], "hold" )) hold();
    else
    {
        edges();
        inside_a_page();
        protections();
        shared();
#ifdef __aarch64__
        code_buffer();
#endif
    }
    if (!failed) printf( "mem-reset: ok\n" );
    return failed;
}
