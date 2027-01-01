/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Inspect Wine's actual version API, CPU topology, registry, environment and
 * a canary in a disposable HOME. No installed application is needed. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <winternl.h>
#include <stdio.h>

NTSYSAPI NTSTATUS NTAPI RtlGetVersion(RTL_OSVERSIONINFOW *);

#define REQUIRE(condition) do { if (!(condition)) { \
    fprintf(stderr, "settings: check failed at line %d: %s\n", __LINE__, #condition); return 1; } } while (0)

static int reg_string(HKEY root, const WCHAR *key, const WCHAR *name, const WCHAR *expected)
{
    WCHAR data[128];
    DWORD size = sizeof(data);
    LONG ret = RegGetValueW(root, key, name, RRF_RT_REG_SZ, NULL, data, &size);
    return expected ? ret == ERROR_SUCCESS && !wcscmp(data, expected) : ret == ERROR_FILE_NOT_FOUND;
}

int wmain(int argc, WCHAR **argv)
{
    const WCHAR *canary = L"C:\\users\\user\\Downloads\\FineWineTest.txt";
    RTL_OSVERSIONINFOW version = {0};
    DWORD dpi, size = sizeof(dpi);
    SYSTEM_INFO system;
    WCHAR value[128];
    BOOL custom, shared;
    REQUIRE(argc == 3);
    custom = !wcscmp(argv[1], L"custom");
    shared = !wcscmp(argv[2], L"shared");
    version.dwOSVersionInfoSize = sizeof(version);
    REQUIRE(!RtlGetVersion(&version));
    GetSystemInfo(&system);
    printf("settings: version=%lu.%lu build=%lu cpus=%lu\n", version.dwMajorVersion, version.dwMinorVersion,
           version.dwBuildNumber, system.dwNumberOfProcessors);
    REQUIRE(version.dwMajorVersion == 10 && version.dwMinorVersion == 0);
    REQUIRE(version.dwBuildNumber == (custom ? 22451 : 19045));
    REQUIRE(system.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64);
    REQUIRE(custom ? system.dwNumberOfProcessors == 2 : system.dwNumberOfProcessors > 2);
    REQUIRE(GetActiveProcessorCount(ALL_PROCESSOR_GROUPS) == system.dwNumberOfProcessors);
    REQUIRE(GetCurrentProcessorNumber() < system.dwNumberOfProcessors);
    REQUIRE(reg_string(HKEY_CURRENT_USER, L"Software\\Wine", L"Version", custom ? L"win11" : L"win10"));
    REQUIRE(reg_string(HKEY_LOCAL_MACHINE, L"Software\\Microsoft\\Windows NT\\CurrentVersion",
                       L"CurrentBuildNumber", custom ? L"22451" : L"19045"));
    REQUIRE(reg_string(HKEY_CURRENT_USER, L"Software\\Wine\\DllOverrides", L"finewinefixture",
                       custom ? L"builtin,native" : NULL));
    REQUIRE(!RegGetValueW(HKEY_CURRENT_USER, L"Control Panel\\Desktop", L"LogPixels", RRF_RT_REG_DWORD,
                          NULL, &dpi, &size) && dpi == (custom ? 132u : 96u));
    if (custom)
    {
        REQUIRE(GetEnvironmentVariableW(L"DEMO_OVERRIDE", value, ARRAYSIZE(value)));
        REQUIRE(!wcscmp(value, L"program=OK $HOME"));
        REQUIRE(GetEnvironmentVariableW(L"DEMO_PREFIX", value, ARRAYSIZE(value)) && !wcscmp(value, L"prefix"));
    }
    else REQUIRE(!GetEnvironmentVariableW(L"DEMO_OVERRIDE", value, ARRAYSIZE(value)));
    REQUIRE(!GetEnvironmentVariableW(L"FW_PARENT_ONLY", value, ARRAYSIZE(value)));
    if (shared)
    {
        HANDLE f = CreateFileW(canary, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
        char data[6];
        DWORD count;
        REQUIRE(f != INVALID_HANDLE_VALUE);
        REQUIRE(ReadFile(f, data, 6, &count, NULL) && count == 6 && !memcmp(data, "marker", 6));
        REQUIRE(WriteFile(f, "!", 1, &count, NULL) && count == 1);
        CloseHandle(f);
    }
    else REQUIRE(GetFileAttributesW(canary) == INVALID_FILE_ATTRIBUTES);
    puts("settings: PASS");
    return 0;
}
