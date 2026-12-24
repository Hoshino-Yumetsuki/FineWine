/* The first desktop used to create Initial Display Mode before enumerating the
 * displays. A concurrent reader could see no mode, turn Retina off and publish
 * a work area half the width and height of the monitor. Observe the first
 * publication from another thread, without relying on two explorers racing. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

static DWORD WINAPI query_monitor(void *arg)
{
    MONITORINFO info = { .cbSize = sizeof(info) };
    POINT origin = {0, 0};
    LONG width, height;

    if (!GetMonitorInfoW(MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY), &info)) return 1;
    width = info.rcWork.right - info.rcWork.left;
    height = info.rcWork.bottom - info.rcWork.top;
    printf("monitor %ldx%ld, work %ldx%ld, dpi %u\n", info.rcMonitor.right, info.rcMonitor.bottom,
           width, height, GetDpiForSystem());
    return GetDpiForSystem() != 192 || !width || !height ||
           (width * 2 <= info.rcMonitor.right && height * 2 <= info.rcMonitor.bottom);
}

int main(void)
{
    HKEY driver, initial, display;
    HANDLE changed, thread;
    WCHAR name[64];
    DWORD len = ARRAYSIZE(name), code;

    if (!SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)) return 1;
    if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, L"Software\\Wine\\Mac Driver", 0, NULL, 0,
                        KEY_READ, NULL, &driver, NULL)) return 1;
    if (RegOpenKeyExW(driver, L"Initial Display Mode", 0, KEY_READ, &initial) != ERROR_FILE_NOT_FOUND)
    {
        puts("expected a cold desktop");
        return 1;
    }

    changed = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!changed) return 1;
    thread = CreateThread(NULL, 0, query_monitor, NULL, 0, NULL);
    if (!thread) return 1;
    for (;;)
    {
        if (RegNotifyChangeKeyValue(driver, TRUE, REG_NOTIFY_CHANGE_NAME, changed, TRUE)) return 1;
        if (!RegOpenKeyExW(driver, L"Initial Display Mode", 0, KEY_READ, &initial)) break;
        if (WaitForSingleObject(changed, 15000) != WAIT_OBJECT_0) return 1;
    }
    /* PixelEncoding is written last for each display. */
    if (RegEnumKeyExW(initial, 0, name, &len, NULL, NULL, NULL, NULL) ||
        RegOpenKeyExW(initial, name, 0, KEY_READ, &display) ||
        RegQueryValueExW(display, L"PixelEncoding", NULL, NULL, NULL, NULL))
    {
        puts("initial display mode visible before it was complete");
        return 1;
    }
    if (WaitForSingleObject(thread, 15000) != WAIT_OBJECT_0 || !GetExitCodeThread(thread, &code) || code)
        return 1;
    puts("retina-start: ok");
    return 0;
}
