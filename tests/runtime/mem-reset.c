/* Build twice: a Windows guest and its macOS parent. The guest waits at each
 * sample so the parent measures Wine's physical footprint, not RSS or an API
 * return code. Run: FINEWINE_ZERO_PAGES=0|1 ./mem-reset /path/to/wine /path/to/mem-reset.exe */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { MiB = 1024 * 1024, size = 64 * MiB, rounds = 2 };

#ifdef _WIN32
#include <windows.h>
#define check(expr) do { if (!(expr)) { fprintf(stderr, "mem-reset:%d: %s (error %lu)\n", \
    __LINE__, #expr, GetLastError()); exit(1); } } while (0)

enum { page = 4096, host = 4 * page };

static void sample(int phase)
{
    putchar(phase);
    fflush(stdout);
    check(getchar() == '\n');
}

static void query(void *p, DWORD state, DWORD prot)
{
    MEMORY_BASIC_INFORMATION info;
    check(VirtualQuery(p, &info, sizeof(info)) == sizeof(info));
    check(info.State == state && info.Protect == prot && info.Type == MEM_PRIVATE);
}

/* Windows does not promise zeros on reset. These checks specifically exercise
 * FineWine's zero-file remap and its decision to skip whole mixed host pages. */
static void mixed_pages(void)
{
    const DWORD modes[] = { PAGE_READONLY, PAGE_NOACCESS, PAGE_READWRITE | PAGE_GUARD,
                            PAGE_EXECUTE_READ, 0 /* decommitted */ };
    BYTE *p = VirtualAlloc(NULL, 5 * host, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    DWORD old;
    check(p != NULL);
    BYTE *special = p + 2 * host + page;
    for (unsigned i = 0; i < sizeof(modes) / sizeof(*modes); i++)
    {
        memset(p, 0x53, 5 * host);
        check(VirtualAlloc(p + page, page, MEM_RESET, PAGE_READWRITE) == p + page);
        check(p[0] == 0x53 && p[page] == 0x53 && p[2 * page] == 0x53);
        if (modes[i]) check(VirtualProtect(special, page, modes[i], &old));
        else check(VirtualFree(special, page, MEM_DECOMMIT));
        check(VirtualAlloc(p + page, 5 * host - 2 * page, MEM_RESET, PAGE_READWRITE) == p + page);
        for (unsigned j = 0; j < 5 * host; j += page)
        {
            if (p + j == special) query(special, modes[i] ? MEM_COMMIT : MEM_RESERVE, modes[i]);
            else query(p + j, MEM_COMMIT, PAGE_READWRITE);
        }
        if (modes[i]) check(VirtualProtect(special, page, PAGE_READWRITE, &old) && old == modes[i]);
        else check(VirtualAlloc(special, page, MEM_COMMIT, PAGE_READWRITE) == special);
        for (unsigned j = 0; j < 5 * host; j++)
        {
            int cleared = j / host == 1 || j / host == 3 ||
                          (!modes[i] && p + j >= special && p + j < special + page);
            check(p[j] == (cleared ? 0 : 0x53));
        }
    }
    check(VirtualFree(p, 0, MEM_RELEASE));
}

static void other_views(void)
{
    void *pages[4];
    ULONG_PTR count = 4;
    DWORD granularity;
    BYTE *p = VirtualAlloc(NULL, host, MEM_RESERVE | MEM_COMMIT | MEM_WRITE_WATCH, PAGE_READWRITE);
    check(p != NULL);
    p[0] = 42;
    check(VirtualAlloc(p, host, MEM_RESET, PAGE_READWRITE) == p);
    check(GetWriteWatch(WRITE_WATCH_FLAG_RESET, p, host, pages, &count, &granularity) == 0);
    check(count && pages[0] == p && p[0] == 42);
    check(VirtualAlloc(p, host, MEM_RESET, PAGE_READWRITE) == p);
    count = 4;
    check(GetWriteWatch(0, p, host, pages, &count, &granularity) == 0 && !count);
    p[0] = 43;
    count = 4;
    check(GetWriteWatch(0, p, host, pages, &count, &granularity) == 0 && count && pages[0] == p);
    check(VirtualFree(p, 0, MEM_RELEASE));

    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, host, NULL);
    check(section != NULL);
    p = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, host);
    volatile BYTE *q = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, host);
    check(p && q);
    check(VirtualAlloc(p, host, MEM_RESET, PAGE_READWRITE) == p);
    p[0] = 73;
    check(q[0] == 73);
    check(UnmapViewOfFile(p) && UnmapViewOfFile((void *)q) && CloseHandle(section));
}

int main(int argc, char **argv)
{
    int zero = argc == 2 && !strcmp(argv[1], "1");
    BYTE *p = VirtualAlloc(NULL, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    check(p != NULL);
    for (int i = 0; i < rounds; i++)
    {
        /* Darwin can leave anonymous pages marked reusable across new writes.
         * Start those fresh, but exercise consecutive resets on the zero file. */
        if (i && !zero)
        {
            check(VirtualFree(p, size, MEM_DECOMMIT));
            check(VirtualAlloc(p, size, MEM_COMMIT, PAGE_READWRITE) == p);
        }
        memset(p, 0x53, size);
        sample('D');
        check(VirtualAlloc(p, size, MEM_RESET, PAGE_READWRITE) == p);
        sample('R');
        if (zero)
        {
            /* Replacing the range with anonymous pages would also drop the
             * charge initially, but the first read would bring it all back. */
            for (unsigned j = 0; j < size; j += host) (void)((volatile BYTE *)p)[j];
            sample('S');
        }
        query(p, MEM_COMMIT, PAGE_READWRITE);
    }
    check(VirtualFree(p, 0, MEM_RELEASE));
    if (zero)
    {
        mixed_pages();
        other_views();
    }
    return 0;
}
#else
#include <libproc.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

static uint64_t sample(pid_t pid, int in, int out, char phase)
{
    char c;
    struct rusage_info_v4 info;
    if (read(in, &c, 1) != 1 || c != phase) {
        fprintf(stderr, "mem-reset: expected phase %c\n", phase);
        exit(1);
    }
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&info) || write(out, "\n", 1) != 1) {
        perror("mem-reset: sample");
        exit(1);
    }
    return info.ri_phys_footprint;
}

int main(int argc, char **argv)
{
    const char *mode = getenv("FINEWINE_ZERO_PAGES");
    int to[2], from[2], status, failed = 0;
    if (argc != 3 || !mode || (strcmp(mode, "0") && strcmp(mode, "1"))) return 2;
    if (pipe(to) || pipe(from)) return 1;
    pid_t pid = fork();
    if (pid < 0) return 1;
    if (!pid) {
        if (dup2(to[0], 0) < 0 || dup2(from[1], 1) < 0) _exit(1);
        close(to[0]); close(to[1]); close(from[0]); close(from[1]);
        execl(argv[1], argv[1], argv[2], mode, (char *)NULL);
        _exit(1);
    }
    close(to[0]); close(from[1]);
    alarm(60);
    for (int i = 0; i < rounds; i++) {
        uint64_t dirty = sample(pid, from[0], to[1], 'D');
        uint64_t reset = sample(pid, from[0], to[1], 'R');
        uint64_t scan = *mode == '1' ? sample(pid, from[0], to[1], 'S') : reset;
        printf("mem-reset: zero=%s %.2f -> %.2f MiB", mode, (double)dirty / MiB, (double)reset / MiB);
        if (*mode == '1') printf(", after scan %.2f MiB", (double)scan / MiB);
        putchar('\n');
        uint64_t peak = reset > scan ? reset : scan;
        if (dirty < peak || dirty - peak < size * 3 / 4) failed = 1;
    }
    close(to[1]); close(from[0]);
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status)) return 1;
    return failed;
}
#endif
