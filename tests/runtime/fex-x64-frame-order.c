/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Reproduce a late AppKit placement correction without starting AppKit.
 * The socket peer replies only once the newer SET_FRAME is on the wire. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "frame-order:%d: %s\n", __LINE__, #x); return 1; } } while (0)

static int observe(HWND hwnd, const char *tag, int left, int width)
{
    ULONGLONG end = GetTickCount64() + 5000;
    MSG msg;
    RECT r;
    REQUIRE(SetWindowTextA(hwnd, tag));
    do {
        REQUIRE(GetTickCount64() < end);
        if (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&msg);
        else MsgWaitForMultipleObjectsEx(0, NULL, 10, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        REQUIRE(GetWindowRect(hwnd, &r));
    } while (r.left != left && r.right - r.left != width);
    printf("%s %ld %ld %ld %ld\n", tag, r.left, r.top, r.right - r.left, r.bottom - r.top);
    return 0;
}

int main(int argc, char **argv)
{
    WNDCLASSA cls = { .lpfnWndProc = DefWindowProcA, .lpszClassName = "FrameOrder", .hInstance = GetModuleHandleA(NULL) };
    REQUIRE(argc == 2 && SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    REQUIRE(GetDpiForSystem() == (unsigned)atoi(argv[1]));
    REQUIRE(RegisterClassA(&cls));
    for (int i = 0; i < 2; ++i)
    {
        HWND w = CreateWindowExA(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, cls.lpszClassName, "FWOrder", WS_POPUP,
                                 80, 60, 400, 240, NULL, NULL, cls.hInstance, NULL);
        REQUIRE(w);
        ShowWindow(w, SW_SHOWNOACTIVATE);
        if (!i)
        {
            REQUIRE(SetWindowPos(w, NULL, 0, 0, 606, 334, SWP_NOMOVE | SWP_NOACTIVATE | SWP_NOZORDER));
            REQUIRE(!observe(w, "late-move", 94, -1));
            REQUIRE(!observe(w, "new-after-size", 160, -1));
        }
        else
        {
            REQUIRE(SetWindowPos(w, NULL, 234, 152, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER));
            REQUIRE(!observe(w, "late-size", -1, 420));
            REQUIRE(!observe(w, "new-after-move", 160, -1));
        }
        REQUIRE(DestroyWindow(w));
    }
    return 0;
}
