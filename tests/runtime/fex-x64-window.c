/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 Wine Obelisk client-area smoke test. Link with -lgdi32 -luser32.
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
    COLORREF left = CLR_INVALID, right = CLR_INVALID;
    HWND window;
    HDC dc;
    MSG msg;
    DWORD start;
    int width, height, visible, obelisk, ok = 0;

    SetProcessDPIAware();
    width = GetSystemMetrics(SM_CXSCREEN);
    height = GetSystemMetrics(SM_CYSCREEN);
    mode.dmSize = sizeof(mode);
    if (!EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &mode) || width < 640 || height < 480 ||
        mode.dmPelsWidth != (DWORD)width || mode.dmPelsHeight != (DWORD)height || mode.dmBitsPerPel < 24)
        goto done;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = L"FineWineObeliskProbe";
    if (!RegisterClassW(&cls)) goto done;
    window = CreateWindowW(cls.lpszClassName, L"FineWine GDI", WS_OVERLAPPEDWINDOW,
                           64, 64, 300, 180, NULL, NULL, cls.hInstance, NULL);
    if (!window) goto done;
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);
    /* Keep dispatching through wsd's independent show+1s diagnostic. */
    start = GetTickCount();
    while (IsWindowVisible(window) && GetTickCount() - start < 1100)
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        Sleep(20);
    }
    obelisk = GetModuleHandleW(L"wineobelisk.drv") != NULL;
    visible = IsWindowVisible(window) && !IsIconic(window);
    if (visible && (dc = GetDC(window)))
    {
        left = GetPixel(dc, 50, 40);
        right = GetPixel(dc, 150, 40);
        ReleaseDC(window, dc);
    }
    fprintf(stderr, "fex-x64-window: wineobelisk.drv=%d visible=%d client COLORREFs=%#lx,%#lx\n",
            obelisk, visible, left, right);
    ok = obelisk && visible && left == colors[0] && right == colors[1];
    DestroyWindow(window);
done:
    fprintf(stderr, "fex-x64-window: display=%dx%d bpp=%lu\n", width, height, mode.dmBitsPerPel);
    puts(ok ? "fex-x64-window: PASS" : "fex-x64-window: FAIL");
    return !ok;
}
