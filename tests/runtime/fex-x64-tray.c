/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 Shell_NotifyIconW probe. Only fex-x64-tray.py can attest to the
 * native status items and the ordinary window on the macOS side.
 */
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
#include <wchar.h>

#if !defined(__x86_64__) || !defined(_WIN64)
#error Build this probe for AMD64
#endif

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "tray: failed line %d error=%lu\n", __LINE__, GetLastError()); \
                                   return 1; } } while (0)

static HWND shell, control;
static ULONG slot;

/* Phase boundaries and WSD receipts share stderr. One write per boundary,
 * before the request, so even the synchronous ADD receipt is inside it. */
static BOOL begin(const char *name)
{
    char text[80];
    DWORD written = 0;
    int n = snprintf(text, sizeof(text), "\nfex-x64-tray: phase=%s\n", name);
    return n > 0 && (size_t)n < sizeof(text) &&
           WriteFile(GetStdHandle(STD_ERROR_HANDLE), text, n, &written, NULL) && written == (DWORD)n;
}

static void pump(void)
{
    MSG msg;
    MsgWaitForMultipleObjects(0, NULL, FALSE, 20, QS_ALLINPUT);
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
}

/* Missing Explorer is not evidence of a hidden tray. Keep checking throughout
 * each phase, including while two entries coexist and while cleanup runs. */
static BOOL observe(const char *name, DWORD ms)
{
    DWORD start = GetTickCount();
    do {
        BOOL hidden = IsWindow(shell) && FindWindowW(L"Shell_TrayWnd", NULL) == shell && !IsWindowVisible(shell);
        BOOL visible = IsWindowVisible(control) && !IsIconic(control) && GetWindowTextLengthW(control) > 0 &&
                       HandleToULong(GetPropW(control, L"__wine_obelisk_window")) == slot;
        if (!hidden || !visible) {
            fprintf(stderr, "tray: %s shell-hidden=%d control-visible=%d\n", name, hidden, visible);
            return FALSE;
        }
        pump();
    } while (GetTickCount() - start < ms);
    printf("tray: %s shell-hidden=1 control-visible=1\n", name);
    return TRUE;
}

static BOOL notify(const char *name, DWORD operation, NOTIFYICONDATAW *icon, UINT flags)
{
    icon->uFlags = flags;
    return begin(name) && Shell_NotifyIconW(operation, icon) && observe(name, 400);
}

int wmain(void)
{
    WNDCLASSW wc = {0};
    NOTIFYICONDATAW a = {0}, b = {0};
    WCHAR title[64];
    DWORD start, units = GetDialogBaseUnits();
    RECT bounds = {0, 0, LOWORD(units) * 20, HIWORD(units) * 3};
    const DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU;
    const UINT add = NIF_ICON | NIF_TIP | NIF_MESSAGE;

    setvbuf(stdout, NULL, _IONBF, 0);
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpfnWndProc = DefWindowProcW;
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.lpszClassName = L"FineWineTrayProbe";
    CHECK(RegisterClassW(&wc));
    /* Real top-level owners (not HWND_MESSAGE) exercise Explorer's WM_DESTROY
     * cleanup. Neither is the independent, normally captioned control. */
    a.cbSize = b.cbSize = sizeof(a);
    a.uID = b.uID = 7;
    a.uCallbackMessage = b.uCallbackMessage = WM_APP + 1;
    a.hWnd = CreateWindowW(wc.lpszClassName, NULL, WS_POPUP, 0, 0, 0, 0, NULL, NULL, wc.hInstance, NULL);
    b.hWnd = CreateWindowW(wc.lpszClassName, NULL, WS_POPUP, 0, 0, 0, 0, NULL, NULL, wc.hInstance, NULL);
    CHECK(a.hWnd && b.hWnd && a.hWnd != b.hWnd);
    a.hIcon = LoadIconW(NULL, IDI_INFORMATION);
    b.hIcon = LoadIconW(NULL, IDI_WARNING);
    CHECK(a.hIcon && b.hIcon);
    lstrcpyW(a.szTip, L"First item");
    lstrcpyW(b.szTip, L"Second item");

    CHECK(begin("control"));
    CHECK(swprintf(title, ARRAYSIZE(title), L"Control %lu", GetCurrentProcessId()) > 0);
    CHECK(AdjustWindowRect(&bounds, style, FALSE));
    control = CreateWindowW(wc.lpszClassName, title, style, CW_USEDEFAULT, CW_USEDEFAULT,
                            bounds.right - bounds.left, bounds.bottom - bounds.top, NULL, NULL, wc.hInstance, NULL);
    CHECK(control);
    ShowWindow(control, SW_SHOWNOACTIVATE);
    UpdateWindow(control);
    start = GetTickCount();
    do {
        pump();
        shell = FindWindowW(L"Shell_TrayWnd", NULL);
        slot = HandleToULong(GetPropW(control, L"__wine_obelisk_window"));
    } while ((!shell || !slot) && GetTickCount() - start < 5000);
    CHECK(shell && slot && GetModuleHandleW(L"wineobelisk.drv"));
    printf("tray: shell=%lu control=%lu slot=%lu a=%lu/%u b=%lu/%u\n", HandleToULong(shell), HandleToULong(control),
           slot, HandleToULong(a.hWnd), a.uID, HandleToULong(b.hWnd), b.uID);
    CHECK(observe("control", 150));

    CHECK(notify("add-a", NIM_ADD, &a, add));
    a.uVersion = NOTIFYICON_VERSION_4;
    CHECK(notify("version-a", NIM_SETVERSION, &a, 0));
    a.hIcon = LoadIconW(NULL, IDI_QUESTION);
    lstrcpyW(a.szTip, L"Updated item");
    CHECK(a.hIcon && notify("modify-a", NIM_MODIFY, &a, NIF_ICON | NIF_TIP));
    a.dwStateMask = a.dwState = NIS_HIDDEN;
    CHECK(notify("hide-a", NIM_MODIFY, &a, NIF_STATE));
    lstrcpyW(a.szTip, L"Updated while hidden");
    CHECK(notify("hidden-tip-a", NIM_MODIFY, &a, NIF_TIP));
    a.dwState = 0;
    CHECK(notify("show-a", NIM_MODIFY, &a, NIF_STATE));

    CHECK(notify("add-b", NIM_ADD, &b, add));
    b.uVersion = NOTIFYICON_VERSION_4;
    CHECK(notify("version-b", NIM_SETVERSION, &b, 0));
    CHECK(notify("delete-a", NIM_DELETE, &a, 0));
    lstrcpyW(b.szTip, L"Surviving item");
    CHECK(notify("modify-b", NIM_MODIFY, &b, NIF_TIP));

    /* No NIM_DELETE for B. Its status item must disappear before this process
     * or the control window exits, not at WSD connection teardown. */
    CHECK(begin("destroy-b") && DestroyWindow(b.hWnd) && !IsWindow(b.hWnd));
    CHECK(observe("destroy-b", 1500));
    CHECK(begin("close") && DestroyWindow(a.hWnd) && DestroyWindow(control));
    puts("fex-x64-tray: PASS (Win32 only)");
    return 0;
}
