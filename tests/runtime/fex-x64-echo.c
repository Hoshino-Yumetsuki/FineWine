/* SPDX-License-Identifier: LGPL-2.1-or-later
 * fex-x64-echo.exe EXIT_DWORD [args...]. stdout: UTF-8 argv including argv[0],
 * each terminated by NUL. stderr: UTF-8 cwd followed by LF.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

static BOOL emit(DWORD stream, const WCHAR *s, char terminator)
{
    static char buf[3 * 32768];
    DWORD written;
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, s, -1, buf, sizeof(buf), NULL, NULL);
    if (!n) return FALSE;
    buf[n - 1] = terminator;
    return WriteFile(GetStdHandle(stream), buf, (DWORD)n, &written, NULL) && written == (DWORD)n;
}

int wmain(int argc, WCHAR **argv)
{
    static WCHAR cwd[32768];
    WCHAR *end;
    unsigned long long code;
    DWORD n;
    int i;
    if (argc < 2 || argv[1][0] < L'0' || argv[1][0] > L'9') goto usage;
    code = wcstoull(argv[1], &end, !_wcsnicmp(argv[1], L"0x", 2) ? 16 : 10);
    if (*end || code > MAXDWORD) goto usage;
    n = GetCurrentDirectoryW(ARRAYSIZE(cwd), cwd);
    if (!n || n >= ARRAYSIZE(cwd) || !emit(STD_ERROR_HANDLE, cwd, '\n')) return 1;
    for (i = 0; i < argc; ++i) if (!emit(STD_OUTPUT_HANDLE, argv[i], '\0')) return 1;
    ExitProcess((DWORD)code);
usage:
    fputs("usage: fex-x64-echo.exe EXIT_DWORD [args...]\n", stderr);
    return 2;
}
