/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A bounded cross-process wait check, independent of the selected backend.
 * Correlate both Windows PIDs with the Wine handshake trace, never with speed. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

#if (!defined(__x86_64__) && !defined(_M_X64)) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "sync: line %d failed, error %lu\n", \
                                          __LINE__, GetLastError()); return 1; } } while (0)

int wmain(int argc, WCHAR **argv)
{
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    STARTUPINFOW startup = {0};
    PROCESS_INFORMATION process;
    WCHAR image[MAX_PATH], command[128];
    HANDLE pair[2], mutex;
    DWORD code, length;

    /* The host's LKD control must not be a Windows launch variable. */
    CHECK(!GetEnvironmentVariableW(L"LKD_NTSYNC", NULL, 0) && GetLastError() == ERROR_ENVVAR_NOT_FOUND);
    CHECK(!GetEnvironmentVariableW(L"WINEMSYNC", NULL, 0) && GetLastError() == ERROR_ENVVAR_NOT_FOUND);
    if (argc == 4)
    {
        pair[0] = (HANDLE)(ULONG_PTR)wcstoull(argv[1], NULL, 16);
        pair[1] = (HANDLE)(ULONG_PTR)wcstoull(argv[2], NULL, 16);
        mutex = (HANDLE)(ULONG_PTR)wcstoull(argv[3], NULL, 16);
        CHECK(WaitForSingleObject(mutex, 0) == WAIT_OBJECT_0);
        CHECK(SetEvent(pair[0]) && ReleaseSemaphore(pair[1], 1, NULL));
        return 0; /* intentionally leave the mutex owned */
    }
    CHECK(argc == 1);
    pair[0] = CreateEventW(&sa, FALSE, FALSE, NULL);
    pair[1] = CreateSemaphoreW(&sa, 0, 1, NULL);
    mutex = CreateMutexW(&sa, FALSE, NULL);
    CHECK(pair[0] && pair[1] && mutex);
    CHECK(SetEvent(pair[0]));
    CHECK(WaitForMultipleObjects(2, pair, TRUE, 0) == WAIT_TIMEOUT);
    CHECK(WaitForSingleObject(pair[0], 0) == WAIT_OBJECT_0);
    CHECK(WaitForMultipleObjects(2, pair, FALSE, 0) == WAIT_TIMEOUT);

    length = GetModuleFileNameW(NULL, image, ARRAYSIZE(image));
    CHECK(length && length < ARRAYSIZE(image));
    CHECK(swprintf(command, ARRAYSIZE(command), L"sync.exe %p %p %p", pair[0], pair[1], mutex) > 0);
    startup.cb = sizeof(startup);
    CHECK(CreateProcessW(image, command, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &startup, &process));
    CHECK(WaitForSingleObject(process.hProcess, 15000) == WAIT_OBJECT_0);
    CHECK(GetExitCodeProcess(process.hProcess, &code) && code == 0);
    CHECK(WaitForMultipleObjects(2, pair, TRUE, 0) == WAIT_OBJECT_0);
    CHECK(WaitForMultipleObjects(2, pair, FALSE, 0) == WAIT_TIMEOUT);
    CHECK(WaitForSingleObject(mutex, 5000) == WAIT_ABANDONED && ReleaseMutex(mutex));
    CHECK(CloseHandle(process.hThread) && CloseHandle(process.hProcess));
    CHECK(CloseHandle(mutex) && CloseHandle(pair[0]) && CloseHandle(pair[1]));
    printf("fex-x64-sync: PASS parent=%04lx child=%04lx\n", GetCurrentProcessId(), process.dwProcessId);
    return 0;
}
