/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Isolated WSD fixture only. --local expects the guest clipboard; --retry
 * holds it until the first Ctrl+V is refused, then waits for a second gesture.
 * The standard EDIT handles the shortcut and reads the clipboard itself.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

static const WCHAR imported[] = L"FineWine \u4e2d\U0001f9ea\r\npaste";
static const WCHAR local[] = L"FineWine guest-only sentinel";
enum { EDIT_ID = 1, TIMEOUT_MS = 15000 };
static BOOL changed;

static BOOL prime_clipboard(HWND window)
{
    HGLOBAL data = GlobalAlloc(GMEM_MOVEABLE, sizeof(local));
    WCHAR *text;
    BOOL ok = FALSE;

    if (!data) return FALSE;
    if ((text = GlobalLock(data)))
    {
        memcpy(text, local, sizeof(local));
        GlobalUnlock(data);
        if (OpenClipboard(window))
        {
            ok = EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, data);
            CloseClipboard();
        }
    }
    if (!ok) GlobalFree(data);
    return ok;
}

static LRESULT CALLBACK window_proc(HWND window, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_SETFOCUS) SetFocus(GetDlgItem(window, EDIT_ID));
    if (msg == WM_COMMAND && LOWORD(wp) == EDIT_ID && HIWORD(wp) == EN_CHANGE) changed = TRUE;
    if (msg == WM_DESTROY) PostQuitMessage(0);
    return DefWindowProcW(window, msg, wp, lp);
}

static int observe(HWND window, HWND edit, const WCHAR *expected, BOOL retry)
{
    DWORD start = GetTickCount();
    BOOL ctrl_v = FALSE;
    MSG msg;

    if (!SetTimer(window, 1, TIMEOUT_MS, NULL)) return 2;
    puts("fex-gesture-paste: ready");
    fflush(stdout);
    while (GetTickCount() - start < TIMEOUT_MS)
    {
        if (GetMessageW(&msg, NULL, 0, 0) <= 0) return 3;
        if (msg.hwnd == window && msg.message == WM_TIMER && msg.wParam == 1) break;
        if (retry && msg.hwnd == edit)
        {
            if (msg.message == WM_KEYDOWN && msg.wParam == 'V') return 8;
            if (msg.message == WM_KEYUP && msg.wParam == VK_CONTROL)
            {
                if (!CloseClipboard() || !SetWindowTextW(window, L"FineWine Gesture Retry")) return 9;
                retry = FALSE;
            }
        }
        if (msg.hwnd == edit && msg.message == WM_KEYDOWN && msg.wParam == 'V' &&
            GetFocus() == edit && (GetKeyState(VK_CONTROL) & 0x8000)) ctrl_v = TRUE;
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
        if (changed)
        {
            /* One spare unit prevents a truncated prefix from passing. */
            WCHAR text[max(ARRAYSIZE(imported), ARRAYSIZE(local)) + 1];
            if (!ctrl_v) return 4;
            if (!GetWindowTextW(edit, text, ARRAYSIZE(text)) || wcscmp(text, expected)) return 5;
            return 0;
        }
    }
    return ctrl_v ? 6 : 7;
}

int main(int argc, char **argv)
{
    WNDCLASSW cls = {0};
    HWND window = NULL, edit;
    int result = 2;

    BOOL retry = argc == 2 && !strcmp(argv[1], "--retry");
    if (argc > 2 || (argc == 2 && !retry && strcmp(argv[1], "--local"))) goto done;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = L"FineWineGesturePaste";
    if (!RegisterClassW(&cls)) goto done;
    window = CreateWindowW(cls.lpszClassName, L"FineWine Gesture Paste", WS_OVERLAPPEDWINDOW,
                           64, 64, 400, 180, NULL, NULL, cls.hInstance, NULL);
    if (!window || !GetModuleHandleW(L"wineobelisk.drv")) goto done;
    edit = CreateWindowW(L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_BORDER | ES_MULTILINE | ES_AUTOVSCROLL,
                         8, 8, 350, 100, window, (HMENU)EDIT_ID, cls.hInstance, NULL);
    if (!edit || !prime_clipboard(window)) goto done;
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);
    SetFocus(edit);
    if (GetFocus() != edit) goto done;
    if (retry && !OpenClipboard(window)) goto done;
    result = observe(window, edit, argc == 2 && !retry ? local : imported, retry);
done:
    if (window && IsWindow(window)) DestroyWindow(window);
    if (result) printf("fex-gesture-paste: FAIL code=%d\n", result);
    else puts("fex-gesture-paste: PASS");
    return result;
}
