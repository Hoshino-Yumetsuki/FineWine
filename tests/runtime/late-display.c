/* Prints every monitor's current mode once a second, for the number of seconds given (15 by
 * default). Run it in a Retina-mode prefix and attach a display meanwhile, for example with
 * tests/runtime/late-display.m: the new monitor should be listed with its size in pixels. */
#include <windows.h>
#include <stdio.h>

static void report(const char *why)
{
    DISPLAY_DEVICEW dev = { .cb = sizeof(dev) };
    char line[512];
    int n = snprintf(line, sizeof(line), "%lu %s:", GetCurrentProcessId(), why);
    DWORD i;

    for (i = 0; EnumDisplayDevicesW(NULL, i, &dev, 0); i++)
    {
        DEVMODEW mode = { .dmSize = sizeof(mode) };
        if (!(dev.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)) continue;
        if (!EnumDisplaySettingsW(dev.DeviceName, ENUM_CURRENT_SETTINGS, &mode)) continue;
        n += snprintf(line + n, sizeof(line) - n, " %ls=%lux%lu", dev.DeviceName + 4,
                      mode.dmPelsWidth, mode.dmPelsHeight);
    }
    puts(line);
    fflush(stdout);
}

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_DISPLAYCHANGE) report("change");
    if (msg == WM_TIMER) report("tick");
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int main(int argc, char **argv)
{
    WNDCLASSW cls = { .lpfnWndProc = proc, .lpszClassName = L"late-display", .hInstance = GetModuleHandleW(NULL) };
    DWORD end = GetTickCount() + (argc > 1 ? atoi(argv[1]) : 15) * 1000;
    HWND hwnd;
    MSG msg;

    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    RegisterClassW(&cls);
    hwnd = CreateWindowW(L"late-display", L"late-display", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 50, 50, 200, 100, 0, 0, cls.hInstance, 0);
    SetTimer(hwnd, 1, 1000, NULL);
    report("start");
    while (GetTickCount() < end)
    {
        if (MsgWaitForMultipleObjects(0, NULL, FALSE, 200, QS_ALLINPUT) == WAIT_TIMEOUT) continue;
        while (PeekMessageW(&msg, 0, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
    }
    return 0;
}
