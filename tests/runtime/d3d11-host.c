/* A layered host like an embedded browser's. The DXMT child in d3d11-window.c
 * belongs to a different process. */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include "d3d11-layered.h"

int main(void)
{
    MSG msg;
    HWND hwnd = create_layered_host();
    if (!hwnd) return 1;
    if (!SetTimer(hwnd, 1, 30000, NULL)) return 1;
    while (GetMessageA(&msg, NULL, 0, 0) > 0)
    {
        if (msg.message == WM_TIMER || msg.message == WM_CLOSE) break;
        DispatchMessageA(&msg);
    }
    DestroyWindow(hwnd);
    return 0;
}
