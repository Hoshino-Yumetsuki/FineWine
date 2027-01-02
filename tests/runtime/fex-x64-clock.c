/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Headless parent and unmodified CreateProcess environment. Reuse the live AMD64 image checks. */
#define main guest_probe_main
#include "fex-x64-guest.c"
#undef main
#include <realtimeapiset.h>
#include <stdlib.h>
#include <time.h>

NTSYSAPI LONG NTAPI NtQuerySystemTime(LARGE_INTEGER *);
NTSYSAPI LONG NTAPI NtQueryPerformanceCounter(LARGE_INTEGER *, LARGE_INTEGER *);
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "clock:%d: %s failed (error %lu)\n", \
                          __LINE__, #test, GetLastError()); exit(1); } } while (0)

static int present(const WCHAR *name)
{
    SetLastError(ERROR_SUCCESS);
    /* Empty is not absent. Never print the contents of environment variables. */
    return GetEnvironmentVariableW(name, NULL, 0) || GetLastError() != ERROR_ENVVAR_NOT_FOUND;
}

static LONG offset(DWORD id, LONG bias, LONG standard, LONG daylight)
{
    CHECK(id != TIME_ZONE_ID_INVALID);
    return -bias - (id == TIME_ZONE_ID_DAYLIGHT ? daylight : id == TIME_ZONE_ID_STANDARD ? standard : 0);
}

static void environment(const char *role)
{
    TIME_ZONE_INFORMATION t;
    DYNAMIC_TIME_ZONE_INFORMATION d;
    DWORD id = GetTimeZoneInformation(&t), dynamic = GetDynamicTimeZoneInformation(&d);
    printf("env %s Win32 %d %d\n", role, present(L"TZ"), present(L"TZDIR"));
    printf("zone %s %lu %ld %ld\n", role, GetCurrentProcessId(),
           offset(id, t.Bias, t.StandardBias, t.DaylightBias),
           offset(dynamic, d.Bias, d.StandardBias, d.DaylightBias));
}

static void crt(const char *role, const char *dll, __time64_t now)
{
    HMODULE mod = LoadLibraryExA(dll, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    CHECK(mod);
    char *(__cdecl *env)(const char *) = (void *)GetProcAddress(mod, "getenv");
    int (__cdecl *local)(struct tm *, const __time64_t *) = (void *)GetProcAddress(mod, "_localtime64_s");
    int (__cdecl *utc)(struct tm *, const __time64_t *) = (void *)GetProcAddress(mod, "_gmtime64_s");
    __time64_t (__cdecl *make)(struct tm *) = (void *)GetProcAddress(mod, "_mktime64");
    CHECK(env && local && utc && make);
    printf("env %s %s %d %d\n", role, dll, env("TZ") != NULL, env("TZDIR") != NULL);
    /* The other season is a conversion input, not a change to either clock. */
    for (int i = 0; i < 2; ++i)
    {
        __time64_t epoch = now + i * 182 * 86400;
        struct tm g, l;
        char a[32], b[32];
        CHECK(!utc(&g, &epoch) && !local(&l, &epoch));
        CHECK(strftime(a, sizeof(a), "%Y-%m-%dT%H:%M:%S", &g));
        CHECK(strftime(b, sizeof(b), "%Y-%m-%dT%H:%M:%S", &l));
        /* Retain tm_isdst to disambiguate a repeated local hour. */
        printf("crt %s %s %lld %s %s %lld\n", role, dll, epoch, a, b, make(&l));
    }
    FreeLibrary(mod);
}

static LONGLONG ticks(FILETIME ft)
{
    return ((LONGLONG)ft.dwHighDateTime << 32) | ft.dwLowDateTime;
}

static LONGLONG calendar(SYSTEMTIME *st)
{
    FILETIME ft;
    CHECK(SystemTimeToFileTime(st, &ft));
    return ticks(ft);
}

struct counters { LARGE_INTEGER qpc; ULONGLONG tick, unbiased; };

static struct counters read_counters(void)
{
    struct counters c;
    CHECK(QueryPerformanceCounter(&c.qpc) && QueryUnbiasedInterruptTime(&c.unbiased));
    c.tick = GetTickCount64();
    return c;
}

static DWORD WINAPI thread_counter(void *arg)
{
    LARGE_INTEGER before, after, frequency, *value = arg;
    CHECK(QueryPerformanceCounter(&before));
    CHECK(!NtQueryPerformanceCounter(value, &frequency) && frequency.QuadPart == 10000000);
    CHECK(QueryPerformanceCounter(&after));
    CHECK(before.QuadPart <= value->QuadPart && value->QuadPart <= after.QuadPart);
    return 0;
}

static void check_thread_counter(void)
{
    LARGE_INTEGER before, value, after;
    DWORD code;
    CHECK(QueryPerformanceCounter(&before));
    HANDLE thread = CreateThread(NULL, 0, thread_counter, &value, 0, NULL);
    CHECK(thread && WaitForSingleObject(thread, 10000) == WAIT_OBJECT_0);
    CHECK(QueryPerformanceCounter(&after));
    CHECK(GetExitCodeThread(thread, &code) && !code && CloseHandle(thread));
    CHECK(before.QuadPart <= value.QuadPart && value.QuadPart <= after.QuadPart);
}

static __time64_t sample(const char *role, int index)
{
    char path[80];
    LARGE_INTEGER hz, nt;
    FILETIME fine, ft;
    SYSTEMTIME utc, local, converted;
    snprintf(path, sizeof(path), "C:\\FineWineClock\\%s-%d", role, index);
    printf("ready %s %d\n", role, index);
    CHECK(!fflush(stdout));
    for (int tries = 0; GetFileAttributesA(path) == INVALID_FILE_ATTRIBUTES; ++tries)
    {
        CHECK(GetLastError() == ERROR_FILE_NOT_FOUND && tries < 5000);
        Sleep(1);
    }
    CHECK(QueryPerformanceFrequency(&hz) && hz.QuadPart > 0);
    struct counters c = read_counters();
    GetSystemTimePreciseAsFileTime(&fine);
    GetSystemTimeAsFileTime(&ft);
    CHECK(!NtQuerySystemTime(&nt));
    GetSystemTime(&utc);
    GetLocalTime(&local);
    CHECK(SystemTimeToTzSpecificLocalTime(NULL, &utc, &converted));
    __time64_t now = _time64(NULL);
    printf("sample %s %d %lld %lld %llu %llu %lld %lld %lld %lld %lld %lld %lld\n", role, index,
           hz.QuadPart, c.qpc.QuadPart, c.tick, c.unbiased, ticks(fine), ticks(ft), nt.QuadPart,
           calendar(&utc), calendar(&local), calendar(&converted), now);
    CHECK(!fflush(stdout));
    return now;
}

static void launch_child(void)
{
    STARTUPINFOW si = {.cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES,
                       .hStdInput = GetStdHandle(STD_INPUT_HANDLE), .hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE),
                       .hStdError = GetStdHandle(STD_ERROR_HANDLE)};
    PROCESS_INFORMATION pi;
    WCHAR command[] = L"clock.exe --child";
    DWORD code;
    CHECK(CreateProcessW(L"C:\\FineWineClock\\clock.exe", command, NULL, NULL, TRUE, CREATE_NO_WINDOW,
                         NULL, NULL, &si, &pi));
    CloseHandle(pi.hThread);
    CHECK(WaitForSingleObject(pi.hProcess, 30000) == WAIT_OBJECT_0);
    CHECK(GetExitCodeProcess(pi.hProcess, &code) && !code);
    CloseHandle(pi.hProcess);
}

int main(int argc, char **argv)
{
    BOOL worker = argc == 2 && !strcmp(argv[1], "--child");
    const char *role = worker ? "child" : "parent";
    CHECK(argc == 1 || worker);
    CHECK(!inspect(worker ? L"child" : L"parent", GetCurrentProcess(), 0, NULL));
    environment(role);
    check_thread_counter();
    __time64_t now = sample(role, 0);
    struct counters prev = read_counters();
    for (int i = 0; i < 100000; ++i)
    {
        struct counters c = read_counters();
        CHECK(c.qpc.QuadPart >= prev.qpc.QuadPart && c.tick >= prev.tick && c.unbiased >= prev.unbiased);
        prev = c;
    }
    Sleep(1000);
    sample(role, 1);
    crt(role, "ucrtbase.dll", now);
    crt(role, "msvcrt.dll", now);
    CHECK(!fflush(stdout));
    if (!worker) launch_child();
    return 0;
}
