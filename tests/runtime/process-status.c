/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Compare a process-exit diagnostic with the exit code on the original Win32 handle. */
#include <windows.h>
#include <stdio.h>
#include <wchar.h>

static const struct orchard_case
{
    const WCHAR *name;
    DWORD code;
    BOOL immediate;
} cases[] =
{
    {L"OrchardZero", 0, FALSE},
    {L"Orchard259", 259, FALSE},
    {L"OrchardHighBit", 0x80000000u, FALSE},
    {L"OrchardAllBits", 0xffffffffu, FALSE},
    {L"OrchardImmediate", 0x81234567u, TRUE},
};

static BOOL check_exit(const WCHAR *path, const struct orchard_case *test, DWORD parent)
{
    WCHAR cmd[MAX_PATH + 32];
    STARTUPINFOW si = {0};
    PROCESS_INFORMATION pi;
    DWORD wait, observed;
    BOOL match = FALSE;

    if (swprintf(cmd, ARRAYSIZE(cmd), L"\"%ls\" %ls", path, test->name) < 0)
    {
        fprintf(stderr, "orchard-exit: command too long\n");
        return FALSE;
    }
    si.cb = sizeof(si);
    if (!CreateProcessW(path, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi))
    {
        fprintf(stderr, "orchard-exit: CreateProcessW failed (%lu)\n", GetLastError());
        return FALSE;
    }
    CloseHandle(pi.hThread);

    /* Wait first: 259 is both STILL_ACTIVE and a possible exit code. */
    wait = WaitForSingleObject(pi.hProcess, 20000);
    if (wait != WAIT_OBJECT_0)
    {
        DWORD error = wait == WAIT_FAILED ? GetLastError() : 0;
        fprintf(stderr, "orchard-exit: pid=%lu parent=%lu wait=%lu error=%lu\n",
                pi.dwProcessId, parent, wait, error);
    }
    else if (!GetExitCodeProcess(pi.hProcess, &observed))
    {
        fprintf(stderr, "orchard-exit: pid=%lu parent=%lu GetExitCodeProcess failed (%lu)\n",
                pi.dwProcessId, parent, GetLastError());
    }
    else
    {
        printf("orchard-exit: pid=%lu parent=%lu expected=0x%08lx observed=0x%08lx\n",
               pi.dwProcessId, parent, test->code, observed);
        fflush(stdout);
        match = observed == test->code;
    }
    CloseHandle(pi.hProcess);
    return match;
}

int wmain(int argc, WCHAR **argv)
{
    WCHAR path[MAX_PATH];
    DWORD len, parent;
    unsigned int i;
    int result = 0;

    if (argc != 1)
    {
        if (argc == 2)
        {
            for (i = 0; i < ARRAYSIZE(cases); ++i)
            {
                if (wcscmp(argv[1], cases[i].name)) continue;
                if (!cases[i].immediate) Sleep(50);
                ExitProcess(cases[i].code);
            }
        }
        return 2;
    }

    len = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    if (!len || len >= ARRAYSIZE(path))
    {
        fprintf(stderr, "orchard-exit: could not get executable path\n");
        return 1;
    }
    parent = GetCurrentProcessId();
    for (i = 0; i < ARRAYSIZE(cases); ++i)
        if (!check_exit(path, &cases[i], parent)) result = 1;
    return result;
}
