/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror fex-x64-locale.c -o fex-x64-locale.exe -ladvapi32
 * Run directly or via run-file in a dedicated test prefix. With no arguments
 * print the Win32 defaults; optionally assert the four hex IDs and decimal ACP.
 * Example: LANG=fr_CA.UTF-8, nonUnicodeLanguage=japanese, no UI overrides:
 *   fex-x64-locale.exe 0411 0411 0411 0c0c 932
 * With --translations, compare actual Simplified Chinese resource selection
 * with the same module's explicit English and Chinese entries (LANG=zh_CN.UTF-8).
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

/* Do not compare hard-coded translations. An LCID alone is not proof that
 * either the Wine build or the installed prefix has the corresponding text. */
static int check_translations(void)
{
    static const struct { const WCHAR *module; WORD id; } strings[] = {
        {L"user32.dll", 2}, {L"shell32.dll", 130}, {L"comdlg32.dll", 114},
        {L"comctl32.dll", 1024}, {L"winecfg.exe", 2}, {L"notepad.exe", 353}
    };
    unsigned int i, translated = 0;
    for (i = 0; i < ARRAYSIZE(strings); ++i)
    {
        HMODULE mod = LoadLibraryExW(strings[i].module, NULL, LOAD_LIBRARY_AS_DATAFILE | LOAD_LIBRARY_SEARCH_SYSTEM32);
        LPCWSTR block = MAKEINTRESOURCEW((strings[i].id >> 4) + 1);
        HRSRC en, zh, current;
        if (!mod) return 1;
        en = FindResourceExW(mod, MAKEINTRESOURCEW(6), block, 0x0409);
        zh = FindResourceExW(mod, MAKEINTRESOURCEW(6), block, 0x0804);
        current = FindResourceW(mod, block, MAKEINTRESOURCEW(6));
        if (en && zh && en != zh && current == zh && SizeofResource(mod, zh)) ++translated;
        FreeLibrary(mod);
    }
    printf("fex-x64-locale: zh-CN resource blocks selected=%u/%u\n", translated, (unsigned)ARRAYSIZE(strings));
    return translated == ARRAYSIZE(strings) ? 0 : 1;
}

int main(int argc, char **argv)
{
    DWORD system = GetSystemDefaultLCID(), user = GetUserDefaultLCID();
    UINT system_ui = GetSystemDefaultUILanguage(), user_ui = GetUserDefaultUILanguage(), acp = GetACP();
    char result[64];
    int resources = argc == 2 && !strcmp(argv[1], "--translations");
    if (argc != 1 && argc != 6 && !resources)
    {
        fputs("usage: fex-x64-locale.exe [system user system-ui user-ui acp | --translations]\n", stderr);
        return 2;
    }
    snprintf(result, sizeof(result), "%04lx %04lx %04x %04x %u", system, user, system_ui, user_ui, acp);
    printf("fex-x64-locale: system=%04lx user=%04lx system-ui=%04x user-ui=%04x ACP=%u OEMCP=%u",
           system, user, system_ui, user_ui, acp, GetOEMCP());
    show_registry(HKEY_CURRENT_USER, "Control Panel\\International", "LocaleName");
    show_registry(HKEY_LOCAL_MACHINE, "System\\CurrentControlSet\\Control\\Nls\\CodePage", "ACP");
    putchar('\n');
    if (!system || !user || !system_ui || !user_ui || !acp) return 1;
    if (resources) return check_translations();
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
