/* SPDX-License-Identifier: LGPL-2.1-or-later
 * No windows. CDS_TEST only. Check both resolution-only and exact rate requests. */
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

static LONG test(DWORD w, DWORD h, DWORD hz, DWORD flags)
{
    DEVMODEW m = {.dmSize = sizeof(m), .dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_BITSPERPEL,
                  .dmPelsWidth = w, .dmPelsHeight = h, .dmBitsPerPel = 32};
    if (hz) {
        m.dmFields |= DM_DISPLAYFREQUENCY | DM_DISPLAYFLAGS;
        m.dmDisplayFrequency = hz;
        m.dmDisplayFlags = flags;
    }
    return ChangeDisplaySettingsExW(NULL, &m, NULL, CDS_TEST, NULL);
}

static BOOL current(const char *tag)
{
    DEVMODEW m = {.dmSize = sizeof(m)};
    if (!EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &m)) return FALSE;
    printf("%s %lu %lu %lu %lu %u\n", tag, m.dmPelsWidth, m.dmPelsHeight,
           m.dmDisplayFrequency, m.dmBitsPerPel, GetDpiForSystem());
    return TRUE;
}

int main(void)
{
    /* Concrete regressions found on a Retina Mac. The test driver derives
     * the expected answer from this run's screen, not these dimensions. */
    static const DWORD probes[][2] = {{960,600}, {1024,640}, {1352,845}, {1920,1080}, {65535,65535}};
    DWORD n;
    if (!SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) &&
        !AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)) return 1;
    if (!current("current") || !GetModuleHandleW(L"wineobelisk.drv")) return 2;
    for (n = 0; n < 8192; ++n) {
        DEVMODEW m = {.dmSize = sizeof(m)};
        if (!EnumDisplaySettingsW(NULL, n, &m)) break;
        if (m.dmBitsPerPel != 32) continue;
        printf("mode %lu %lu %lu %lu %ld\n", m.dmPelsWidth, m.dmPelsHeight, m.dmDisplayFrequency,
               m.dmDisplayFlags, test(m.dmPelsWidth, m.dmPelsHeight, m.dmDisplayFrequency, m.dmDisplayFlags));
    }
    if (!n || n == 8192) return 3;
    for (unsigned i = 0; i < sizeof(probes)/sizeof(*probes); ++i)
        printf("test %lu %lu %ld\n", probes[i][0], probes[i][1], test(probes[i][0], probes[i][1], 0, 0));
    return current("after") ? 0 : 4;
}
