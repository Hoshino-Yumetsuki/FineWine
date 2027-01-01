/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Measure Win32 and NT results, not the settings strings. Run in a private test prefix only. */
#define main guest_probe_main
#include "fex-x64-guest.c"
#undef main
#include <winternl.h>
#include <stdlib.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "file-memory:%d: %s failed (error %lu)\n", \
                          __LINE__, #test, GetLastError()); exit(1); } } while (0)

/* The directory is already 8.3. Compare only the leaf with the alias
 * returned by both the exact lookup and directory enumeration. */
#define FIXTURE L"C:\\FWTEST\\"
#define LEAF L"Long ordinary file name for alias check.textfile"

/* A disabled alias must not still resolve through Wine's filename hash.
 * Keep the alias from the unmodified run in a real (not synthetic) 8.3 file. */
static void check_saved_alias(const WCHAR *alias)
{
    WCHAR name[MAX_PATH] = FIXTURE;
    WCHAR *leaf = name + wcslen(name);
    DWORD bytes;
    HANDLE f = CreateFileW(FIXTURE L"ALIAS.TXT", GENERIC_READ | GENERIC_WRITE, 0, NULL,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    CHECK(f != INVALID_HANDLE_VALUE);
    if (GetLastError() != ERROR_ALREADY_EXISTS)
    {
        DWORD size = wcslen(alias) * sizeof(WCHAR);
        CHECK(size && WriteFile(f, alias, size, &bytes, NULL) && bytes == size);
        CHECK(!SetFilePointer(f, 0, NULL, FILE_BEGIN));
    }
    CHECK(ReadFile(f, leaf, 12 * sizeof(WCHAR), &bytes, NULL) && bytes && !(bytes % sizeof(WCHAR)));
    CHECK(CloseHandle(f));
    if (*alias)
        CHECK(!wcscmp(leaf, alias) && GetFileAttributesW(name) != INVALID_FILE_ATTRIBUTES);
    else
        CHECK(GetFileAttributesW(name) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
}

static int alternate_name(void)
{
    WIN32_FIND_DATAW exact, entry;
    WCHAR short_path[MAX_PATH];
    unsigned found = 0;
    HANDLE search = FindFirstFileW(FIXTURE LEAF, &exact);
    CHECK(search != INVALID_HANDLE_VALUE && FindClose(search));
    CHECK(!wcscmp(exact.cFileName, LEAF));
    search = FindFirstFileW(FIXTURE L"*", &entry);
    CHECK(search != INVALID_HANDLE_VALUE);
    do
    {
        if (wcscmp(entry.cFileName, LEAF)) continue;
        CHECK(!wcscmp(entry.cAlternateFileName, exact.cAlternateFileName));
        ++found;
    } while (FindNextFileW(search, &entry));
    CHECK(GetLastError() == ERROR_NO_MORE_FILES && FindClose(search) && found == 1);
    DWORD n = GetShortPathNameW(FIXTURE LEAF, short_path, ARRAYSIZE(short_path));
    CHECK(n && n < ARRAYSIZE(short_path));
    const WCHAR *leaf = wcsrchr(short_path, L'\\');
    CHECK(leaf && !wcscmp(leaf + 1, exact.cAlternateFileName[0] ? exact.cAlternateFileName : LEAF));
    CHECK(!exact.cAlternateFileName[0] || (wcslen(exact.cAlternateFileName) <= 12 && !wcschr(exact.cAlternateFileName, ' ')));
    check_saved_alias(exact.cAlternateFileName);
    return !!exact.cAlternateFileName[0];
}

static void report(const char *role)
{
    SYSTEM_BASIC_INFORMATION basic;
    SYSTEM_PERFORMANCE_INFORMATION perf;
    MEMORYSTATUSEX mem = {.dwLength = sizeof(mem)};
    ULONG size;
    CHECK(!NtQuerySystemInformation(SystemBasicInformation, &basic, sizeof(basic), &size) && size == sizeof(basic));
    CHECK(!NtQuerySystemInformation(SystemPerformanceInformation, &perf, sizeof(perf), &size) &&
          size >= offsetof(SYSTEM_PERFORMANCE_INFORMATION, PeakCommitment));
    CHECK(GlobalMemoryStatusEx(&mem));
    ULONGLONG page = basic.PhysicalPageSize;
    CHECK(page && mem.ullTotalPhys && mem.ullTotalPhys == page * basic.NumberOfPhysicalPages);
    /* Swap and available memory can change between two calls. Check bounds
     * for each sample independently instead of equating different instants. */
    if (mem.ullAvailPhys > mem.ullTotalPhys || mem.dwMemoryLoad > 100)
        fprintf(stderr, "invalid load: total=%llu available=%llu load=%lu%%\n",
                mem.ullTotalPhys, mem.ullAvailPhys, mem.dwMemoryLoad);
    CHECK(mem.ullAvailPhys <= mem.ullTotalPhys && mem.dwMemoryLoad <= 100);
    CHECK(mem.dwMemoryLoad == (mem.ullTotalPhys - mem.ullAvailPhys) * 100 / mem.ullTotalPhys);
    CHECK(!GetEnvironmentVariableW(L"WINE_RAM_REPORTING_BIAS", NULL, 0) && GetLastError() == ERROR_ENVVAR_NOT_FOUND);
    CHECK(!GetEnvironmentVariableW(L"WINE_DISABLE_SFN", NULL, 0) && GetLastError() == ERROR_ENVVAR_NOT_FOUND);
    CHECK(mem.ullAvailPageFile <= mem.ullTotalPageFile && mem.ullTotalPageFile >= mem.ullTotalPhys);
    CHECK(perf.AvailablePages <= basic.NumberOfPhysicalPages && perf.TotalCommittedPages <= perf.TotalCommitLimit);
    printf("result %s %lu %d %llu %lu %lu %llu %lu %lu\n", role, GetCurrentProcessId(), alternate_name(),
           mem.ullTotalPhys, basic.PhysicalPageSize, basic.NumberOfPhysicalPages,
           mem.ullTotalPageFile, perf.AvailablePages, perf.TotalCommitLimit);
    CHECK(!fflush(stdout));
}

int main(int argc, char **argv)
{
    BOOL worker = argc == 2 && !strcmp(argv[1], "--child");
    CHECK(argc == 1 || worker);
    CHECK(!inspect(worker ? L"child" : L"parent", GetCurrentProcess(), 0, NULL));
    report(worker ? "child" : "parent");
    if (!worker)
    {
        STARTUPINFOW si = {.cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES,
                           .hStdInput = GetStdHandle(STD_INPUT_HANDLE), .hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE),
                           .hStdError = GetStdHandle(STD_ERROR_HANDLE)};
        PROCESS_INFORMATION pi;
        WCHAR command[] = L"probe.exe --child";
        DWORD code;
        CHECK(CreateProcessW(FIXTURE L"probe.exe", command, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi));
        CloseHandle(pi.hThread);
        CHECK(WaitForSingleObject(pi.hProcess, 30000) == WAIT_OBJECT_0);
        CHECK(GetExitCodeProcess(pi.hProcess, &code) && !code);
        CloseHandle(pi.hProcess);
    }
    return 0;
}
