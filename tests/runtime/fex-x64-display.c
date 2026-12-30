/* SPDX-License-Identifier: LGPL-2.1-or-later
 * fex-x64-display.py builds this as a Cocoa reference and an AMD64 Wine probe.
 * Neither changes the display mode, the work area or the prefix's DPI.
 */
#ifdef __APPLE__
#import <AppKit/AppKit.h>
#include <stdio.h>

int main(void)
{
    @autoreleasepool
    {
        /* The menu-bar display, not the screen of the current key window. */
        NSScreen *screen = NSScreen.screens.firstObject;
        if (!screen) return 1;
        NSRect frame = screen.frame, visible = screen.visibleFrame;
        printf("{\"points\":[%.9g,%.9g],\"backing\":%.9g,\"housing\":%.9g,"
               "\"visible\":[%.9g,%.9g,%.9g,%.9g],\"hz\":%ld}\n",
               NSWidth(frame), NSHeight(frame), screen.backingScaleFactor, screen.safeAreaInsets.top,
               NSMinX(visible) - NSMinX(frame), NSMaxY(frame) - NSMaxY(visible),
               NSWidth(visible), NSHeight(visible), (long)screen.maximumFramesPerSecond);
    }
    return 0;
}

#else
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

#define REQUIRE(call) do { if (!(call)) { \
    fprintf(stderr, "fex-x64-display: %s failed (Win32 %lu)\n", #call, GetLastError()); \
    return 1; \
} } while (0)

int main(void)
{
    MONITORINFO info = {.cbSize = sizeof(info)};
    DEVMODEW mode = {.dmSize = sizeof(mode)};
    POINT origin = {0, 0};
    RECT work;

    /* As in retina-start.c, observe the first publication with DPI virtualization
     * off. This backend reuses a warm prefix and has no Mac Driver registry key. */
    REQUIRE(SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) ||
            AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    REQUIRE(GetMonitorInfoW(MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY), &info));
    REQUIRE(info.dwFlags & MONITORINFOF_PRIMARY);
    REQUIRE(EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &mode));
    REQUIRE(SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0));
    REQUIRE(GetModuleHandleW(L"wineobelisk.drv"));
    printf("{\"mode\":[%lu,%lu],\"bpp\":%lu,\"hz\":%lu,\"dpi\":%u,"
           "\"monitor\":[%ld,%ld,%ld,%ld],\"work\":[%ld,%ld,%ld,%ld],\"spi\":[%ld,%ld,%ld,%ld]}\n",
           mode.dmPelsWidth, mode.dmPelsHeight, mode.dmBitsPerPel, mode.dmDisplayFrequency, GetDpiForSystem(),
           info.rcMonitor.left, info.rcMonitor.top, info.rcMonitor.right, info.rcMonitor.bottom,
           info.rcWork.left, info.rcWork.top, info.rcWork.right, info.rcWork.bottom,
           work.left, work.top, work.right, work.bottom);
    return 0;
}
#endif
