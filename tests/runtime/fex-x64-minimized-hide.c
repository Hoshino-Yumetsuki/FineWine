/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Exercise Wine's real show/minimize transitions. The socket peer checks WSD order. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#include <stdio.h>

static const char class_name[] = "FWMinHide";

enum scenario { POPUP_HIDE, POPUP_RESTORE, DOCK_HIDE };

static BOOL show(HWND hwnd, const char *title, int command, BOOL visible, BOOL iconic)
{
    ShowWindow(hwnd, command);
    BOOL actual_visible = !!IsWindowVisible(hwnd);
    BOOL actual_iconic = !!IsIconic(hwnd);
    if (actual_visible == visible && actual_iconic == iconic) return TRUE;

    fprintf(stderr, "%s: ShowWindow(%d): visible=%d iconic=%d, expected %d/%d\n",
            title, command, actual_visible, actual_iconic, visible, iconic);
    return FALSE;
}

static BOOL run_case(HINSTANCE instance, const char *title, enum scenario scenario)
{
    DWORD style = scenario == DOCK_HIDE ? WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX : WS_POPUP;
    HWND hwnd = CreateWindowExA(WS_EX_NOACTIVATE, class_name, title, style,
                                80, 80, 320, 180, NULL, NULL, instance, NULL);
    BOOL ok = FALSE;
    if (!hwnd)
    {
        fprintf(stderr, "%s: CreateWindowExA failed: %lu\n", title, GetLastError());
        return FALSE;
    }

    DWORD frame = GetWindowLongA(hwnd, GWL_STYLE) & (WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX);
    if (frame != style || IsWindowVisible(hwnd) || IsIconic(hwnd))
    {
        fprintf(stderr, "%s: unexpected initial state, frame=%#lx\n", title, frame);
        goto done;
    }
    if (!show(hwnd, title, SW_SHOWNA, TRUE, FALSE)) goto done;
    if (!show(hwnd, title, SW_SHOWMINNOACTIVE, TRUE, TRUE)) goto done;
    if (scenario == POPUP_RESTORE && !show(hwnd, title, SW_SHOWNOACTIVATE, TRUE, FALSE)) goto done;

    /* Hiding a minimized window clears visibility, not its Win32 iconic state. */
    if (!show(hwnd, title, SW_HIDE, FALSE, scenario != POPUP_RESTORE)) goto done;
    if (scenario == POPUP_HIDE && !show(hwnd, title, SW_SHOWNOACTIVATE, TRUE, FALSE)) goto done;
    ok = TRUE;

done:
    if (!DestroyWindow(hwnd))
    {
        fprintf(stderr, "%s: DestroyWindow failed: %lu\n", title, GetLastError());
        return FALSE;
    }
    if (ok) printf("%s PASS\n", title);
    return ok;
}

int main(void)
{
    WNDCLASSA wc = {0};
    wc.lpfnWndProc = DefWindowProcA;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = class_name;
    if (!RegisterClassA(&wc))
    {
        fprintf(stderr, "RegisterClassA failed: %lu\n", GetLastError());
        return 1;
    }

    _setmode(_fileno(stdout), _O_BINARY);
    BOOL ok = run_case(wc.hInstance, "FWMinHide:popup", POPUP_HIDE) &&
              run_case(wc.hInstance, "FWMinHide:restore", POPUP_RESTORE) &&
              run_case(wc.hInstance, "FWMinHide:dock", DOCK_HIDE);
    if (!UnregisterClassA(class_name, wc.hInstance))
    {
        fprintf(stderr, "UnregisterClassA failed: %lu\n", GetLastError());
        return 1;
    }
    return ok ? 0 : 1;
}
