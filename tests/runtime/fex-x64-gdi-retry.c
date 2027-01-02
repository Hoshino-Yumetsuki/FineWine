/* SPDX-License-Identifier: LGPL-2.1-or-later */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>
#include <string.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "gdi-retry:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

enum trial { SAME_SIZE, CLEAN_RESIZE, STALE_RESIZE, PAINTED_RESIZE };

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_ERASEBKGND) return 1;
    if (msg == WM_PAINT)
    {
        REQUIRE(ValidateRect(hwnd, NULL));
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static void drain(void)
{
    MSG msg;
    while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
    {
        REQUIRE(msg.message != WM_QUIT);
        DispatchMessageA(&msg);
    }
}

static void marker(HWND hwnd, const char *title)
{
    MSG msg;
    REQUIRE(SetWindowTextA(hwnd, title));
    if (!strcmp(title, "release"))
    {
        /* WSD sends RELEASE then CLOSE. A blocking GetMessage can itself flush
         * dirty surfaces. Include QS_PAINT to query the queue without an idle
         * flush, and mark the posted close before removing it. */
        ULONGLONG deadline = GetTickCount64() + 5000;
        while (!(HIWORD(GetQueueStatus(QS_POSTMESSAGE | QS_PAINT)) & QS_POSTMESSAGE))
        {
            REQUIRE(GetTickCount64() < deadline);
            SwitchToThread();
        }
        REQUIRE(SetWindowTextA(hwnd, "ack"));
    }
    REQUIRE(GetMessageA(&msg, hwnd, WM_SYSCOMMAND, WM_SYSCOMMAND) > 0);
    REQUIRE(msg.hwnd == hwnd && msg.message == WM_SYSCOMMAND && msg.wParam == SC_CLOSE);
}

static void paint(HWND hwnd, int brush)
{
    RECT rect;
    HDC dc = GetDC(hwnd);
    REQUIRE(dc && GetClientRect(hwnd, &rect));
    REQUIRE(FillRect(dc, &rect, GetStockObject(brush)));
    REQUIRE(ReleaseDC(hwnd, dc) && GdiFlush());
    drain();
}

static void run(const WNDCLASSA *cls, enum trial test, const char *name)
{
    RECT rect;
    HWND hwnd = CreateWindowExA(WS_EX_NOACTIVATE, cls->lpszClassName, name, WS_POPUP,
                                0, 0, 256, 256, NULL, NULL, cls->hInstance, NULL);
    REQUIRE(hwnd && GetDpiForWindow(hwnd) == 96 && GetModuleHandleA("wineobelisk.drv"));
    ShowWindow(hwnd, SW_SHOWNA);
    drain();
    REQUIRE(GetClientRect(hwnd, &rect) && EqualRect(&rect, &(RECT){0, 0, 256, 256}));
    marker(hwnd, "ready");
    paint(hwnd, BLACK_BRUSH);
    marker(hwnd, "one");
    paint(hwnd, GRAY_BRUSH);
    marker(hwnd, "two");
    if (test != CLEAN_RESIZE)
    {
        paint(hwnd, DKGRAY_BRUSH);
        marker(hwnd, "blocked");
    }
    if (test != SAME_SIZE)
    {
        REQUIRE(SetWindowPos(hwnd, NULL, 0, 0, 512, 256,
                             SWP_NOZORDER | SWP_NOMOVE | SWP_NOACTIVATE | SWP_NOCOPYBITS));
        drain();
        REQUIRE(GetClientRect(hwnd, &rect) && EqualRect(&rect, &(RECT){0, 0, 512, 256}));
        marker(hwnd, "resized");
        if (test == PAINTED_RESIZE) paint(hwnd, LTGRAY_BRUSH);
    }

    marker(hwnd, "release");
    drain();
    marker(hwnd, "drained");
    drain();
    marker(hwnd, "fresh");
    paint(hwnd, WHITE_BRUSH);
    marker(hwnd, "done");
    REQUIRE(DestroyWindow(hwnd));
}

int main(void)
{
    WNDCLASSA cls = {.lpfnWndProc = proc, .lpszClassName = "FWRetry", .hInstance = GetModuleHandleA(NULL)};
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_UNAWARE));
    REQUIRE(RegisterClassA(&cls));
    run(&cls, SAME_SIZE, "FWRetry:same");
    run(&cls, CLEAN_RESIZE, "FWRetry:clean");
    run(&cls, STALE_RESIZE, "FWRetry:stale");
    run(&cls, PAINTED_RESIZE, "FWRetry:painted");
    REQUIRE(UnregisterClassA(cls.lpszClassName, cls.hInstance));
    return 0;
}
