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

/* Check the same default font as ordinary controls, without capturing a window.
 * A positive SPI result alone does not guarantee antialiased glyphs. */
static int check_text(void)
{
    static const WCHAR text[] = L"Agmw 2987";
    static const BYTE quality[] = {DEFAULT_QUALITY, NONANTIALIASED_QUALITY};
    enum { width = 192, height = 48 };
    NONCLIENTMETRICSW metrics = {0};
    BITMAPINFO info = {0};
    HDC dc = CreateCompatibleDC(NULL);
    HBITMAP bitmap, previous;
    DWORD *bits;
    BOOL smooth;
    UINT type;

    REQUIRE(SystemParametersInfoW(SPI_GETFONTSMOOTHING, 0, &smooth, 0) && smooth);
    REQUIRE(SystemParametersInfoW(SPI_GETFONTSMOOTHINGTYPE, 0, &type, 0) && type == FE_FONTSMOOTHINGSTANDARD);
    metrics.cbSize = sizeof(metrics);
    REQUIRE(SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0));
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    REQUIRE(dc);
    bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&bits, NULL, 0);
    REQUIRE(bitmap);
    previous = SelectObject(dc, bitmap);
    REQUIRE(previous && SetBkMode(dc, TRANSPARENT));
    for (unsigned i = 0; i < ARRAYSIZE(quality); ++i)
    {
        LOGFONTW lf = metrics.lfMessageFont;
        HFONT font, old;
        unsigned ink = 0, gray = 0;
        lf.lfQuality = quality[i];
        font = CreateFontIndirectW(&lf);
        REQUIRE(font);
        old = SelectObject(dc, font);
        REQUIRE(old && PatBlt(dc, 0, 0, width, height, WHITENESS));
        REQUIRE(TextOutW(dc, 4, 4, text, ARRAYSIZE(text) - 1) && GdiFlush());
        for (unsigned j = 0; j < width * height; ++j)
        {
            DWORD c = bits[j] & 0xffffff;
            REQUIRE(c == (c & 255) * 0x010101); /* no colored subpixels */
            if (c != 0xffffff) ++ink;
            if (c && c != 0xffffff) ++gray;
        }
        printf("palette: height=%ld quality=%u ink=%u gray=%u\n", lf.lfHeight, lf.lfQuality, ink, gray);
        REQUIRE(ink && (lf.lfQuality == DEFAULT_QUALITY ? gray > 0 : gray == 0));
        SelectObject(dc, old);
        DeleteObject(font);
    }
    SelectObject(dc, previous);
    DeleteObject(bitmap);
    DeleteDC(dc);
    return 0;
}

int wmain(int argc, WCHAR **argv)
{
    const WCHAR *canary = L"C:\\users\\user\\Downloads\\FineWineTest.txt";
    RTL_OSVERSIONINFOW version = {0};
    DWORD dpi, size = sizeof(dpi);
    SYSTEM_INFO system;
    WCHAR value[128];
    BOOL custom, shared;
    if (argc > 1 && !wcscmp(argv[1], L"options"))
    {
        DWORD n = GetEnvironmentVariableW(L"SteamAppId", value, ARRAYSIZE(value));
        REQUIRE(n ? n == 2 && !wcscmp(value, L"42") : GetLastError() == ERROR_ENVVAR_NOT_FOUND);
        REQUIRE(argc == (n ? 5 : 9));
        if (!n)
        {
            REQUIRE(!wcscmp(argv[2], L"FINEWINE_SYNC=off") && !wcscmp(argv[3], L"FINEWINE_RENDER_SCALE=73%"));
            REQUIRE(!wcscmp(argv[4], L"FINEWINE_GAME_MODE=off") && !wcscmp(argv[5], L"FINEWINE_GRAPHICS=dxmt"));
        }
        REQUIRE(!wcscmp(argv[argc - 3], L"FINEWINE_GRAPHICS=dxvk") && !wcscmp(argv[argc - 2], L"--"));
        REQUIRE(!wcscmp(argv[argc - 1], L"FINEWINE_SYNC=on"));
        REQUIRE(!GetEnvironmentVariableW(L"FINEWINE_SYNC", value, ARRAYSIZE(value)));
        REQUIRE(!GetEnvironmentVariableW(L"FINEWINE_GRAPHICS", value, ARRAYSIZE(value)));
        printf("options: PASS pid=%lx linked=%d\n", GetCurrentProcessId(), !!n);
        return 0;
    }
    if (argc == 2 && (!wcscmp(argv[1], L"linked") || !wcscmp(argv[1], L"unlinked")))
    {
        const WCHAR *names[] = {L"SteamAppId", L"SteamGameId"};
        for (size_t i = 0; i < ARRAYSIZE(names); ++i)
        {
            DWORD n = GetEnvironmentVariableW(names[i], value, ARRAYSIZE(value));
            if (!wcscmp(argv[1], L"linked")) REQUIRE(n == 2 && !wcscmp(value, L"42"));
            else REQUIRE(!n && GetLastError() == ERROR_ENVVAR_NOT_FOUND);
        }
        REQUIRE(GetEnvironmentVariableW(L"APP_FIXTURE", value, ARRAYSIZE(value)) == 8 && !wcscmp(value, L"user=one"));
        puts("installed metadata: PASS");
        return 0;
    }
    if (argc == 2 && !wcscmp(argv[1], L"topology"))
    {
        GetSystemInfo(&system);
        REQUIRE(system.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64);
        REQUIRE(system.dwNumberOfProcessors && GetActiveProcessorCount(ALL_PROCESSOR_GROUPS) == system.dwNumberOfProcessors);
        printf("topology: %lu\n", system.dwNumberOfProcessors);
        return 0;
    }
    if (argc == 4 && !wcscmp(argv[1], L"palette"))
    {
        const WCHAR *colors = L"Control Panel\\Colors";
        const WCHAR *theme = L"Software\\Microsoft\\Windows\\CurrentVersion\\ThemeManager";
        BOOL enabled = wcscmp(argv[2], L"-") != 0;
        DWORD bytes = sizeof(value);
        LONG rc = RegGetValueW(HKEY_CURRENT_USER, colors, L"ButtonFace", RRF_RT_REG_SZ, NULL, value, &bytes);
        printf("palette: registry=%ld button=%ls system=%06lx\n", rc, rc ? L"-" : value,
               (unsigned long)GetSysColor(COLOR_BTNFACE));
        REQUIRE(reg_string(HKEY_CURRENT_USER, colors, L"ButtonFace", enabled ? argv[2] : NULL));
        REQUIRE(reg_string(HKEY_CURRENT_USER, theme, L"ThemeActive", argv[3]));
        if (enabled)
        {
            unsigned r, g, b;
            REQUIRE(swscanf(argv[2], L"%u %u %u", &r, &g, &b) == 3);
            REQUIRE(GetSysColor(COLOR_BTNFACE) == RGB(r, g, b));
            REQUIRE(!check_text());
        }
        puts("palette: PASS");
        return 0;
    }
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
