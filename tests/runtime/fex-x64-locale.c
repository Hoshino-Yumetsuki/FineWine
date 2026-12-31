/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror fex-x64-locale.c -o fex-x64-locale.exe -ladvapi32
 * Run directly or via run-file in a dedicated test prefix. With no arguments
 * print the Win32 defaults; optionally assert the four hex IDs and decimal ACP.
 * Example: LANG=fr_CA.UTF-8, nonUnicodeLanguage=japanese, no UI overrides:
 *   fex-x64-locale.exe 0411 0411 0411 0c0c 932
 * Repeat after first boot and after changing the prefix language. Registry
 * values are diagnostics only: Wine may retain user-selected UI preferences.
 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>
#include <string.h>

#if !defined(__x86_64__) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif

static void show_registry(HKEY key, const char *path, const char *name)
{
    char value[LOCALE_NAME_MAX_LENGTH];
    DWORD size = sizeof(value);
    LSTATUS status = RegGetValueA(key, path, name, RRF_RT_REG_SZ, NULL, value, &size);
    printf(" reg.%s=%s", name, status == ERROR_SUCCESS ? value : "unavailable");
}

int main(int argc, char **argv)
{
    DWORD system = GetSystemDefaultLCID(), user = GetUserDefaultLCID();
    UINT system_ui = GetSystemDefaultUILanguage(), user_ui = GetUserDefaultUILanguage(), acp = GetACP();
    char result[64];
    if (argc != 1 && argc != 6)
    {
        fputs("usage: fex-x64-locale.exe [system user system-ui user-ui acp]\n", stderr);
        return 2;
    }
    snprintf(result, sizeof(result), "%04lx %04lx %04x %04x %u", system, user, system_ui, user_ui, acp);
    printf("fex-x64-locale: system=%04lx user=%04lx system-ui=%04x user-ui=%04x ACP=%u OEMCP=%u",
           system, user, system_ui, user_ui, acp, GetOEMCP());
    show_registry(HKEY_CURRENT_USER, "Control Panel\\International", "LocaleName");
    show_registry(HKEY_LOCAL_MACHINE, "System\\CurrentControlSet\\Control\\Nls\\CodePage", "ACP");
    putchar('\n');
    if (!system || !user || !system_ui || !user_ui || !acp) return 1;
    if (argc == 6)
    {
        char expected[64];
        int len = snprintf(expected, sizeof(expected), "%s %s %s %s %s", argv[1], argv[2], argv[3], argv[4], argv[5]);
        if (len < 0 || (size_t)len >= sizeof(expected) || _stricmp(result, expected))
        {
            fprintf(stderr, "expected %s, got %s\n", expected, result);
            return 1;
        }
    }
    return 0;
}
