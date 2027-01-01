/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 guest for fex-x64-frame-dpi.py's private, windowless WSD only.
 * The Python peer owns the test vectors; this side reports what USER32 saw.
 */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "frame-dpi:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

static const struct awareness {
    char name;
    DPI_AWARENESS_CONTEXT context;
} contexts[] = {
    {'U', DPI_AWARENESS_CONTEXT_UNAWARE},
    {'S', DPI_AWARENESS_CONTEXT_SYSTEM_AWARE},
    {'P', DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2},
};

static HWND armed;
static DPI_AWARENESS_CONTEXT target;
static unsigned changing, changed;
static WINDOWPOS before, after;

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (hwnd == armed && (msg == WM_WINDOWPOSCHANGING || msg == WM_WINDOWPOSCHANGED))
    {
        REQUIRE(AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), target));
        if (msg == WM_WINDOWPOSCHANGING)
        {
            REQUIRE(!changing && !changed);
            before = *(WINDOWPOS *)lp;
            changing++;
        }
        else
        {
            REQUIRE(changing == 1 && !changed);
            after = *(WINDOWPOS *)lp;
            changed++;
        }
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static void frame(HWND hwnd, const char *tag, DPI_AWARENESS_CONTEXT pump)
{
    ULONGLONG deadline = GetTickCount64() + 5000;
    RECT rect;
    MSG msg;

    REQUIRE(SetThreadDpiAwarenessContext(pump));
    changing = changed = 0;
    armed = hwnd;
    /* Arm via WSD_SET_TITLE after creation, never via a mouse or SetWindowPos. */
    REQUIRE(SetWindowTextA(hwnd, tag));
    REQUIRE(AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), pump));
    while (!changed)
    {
        REQUIRE(GetTickCount64() < deadline);
        /* PeekMessage itself can consume the posted private driver message. */
        if (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&msg);
        else if (!changed) MsgWaitForMultipleObjectsEx(0, NULL, 30, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        REQUIRE(AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), pump));
    }
    armed = NULL;
    /* This one monitor runs at system DPI. Ask for an explicit DPI: Wine's
     * same-process GetWindowRect does not scale when PMv2 supplies dpi=0. */
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_SYSTEM_AWARE));
    REQUIRE(GetWindowRect(hwnd, &rect));
    printf("%s %u %d %d %d %d %d %d %d %d %ld %ld %ld %ld\n", tag, before.flags,
           before.x, before.y, before.cx, before.cy, after.x, after.y, after.cx, after.cy,
           rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top);
    fflush(stdout);
}

int main(int argc, char **argv)
{
    WNDCLASSA cls = {.lpfnWndProc = proc, .lpszClassName = "FWFrameDpi"};
    unsigned dpi, i, j;
    REQUIRE(argc == 2 && (!strcmp(argv[1], "96") || !strcmp(argv[1], "192")));
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2));
    dpi = GetDpiForSystem();
    REQUIRE(dpi == (unsigned)atoi(argv[1]));
    REQUIRE(GetSystemMetrics(SM_CXSCREEN) == 2560 && GetSystemMetrics(SM_CYSCREEN) == 1600);
    cls.hInstance = GetModuleHandleA(NULL);
    REQUIRE(RegisterClassA(&cls));
    for (i = 0; i < ARRAYSIZE(contexts); ++i)
    for (j = 0; j < ARRAYSIZE(contexts); ++j)
    {
        char tag[40];
        HWND hwnd;
        unsigned scale = contexts[i].name == 'U' ? dpi / 96 : 1;
        REQUIRE(SetThreadDpiAwarenessContext(contexts[i].context));
        /* Borderless: WSD content and Win32 outer rectangles coincide in physical pixels. */
        hwnd = CreateWindowExA(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, cls.lpszClassName, "FWFrameDpi",
                               WS_POPUP, 80 / scale, 60 / scale, 400 / scale, 240 / scale,
                               NULL, NULL, cls.hInstance, NULL);
        REQUIRE(hwnd && GetDpiForWindow(hwnd) == dpi / scale);
        /* Wine 12 normalizes PMv2 to PMv1 on HWND creation, not on the pump. */
        target = GetWindowDpiAwarenessContext(hwnd);
        REQUIRE(GetAwarenessFromDpiAwarenessContext(target) ==
                GetAwarenessFromDpiAwarenessContext(contexts[i].context));
        REQUIRE(GetModuleHandleA("wineobelisk.drv"));
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        for (int size = 0; size <= 1; ++size)
        {
            snprintf(tag, sizeof(tag), "FWFrame:%c%c:%s", contexts[i].name, contexts[j].name,
                     size ? "size" : "move");
            frame(hwnd, tag, contexts[j].context);
        }
        REQUIRE(DestroyWindow(hwnd));
    }
    printf("FWFrame AMD64 dpi=%u callback-context=ok pump-restored=ok\n", dpi);
    return 0;
}
