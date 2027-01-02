/* SPDX-License-Identifier: LGPL-2.1-or-later */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "first-paint:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_ERASEBKGND) return 1;
    if (msg == WM_NCPAINT) return 0;
    if (msg == WM_PAINT)
    {
        REQUIRE(ValidateRect(hwnd, NULL));
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* Flush dirty surfaces at idle. WSD acknowledges the title after all releases. */
static void checkpoint(HWND hwnd, const char *title)
{
    MSG msg;
    while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
    {
        REQUIRE(msg.message != WM_QUIT);
        DispatchMessageA(&msg);
    }
    REQUIRE(SetWindowTextA(hwnd, title));
    REQUIRE(GetMessageA(&msg, hwnd, WM_SYSCOMMAND, WM_SYSCOMMAND) > 0 && msg.wParam == SC_CLOSE);
}

static void test_child_move(const WNDCLASSA *cls)
{
    const UINT flags = SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE;
    const COLORREF green = RGB(0x15, 0x96, 0x48);
    const RECT tile = {0, 0, 64, 64};
    RECT bounds;
    HWND parent = CreateWindowExA(WS_EX_NOACTIVATE, cls->lpszClassName, "FWChildMove", WS_POPUP,
                                  0, 0, 256, 256, NULL, NULL, cls->hInstance, NULL);
    REQUIRE(parent && GetDpiForWindow(parent) == 96);
    HWND child = CreateWindowExA(0, cls->lpszClassName, "", WS_CHILD | WS_VISIBLE,
                                 16, 64, 64, 64, parent, NULL, cls->hInstance, NULL);
    REQUIRE(child);
    ShowWindow(parent, SW_SHOWNA);
    REQUIRE(ValidateRect(parent, NULL) && ValidateRect(child, NULL));
    checkpoint(parent, "move-ready");

    REQUIRE(IsWindowVisible(child) && !GetUpdateRect(child, NULL, FALSE));
    REQUIRE(SetWindowPos(child, NULL, 112, 64, 0, 0, flags));
    REQUIRE(GetWindowRect(child, &bounds) && bounds.left == 112 && bounds.top == 64);
    checkpoint(parent, "untouched-move");

    HBRUSH brush = CreateSolidBrush(green);
    HDC dc = GetDC(child);
    REQUIRE(brush && dc && FillRect(dc, &tile, brush));
    REQUIRE(ReleaseDC(child, dc) && GdiFlush() && DeleteObject(brush));
    checkpoint(parent, "painted");
    REQUIRE(SetWindowPos(child, NULL, 16, 64, 0, 0, flags));
    checkpoint(parent, "painted-move");

    /* The parent has no WS_CLIPCHILDREN, so sample the copied tile through its DC. */
    dc = GetDC(parent);
    REQUIRE(dc && GetPixel(dc, 48, 96) == green);
    REQUIRE(ReleaseDC(parent, dc));
    REQUIRE(DestroyWindow(parent));
}

int main(void)
{
    WNDCLASSA cls = {.lpfnWndProc = proc, .lpszClassName = "FWFirstPaint", .hInstance = GetModuleHandleA(NULL)};
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    REQUIRE(RegisterClassA(&cls));
    HWND hwnd = CreateWindowExA(WS_EX_NOACTIVATE | WS_EX_LAYERED, cls.lpszClassName, cls.lpszClassName,
                                WS_POPUP, 0, 0, 256, 256, NULL, NULL, cls.hInstance, NULL);
    REQUIRE(hwnd && GetDpiForWindow(hwnd) == 96 && GetModuleHandleA("wineobelisk.drv"));
    REQUIRE(SetLayeredWindowAttributes(hwnd, RGB(0x19, 0xc4, 0x73), 255, LWA_COLORKEY));
    ShowWindow(hwnd, SW_SHOWNA);
    checkpoint(hwnd, "ready");
    REQUIRE(SetWindowPos(hwnd, NULL, 0, 0, 512, 256,
                         SWP_NOZORDER | SWP_NOMOVE | SWP_NOACTIVATE | SWP_NOCOPYBITS));
    checkpoint(hwnd, "resized");
    /* Copying valid bits must not turn the untouched fill into a draw either. */
    REQUIRE(SetWindowPos(hwnd, NULL, 0, 0, 768, 256, SWP_NOZORDER | SWP_NOMOVE | SWP_NOACTIVATE));
    checkpoint(hwnd, "untouched");

    /* Match the allocation fill deliberately, then key it out without drawing again. */
    HDC dc = GetDC(hwnd);
    REQUIRE(dc && PatBlt(dc, 0, 0, 768, 256, WHITENESS));
    REQUIRE(ReleaseDC(hwnd, dc) && GdiFlush());
    checkpoint(hwnd, "white");
    REQUIRE(SetLayeredWindowAttributes(hwnd, RGB(255, 255, 255), 255, LWA_COLORKEY));
    checkpoint(hwnd, "rekeyed");
    REQUIRE(DestroyWindow(hwnd));
    test_child_move(&cls);
    REQUIRE(UnregisterClassA(cls.lpszClassName, cls.hInstance));
    return 0;
}
