/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 Wine/X11 smoke test. Link with -lgdi32 -luser32.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

static const COLORREF colors[] = { RGB(40, 180, 130), RGB(152, 74, 200) };

static LRESULT CALLBACK window_proc(HWND window, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_PAINT)
    {
        PAINTSTRUCT paint;
        HDC dc = BeginPaint(window, &paint);
        int i;
        for (i = 0; i < 2; ++i)
        {
            RECT rect = { i * 100, 0, (i + 1) * 100, 80 };
            SetDCBrushColor(dc, colors[i]);
            FillRect(dc, &rect, GetStockObject(DC_BRUSH));
        }
        EndPaint(window, &paint);
        return 0;
    }
    return DefWindowProcW(window, msg, wp, lp);
}

int main(void)
{
    WNDCLASSW cls = {0};
    DEVMODEW mode = {0};
    POINT origin = {0};
    HWND window;
    HDC screen;
    MSG msg;
    int width, height, i, ok = 0;

    SetProcessDPIAware();
    width = GetSystemMetrics(SM_CXSCREEN);
    height = GetSystemMetrics(SM_CYSCREEN);
    mode.dmSize = sizeof(mode);
    if (!EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &mode) || width < 640 || height < 480 ||
        mode.dmPelsWidth != (DWORD)width || mode.dmPelsHeight != (DWORD)height || mode.dmBitsPerPel < 24)
        goto done;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = L"FineWineX11Probe";
    if (!RegisterClassW(&cls)) goto done;
    window = CreateWindowW(cls.lpszClassName, L"FineWine X11", WS_OVERLAPPEDWINDOW,
                           64, 64, 300, 180, NULL, NULL, cls.hInstance, NULL);
    if (!window) goto done;
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);
    /* Read the desktop, not just the backing bitmap of a possibly hidden window. */
    for (i = 0; i < 100 && IsWindowVisible(window); ++i)
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        origin.x = origin.y = 0;
        if (!ClientToScreen(window, &origin) || !(screen = GetDC(NULL))) break;
        ok = GetModuleHandleW(L"winex11.drv") &&
             GetPixel(screen, origin.x + 50, origin.y + 40) == colors[0] &&
             GetPixel(screen, origin.x + 150, origin.y + 40) == colors[1];
        ReleaseDC(NULL, screen);
        if (ok) break;
        Sleep(20);
    }
    DestroyWindow(window);
done:
    fprintf(stderr, "fex-x64-window: display=%dx%d bpp=%lu\n", width, height, mode.dmBitsPerPel);
    puts(ok ? "fex-x64-window: PASS" : "fex-x64-window: FAIL");
    return !ok;
}
