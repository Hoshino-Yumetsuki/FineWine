/* SPDX-License-Identifier: LGPL-2.1-or-later */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "iconic-restore:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

static const RECT normal = {0, 0, 520, 340};
static BOOL refused;

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    switch (msg)
    {
    case WM_SYSCOMMAND:
        if ((wp & 0xfff0) == SC_RESTORE)
        {
            REQUIRE(!refused && IsIconic(hwnd) && IsWindowVisible(hwnd));
            refused = TRUE;
            return 0;  /* Do not let DefWindowProc restore the window. */
        }
        break;
    case WM_ERASEBKGND:
    case WM_NCACTIVATE: return TRUE;
    case WM_NCPAINT: return 0;
    case WM_PAINT:
        REQUIRE(ValidateRect(hwnd, NULL));
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* Drain to an idle flush. The peer sends SC_CLOSE after all preceding buffer
 * releases and, for one checkpoint only, the host's restore request. */
static void checkpoint(HWND hwnd, const char *title, BOOL restore)
{
    MSG msg;
    while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
    {
        REQUIRE(msg.message != WM_QUIT && msg.message != WM_SYSCOMMAND);
        DispatchMessageA(&msg);
    }
    REQUIRE(SetWindowTextA(hwnd, title));
    if (restore)
    {
        REQUIRE(GetMessageA(&msg, hwnd, WM_SYSCOMMAND, WM_SYSCOMMAND) > 0);
        REQUIRE(msg.hwnd == hwnd && msg.wParam == SC_RESTORE);
        DispatchMessageA(&msg);
        REQUIRE(refused && IsIconic(hwnd));
    }
    REQUIRE(GetMessageA(&msg, hwnd, WM_SYSCOMMAND, WM_SYSCOMMAND) > 0);
    REQUIRE(msg.hwnd == hwnd && msg.wParam == SC_CLOSE);
}

static void paint(HWND hwnd, BOOL iconic, COLORREF color)
{
    RECT outer, rect;
    HBRUSH brush;
    HDC dc;
    REQUIRE(IsWindowVisible(hwnd) && !!IsIconic(hwnd) == iconic && GetDpiForWindow(hwnd) == 96);
    REQUIRE(GetWindowRect(hwnd, &outer));
    LONG width = outer.right - outer.left, height = outer.bottom - outer.top;
    if (iconic)
    {
        /* The iconic client can be empty. Draw in the actual window DC clip. */
        REQUIRE(width == GetSystemMetrics(SM_CXMINIMIZED) && height == GetSystemMetrics(SM_CYMINIMIZED));
        dc = GetWindowDC(hwnd);
        REQUIRE(dc && GetClipBox(dc, &rect) == SIMPLEREGION && !IsRectEmpty(&rect));
        REQUIRE(rect.left >= 0 && rect.top >= 0 && rect.right <= width && rect.bottom <= height);
    }
    else
    {
        REQUIRE(width == normal.right && height == normal.bottom);
        REQUIRE(GetClientRect(hwnd, &rect) && EqualRect(&rect, &normal));
        dc = GetDC(hwnd);
        REQUIRE(dc);
    }
    brush = CreateSolidBrush(color);
    REQUIRE(brush && FillRect(dc, &rect, brush));
    REQUIRE(GetPixel(dc, rect.left, rect.top) == color);
    REQUIRE(ReleaseDC(hwnd, dc) && GdiFlush() && DeleteObject(brush));
}

static void run(const WNDCLASSA *cls, const char *name, BOOL host_restore)
{
    refused = FALSE;
    HWND hwnd = CreateWindowExA(WS_EX_NOACTIVATE, cls->lpszClassName, name, WS_POPUP,
                                0, 0, normal.right, normal.bottom, NULL, NULL, cls->hInstance, NULL);
    REQUIRE(hwnd && GetModuleHandleA("wineobelisk.drv"));
    ShowWindow(hwnd, SW_SHOWNA);
    paint(hwnd, FALSE, RGB(0x16, 0x46, 0x75));
    checkpoint(hwnd, "blue", FALSE);

    REQUIRE(ShowWindow(hwnd, SW_MINIMIZE) && IsIconic(hwnd) && IsWindowVisible(hwnd));
    checkpoint(hwnd, "minimized", host_restore);
    REQUIRE(refused == host_restore && IsIconic(hwnd));
    checkpoint(hwnd, refused ? "refused" : "control", FALSE);
    paint(hwnd, TRUE, RGB(0xe8, 0x50, 0x25));
    REQUIRE(IsIconic(hwnd));
    checkpoint(hwnd, "drawn", FALSE);
    REQUIRE(IsIconic(hwnd));
    checkpoint(hwnd, "allow", FALSE);
    REQUIRE(IsIconic(hwnd) && IsWindowVisible(hwnd) && refused == host_restore);

    REQUIRE(ShowWindow(hwnd, SW_RESTORE) && !IsIconic(hwnd) && IsWindowVisible(hwnd));
    checkpoint(hwnd, "restored", FALSE);
    paint(hwnd, FALSE, RGB(0x15, 0x96, 0x48));
    checkpoint(hwnd, "green", FALSE);
    REQUIRE(!IsIconic(hwnd) && IsWindowVisible(hwnd) && DestroyWindow(hwnd));
}

int main(void)
{
    WNDCLASSA cls = {.lpfnWndProc = proc, .lpszClassName = "FWIconic", .hInstance = GetModuleHandleA(NULL)};
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    REQUIRE(RegisterClassA(&cls));
    run(&cls, "FWIconicDeferred", TRUE);
    run(&cls, "FWIconicControl", FALSE);
    REQUIRE(UnregisterClassA(cls.lpszClassName, cls.hInstance));
    return 0;
}
