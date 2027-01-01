/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build in tests/runtime with the pinned Wine source and MinGW GCC or LLVM-MinGW:
 *   zig cc -target x86_64-linux-gnu.2.36 -O2 -mno-red-zone -fPIC -shared \
 *       -DWINE_UNIX_LIB -I"$WINE_SRC_DIR/include" -Wl,-z,max-page-size=16384 \
 *       fex-x64-guest-env-unix.c -o fex-x64-guest-env-unix.so
 *   x86_64-w64-mingw32-gcc -O2 fex-x64-guest-env.c -o fex-x64-guest-env.exe
 * Place both outputs in C:\ of a sterile FEX x64 prefix (metadata $P).
 * Leave WINE_HACK_NATIVE_SYSCALLS unset, then set it to 1 in the prefix,
 * restart and repeat with --arg on. The argument only selects the expectation.
 *   "$RT/runner.py" launch --prefix "$P" --target x64 \
 *       --path 'C:\fex-x64-guest-env.exe' --arg off --wait tree
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winternl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "fex-x64-guest-env.h"

enum { MemoryWineLoadUnixLibByName = 1002, MemoryWineUnloadUnixLib = 1004 };
typedef NTSTATUS (NTAPI *query_fn)(HANDLE, LPCVOID, ULONG, PVOID, SIZE_T, PSIZE_T);
typedef NTSTATUS (WINAPI *dispatch_fn)(UINT64, unsigned int, void *);

enum { APP = 1, GAME = 2, BOTH = APP | GAME };
struct env_case
{
    const char *name;
    const WCHAR *block;
    const char *app, *game;
    unsigned int valid;
};

/* Sorted UTF-16 entries. The implicit final NUL terminates the block. */
#define ENV(fields) GUEST_ENV_CANARY L"=private\0" fields L"SystemRoot=C:\\windows\0"
static const struct env_case cases[] = {
    {"seed", ENV(L"SteamAppId=1\0SteamGameId=2\0"), "1", "2", BOTH},
    {"updated", ENV(L"SteamAppId=3\0SteamGameId=4\0"), "3", "4", BOTH},
    {"mixed_case", ENV(L"sTeAmApPiD=5\0StEaMgAmEiD=6\0"), "5", "6", BOTH},
    {"unset_both", ENV(L""), NULL, NULL, 0},
    {"unset_app", ENV(L"SteamGameId=4\0"), NULL, "4", GAME},
    {"unset_game", ENV(L"SteamAppId=3\0"), "3", NULL, APP},
    {"nondecimal", ENV(L"SteamAppId=1x\0SteamGameId=+2\0"), "1x", "+2", 0},
    {"whitespace", ENV(L"SteamAppId= 3\0SteamGameId=4 \0"), " 3", "4 ", 0},
    {"empty", ENV(L"SteamAppId=\0SteamGameId=\0"), "", "", 0},
    {"leading_zeroes", ENV(L"SteamAppId=001\0SteamGameId=0002\0"), "001", "0002", BOTH},
    {"bounds", ENV(L"SteamAppId=4294967295\0SteamGameId=18446744073709551615\0"),
     "4294967295", "18446744073709551615", BOTH},
    {"app_overflow", ENV(L"SteamAppId=4294967296\0SteamGameId=4\0"), "4294967296", "4", GAME},
    {"game_overflow", ENV(L"SteamAppId=3\0SteamGameId=18446744073709551616\0"),
     "3", "18446744073709551616", APP},
};

enum
{
    PASSED, WIN_APP, WIN_GAME, WIN_CANARY, NO_EXPORTS, LOAD_FAILED, DISPATCH_FAILED,
    UNLOAD_FAILED, UNIX_APP, UNIX_GAME, UNIX_CANARY, CREATE_FAILED, CHILD_TIMEOUT,
    CHILD_WAIT_FAILED, CHILD_FAILED, RESULT_COUNT
};
static const char *const failures[RESULT_COUNT] = {
    [WIN_APP] = "Windows SteamAppId mismatch",
    [WIN_GAME] = "Windows SteamGameId mismatch",
    [WIN_CANARY] = "Windows canary missing or changed",
    [NO_EXPORTS] = "Wine ntdll exports unavailable",
    [LOAD_FAILED] = "Unix companion load failed",
    [DISPATCH_FAILED] = "Unix dispatch failed",
    [UNLOAD_FAILED] = "Unix companion unload failed",
    [UNIX_APP] = "Unix SteamAppId mismatch",
    [UNIX_GAME] = "Unix SteamGameId mismatch",
    [UNIX_CANARY] = "Windows canary reached Unix",
    [CREATE_FAILED] = "child creation failed",
    [CHILD_TIMEOUT] = "child timed out",
    [CHILD_WAIT_FAILED] = "child wait or exit query failed",
    [CHILD_FAILED] = "unexpected child exit",
};

static int windows_matches(const char *name, const char *expected)
{
    char value[32] = {1};
    DWORD length;

    SetLastError(ERROR_SUCCESS);
    length = GetEnvironmentVariableA(name, value, sizeof(value));
    if (!length && GetLastError() != ERROR_SUCCESS)
        return !expected && GetLastError() == ERROR_ENVVAR_NOT_FOUND;
    return expected && length < sizeof(value) && !strcmp(value, expected);
}

static DWORD check_case(const struct env_case *test, int enabled)
{
    static WCHAR path[] = L"\\??\\C:\\fex-x64-guest-env-unix.so";
    UNICODE_STRING name = {sizeof(path) - sizeof(WCHAR), sizeof(path), path};
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    query_fn query = (void *)GetProcAddress(ntdll, "NtQueryVirtualMemory");
    dispatch_fn *slot = (void *)GetProcAddress(ntdll, "__wine_unix_call_dispatcher");
    struct { UINT64 module, table; } unixlib;
    struct guest_env env = {
        .app = enabled && (test->valid & APP) ? test->app : NULL,
        .game = enabled && (test->valid & GAME) ? test->game : NULL,
    };
    NTSTATUS status;

    if (!windows_matches("SteamAppId", test->app)) return WIN_APP;
    if (!windows_matches("SteamGameId", test->game)) return WIN_GAME;
    if (!windows_matches(GUEST_ENV_CANARY, "private")) return WIN_CANARY;
    if (!query || !slot || !*slot) return NO_EXPORTS;
    if (query(GetCurrentProcess(), &name, MemoryWineLoadUnixLibByName, &unixlib, sizeof(unixlib), NULL))
        return LOAD_FAILED;
    status = (*slot)(unixlib.table, GUEST_CHECK_ENV, &env);
    if (query(GetCurrentProcess(), &unixlib.module, MemoryWineUnloadUnixLib, NULL, 0, NULL))
        return UNLOAD_FAILED;
    if (status) return DISPATCH_FAILED;
    if (!env.app_ok) return UNIX_APP;
    if (!env.game_ok) return UNIX_GAME;
    if (!env.canary_ok) return UNIX_CANARY;
    return PASSED;
}

static DWORD spawn(unsigned int index, int enabled)
{
    static const WCHAR path[] = L"C:\\fex-x64-guest-env.exe";
    WCHAR command[80];
    STARTUPINFOW startup = {0};
    PROCESS_INFORMATION child;
    DWORD wait, code;
    int length;

    length = swprintf(command, ARRAYSIZE(command), L"\"%ls\" %ls %u", path, enabled ? L"on" : L"off", index);
    if (length < 0 || (size_t)length >= ARRAYSIZE(command)) return CREATE_FAILED;
    startup.cb = sizeof(startup);
    if (!CreateProcessW(path, command, NULL, NULL, FALSE, CREATE_UNICODE_ENVIRONMENT,
                        (void *)cases[index].block, L"C:\\", &startup, &child)) return CREATE_FAILED;
    CloseHandle(child.hThread);
    wait = WaitForSingleObject(child.hProcess, index ? 15000 : 15000 * (ARRAYSIZE(cases) + 1));
    if (wait != WAIT_OBJECT_0)
    {
        TerminateProcess(child.hProcess, CHILD_FAILED);
        WaitForSingleObject(child.hProcess, 5000);
        code = wait == WAIT_TIMEOUT ? CHILD_TIMEOUT : CHILD_WAIT_FAILED;
    }
    else if (!GetExitCodeProcess(child.hProcess, &code)) code = CHILD_WAIT_FAILED;
    CloseHandle(child.hProcess);
    return code;
}

/* All nested children start from a populated parent. Encode the first failure
 * in its exit code so only the original process needs an output stream. */
static DWORD run_seed(int enabled)
{
    DWORD result = check_case(&cases[0], enabled);
    unsigned int i;

    if (result) return result;
    for (i = 1; i < ARRAYSIZE(cases); ++i)
    {
        result = spawn(i, enabled);
        if (result >= RESULT_COUNT) result = CHILD_FAILED;
        if (result) return i * RESULT_COUNT + result;
    }
    return check_case(&cases[0], enabled);
}

int main(int argc, char **argv)
{
    DWORD result, index, reason;
    int enabled;

    if ((argc != 2 && argc != 3) || (strcmp(argv[1], "on") && strcmp(argv[1], "off")))
    {
        fputs("Usage: fex-x64-guest-env.exe on|off\n", stderr);
        return 2;
    }
    enabled = !strcmp(argv[1], "on");
    if (argc == 3)
    {
        char *end;
        index = strtoul(argv[2], &end, 10);
        if (end == argv[2] || *end || index >= ARRAYSIZE(cases)) return CHILD_FAILED;
        return index ? check_case(&cases[index], enabled) : run_seed(enabled);
    }

    result = spawn(0, enabled);
    if (result)
    {
        index = result / RESULT_COUNT;
        reason = result % RESULT_COUNT;
        if (index >= ARRAYSIZE(cases) || !reason)
            fprintf(stderr, "fex-x64-guest-env: FAIL (seed: %s)\n", failures[CHILD_FAILED]);
        else
            fprintf(stderr, "fex-x64-guest-env: FAIL (%s: %s)\n", cases[index].name, failures[reason]);
        return 1;
    }
    puts("fex-x64-guest-env: PASS");
    return 0;
}
