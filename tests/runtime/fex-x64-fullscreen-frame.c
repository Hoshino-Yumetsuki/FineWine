/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Compare USER32 rectangles and presented GDI buffers with the socket-only WSD peer. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "fullscreen-frame:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

static const struct frame {
    int x, y, width, height;
} original = {80, 60, 400, 240}, screen = {0, 0, 2560, 1600}, changed = {239, 155, 607, 335};

static void report(HWND hwnd, const char *title)
{
    RECT rect;
    HDC dc;
    MSG msg;
    REQUIRE(IsWindowVisible(hwnd) && !IsIconic(hwnd) && GetActiveWindow() != hwnd);
    REQUIRE(GetWindowRect(hwnd, &rect));

    /* Mark this draw separately from any repaint caused by changing size.
     * An idle wait flushes Wine's dirty window surfaces, unlike GdiFlush. */
    REQUIRE(SetWindowTextA(hwnd, "FWFullscreen:draw"));
    REQUIRE((dc = GetDC(hwnd)) != NULL);
    REQUIRE(PatBlt(dc, 0, 0, rect.right - rect.left, rect.bottom - rect.top, WHITENESS));
    REQUIRE(ReleaseDC(hwnd, dc));
    while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
    {
        REQUIRE(msg.message != WM_QUIT);
        DispatchMessageA(&msg);
    }
    REQUIRE(MsgWaitForMultipleObjectsEx(0, NULL, 0, QS_ALLINPUT, MWMO_INPUTAVAILABLE) != WAIT_FAILED);
    REQUIRE(SetWindowTextA(hwnd, "FWFullscreen:done"));
    printf("%s %ld %ld %ld %ld\n", title, rect.left, rect.top,
           rect.right - rect.left, rect.bottom - rect.top);
}

static void place(HWND hwnd, const char *title, const struct frame *frame)
{
    REQUIRE(SetWindowPos(hwnd, NULL, frame->x, frame->y, frame->width, frame->height,
                         SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOOWNERZORDER));
    report(hwnd, title);
}

static void run_case(const WNDCLASSA *cls, const char *title, BOOL fullscreen, const struct frame *end)
{
    HWND hwnd = CreateWindowExA(WS_EX_NOACTIVATE, cls->lpszClassName, title, WS_POPUP,
                                original.x, original.y, original.width, original.height,
                                NULL, NULL, cls->hInstance, NULL);
    REQUIRE(hwnd && GetDpiForWindow(hwnd) == GetDpiForSystem());
    REQUIRE(GetAwarenessFromDpiAwarenessContext(GetWindowDpiAwarenessContext(hwnd)) == DPI_AWARENESS_PER_MONITOR_AWARE);
    REQUIRE(GetModuleHandleA("wineobelisk.drv"));
    ShowWindow(hwnd, SW_SHOWNA);
    report(hwnd, title);
    if (fullscreen) place(hwnd, title, &screen);
    place(hwnd, title, end);
    REQUIRE(DestroyWindow(hwnd));
}

int main(int argc, char **argv)
{
    WNDCLASSA cls = {.lpfnWndProc = DefWindowProcA, .lpszClassName = "FWFullscreen"};
    REQUIRE(argc == 2);
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    REQUIRE(GetDpiForSystem() == (UINT)atoi(argv[1]));
    REQUIRE(GetSystemMetrics(SM_CXSCREEN) == screen.width && GetSystemMetrics(SM_CYSCREEN) == screen.height);
    cls.hInstance = GetModuleHandleA(NULL);
    REQUIRE(RegisterClassA(&cls));
    run_case(&cls, "FWFullscreen:direct", FALSE, &changed);
    run_case(&cls, "FWFullscreen:same", TRUE, &original);
    run_case(&cls, "FWFullscreen:changed", TRUE, &changed);
    REQUIRE(UnregisterClassA(cls.lpszClassName, cls.hInstance));
    return 0;
}
