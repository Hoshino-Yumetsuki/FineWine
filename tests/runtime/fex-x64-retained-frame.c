/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Only for the socket-only WSD fixture with Wine's EmulateModeset enabled. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "retained-frame:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

static unsigned int changes;

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    switch (msg)
    {
    case WM_DISPLAYCHANGE:
        REQUIRE(wp == 32 && LOWORD(lp) == 1280 && HIWORD(lp) == 800);
        ++changes;
        return 0;
    case WM_PAINT:
        /* A display change invalidates the window. Validate without drawing. */
        REQUIRE(RedrawWindow(hwnd, NULL, NULL, RDW_VALIDATE | RDW_NOERASE | RDW_NOFRAME));
        return 0;
    case WM_NCPAINT: return 0;
    case WM_ERASEBKGND: return 1;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

/* Empty PeekMessage flushes Wine's dirty surfaces. The peer acknowledges each
 * title with SC_CLOSE after releasing all preceding buffers. Consume it here. */
static void checkpoint(HWND hwnd, const char *title)
{
    BOOL sent = FALSE;
    MSG msg;
    for (;;)
    {
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
        {
            REQUIRE(msg.message != WM_QUIT);
            if (sent && msg.hwnd == hwnd && msg.message == WM_SYSCOMMAND && msg.wParam == SC_CLOSE) return;
            DispatchMessageA(&msg);
        }
        if (!sent) REQUIRE(SetWindowTextA(hwnd, title));
        sent = TRUE;
        REQUIRE(MsgWaitForMultipleObjectsEx(0, NULL, 5000, QS_ALLINPUT, MWMO_INPUTAVAILABLE) == WAIT_OBJECT_0);
    }
}

static void refresh(HWND hwnd, const char *title)
{
    REQUIRE(SetWindowPos(hwnd, NULL, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                         SWP_NOACTIVATE | SWP_NOREDRAW | SWP_NOCOPYBITS | SWP_NOSENDCHANGING));
    checkpoint(hwnd, title);
}

int main(void)
{
    WNDCLASSA cls = {.lpfnWndProc = proc, .lpszClassName = "FWRetained", .hInstance = GetModuleHandleA(NULL)};
    DEVMODEW mode = {.dmSize = sizeof(mode), .dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_BITSPERPEL,
                     .dmPelsWidth = 1280, .dmPelsHeight = 800, .dmBitsPerPel = 32};
    char emulate[2];
    DWORD len = sizeof(emulate);
    DWORD_PTR result;
    RECT rect;
    REQUIRE(RegGetValueA(HKEY_CURRENT_USER, "Software\\Wine\\X11 Driver", "EmulateModeset", RRF_RT_REG_SZ,
                         NULL, emulate, &len) == ERROR_SUCCESS && emulate[0] == 'Y');
    REQUIRE(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_UNAWARE));
    REQUIRE(GetSystemMetrics(SM_CXSCREEN) == 1280 && GetSystemMetrics(SM_CYSCREEN) == 800);
    REQUIRE(RegisterClassA(&cls));
    HWND hwnd = CreateWindowExA(WS_EX_NOACTIVATE, cls.lpszClassName, "FWRetained", WS_POPUP,
                                64, 64, 256, 128, NULL, NULL, cls.hInstance, NULL);
    REQUIRE(hwnd && GetDpiForWindow(hwnd) == 96 && GetModuleHandleA("wineobelisk.drv"));
    ShowWindow(hwnd, SW_SHOWNA);
    REQUIRE(UpdateWindow(hwnd));
    checkpoint(hwnd, "ready");
    HDC dc = GetDC(hwnd);
    REQUIRE(dc && PatBlt(dc, 0, 0, 256, 128, BLACKNESS));
    REQUIRE(ReleaseDC(hwnd, dc) && GdiFlush());
    checkpoint(hwnd, "base");
    refresh(hwnd, "control");
    REQUIRE(!changes);

    /* Halve the emulated mode, not the physical screen or the logical window. */
    REQUIRE(ChangeDisplaySettingsExW(NULL, &mode, NULL, 0, NULL) == DISP_CHANGE_SUCCESSFUL);
    REQUIRE(SendMessageTimeoutA(GetDesktopWindow(), WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 5000, &result));
    REQUIRE(GetSystemMetrics(SM_CXSCREEN) == 640 && GetSystemMetrics(SM_CYSCREEN) == 400);
    refresh(hwnd, "untouched");
    REQUIRE(changes == 1 && GetClientRect(hwnd, &rect) && EqualRect(&rect, &(RECT){0, 0, 256, 128}));
    refresh(hwnd, "repeat");
    dc = GetDC(hwnd);
    REQUIRE(dc && GetPixel(dc, 255, 127) == RGB(0, 0, 0));
    REQUIRE(FillRect(dc, &(RECT){32, 16, 64, 48}, GetStockObject(GRAY_BRUSH)));
    REQUIRE(ReleaseDC(hwnd, dc) && GdiFlush());
    checkpoint(hwnd, "partial");
    REQUIRE(DestroyWindow(hwnd) && UnregisterClassA(cls.lpszClassName, cls.hInstance));
    mode.dmPelsWidth = 2560;
    mode.dmPelsHeight = 1600;
    REQUIRE(ChangeDisplaySettingsExW(NULL, &mode, NULL, 0, NULL) == DISP_CHANGE_SUCCESSFUL);
    return 0;
}
