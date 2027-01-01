/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Isolated WSD fixture only. --local expects the guest clipboard; --retry
 * holds it until the first Ctrl+V is refused, then waits for a second gesture.
 * --callback transfers focus to the guest owner during WM_DESTROYCLIPBOARD.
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
static HWND owner;
static HANDLE stop_owner;
static LONG armed, callbacks, handoffs, vdown;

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
    if (msg == WM_SETFOCUS)
    {
        HWND edit = GetDlgItem(window, EDIT_ID);
        if (edit) SetFocus(edit);
    }
    if (msg == WM_DESTROYCLIPBOARD && InterlockedCompareExchange(&armed, 0, 0) && window == owner)
    {
        SetForegroundWindow(window);
        SetFocus(window);
        if (GetForegroundWindow() == window && GetFocus() == window) ++handoffs;
        InterlockedIncrement(&callbacks);
        return 0;
    }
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

static BOOL drain_messages(void)
{
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
    {
        if (msg.message == WM_QUIT) return FALSE;
        if ((msg.message == WM_KEYDOWN || msg.message == WM_SYSKEYDOWN) && msg.wParam == 'V')
            InterlockedIncrement(&vdown);
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return TRUE;
}

/* Both GUI threads must service sent messages, including during startup and shutdown. */
static BOOL wait_and_drain(HANDLE event, DWORD timeout)
{
    DWORD start = GetTickCount();
    for (;;)
    {
        DWORD elapsed = GetTickCount() - start, status;
        if (elapsed >= timeout) return FALSE;
        status = MsgWaitForMultipleObjectsEx(1, &event, timeout - elapsed, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (status != WAIT_OBJECT_0 && status != WAIT_OBJECT_0 + 1) return FALSE;
        /* A signaled handle wins over input. Drain even on owner stop and thread exit. */
        if (!drain_messages()) return FALSE;
        if (status == WAIT_OBJECT_0) return TRUE;
    }
}

static DWORD WINAPI owner_thread(void *ready)
{
    HWND window = CreateWindowW(L"FineWineGesturePaste", L"FineWine Guest Owner", WS_OVERLAPPEDWINDOW,
                                500, 64, 260, 140, NULL, NULL, GetModuleHandleW(NULL), NULL);
    BOOL ok = FALSE;
    if (window)
    {
        ShowWindow(window, SW_SHOWNOACTIVATE);
        if (prime_clipboard(window)) owner = window;
    }
    SetEvent(ready);
    if (owner) ok = wait_and_drain(stop_owner, INFINITE);
    if (window) DestroyWindow(window);
    return ok ? 0 : 1;
}

static BOOL has_sentinel(void)
{
    HGLOBAL data = GetClipboardData(CF_UNICODETEXT);
    const WCHAR *text;
    BOOL ok;
    if (!data || GlobalSize(data) < sizeof(local) || !(text = GlobalLock(data))) return FALSE;
    ok = !memcmp(text, local, sizeof(local));
    GlobalUnlock(data);
    return ok;
}

static int observe_callback(HWND window, HWND edit)
{
    HANDLE ready = CreateEventW(NULL, FALSE, FALSE, NULL), thread = NULL;
    DWORD start, exit_code;
    int result = 2;

    stop_owner = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!ready || !stop_owner) goto done;
    thread = CreateThread(NULL, 0, owner_thread, ready, 0, NULL);
    if (!thread || !wait_and_drain(ready, TIMEOUT_MS) || !owner || GetClipboardOwner() != owner) goto done;
    ShowWindow(window, SW_SHOWNORMAL);
    UpdateWindow(window);
    SetForegroundWindow(window);
    SetFocus(edit);
    if (GetForegroundWindow() != window || GetFocus() != edit || changed) goto done;
    InterlockedExchange(&armed, 1);
    if (!SetWindowTextW(window, L"FineWine Gesture Callback")) goto done;
    puts("fex-gesture-paste: ready");
    fflush(stdout);
    result = 33;
    start = GetTickCount();
    for (;;)
    {
        DWORD status;
        BOOL notified;
        if (!drain_messages()) break;
        notified = InterlockedCompareExchange(&callbacks, 0, 0) != 0;
        /* The importer holds the foreground HWND open across WM_DESTROYCLIPBOARD.
         * NULL cannot reopen that HWND, so success after the callback proves release
         * even when the focus switch redirects the rest of the chord. */
        if (notified && OpenClipboard(NULL))
        {
            result = has_sentinel() ? 0 : 31;
            if (!CloseClipboard()) result = 32;
            break;
        }
        if (GetTickCount() - start >= TIMEOUT_MS)
        {
            fprintf(stderr, "fex-gesture-paste: timeout waiting for %s\n",
                    notified ? "clipboard release" : "WM_DESTROYCLIPBOARD");
            result = notified ? 36 : 30;
            break;
        }
        status = MsgWaitForMultipleObjectsEx(1, &thread, 10, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (status != WAIT_TIMEOUT && status != WAIT_OBJECT_0 + 1) break;
    }
done:
    if (thread)
    {
        InterlockedExchange(&armed, 0);
        SetEvent(stop_owner);
        if (!wait_and_drain(thread, TIMEOUT_MS) || !GetExitCodeThread(thread, &exit_code) || exit_code) result = 33;
        CloseHandle(thread);
    }
    if (ready) CloseHandle(ready);
    if (stop_owner) CloseHandle(stop_owner);
    printf("fex-gesture-paste: callback=%ld handoff=%ld vdown=%ld\n", callbacks, handoffs, vdown);
    if (result == 0 || result == 31)
    {
        if (callbacks != 1 || handoffs != 1) return 34;
        if (vdown || changed || !IsWindow(edit) || GetWindowTextLengthW(edit)) return 35;
    }
    return result;
}

int main(int argc, char **argv)
{
    WNDCLASSW cls = {0};
    HWND window = NULL, edit;
    int result = 2;

    BOOL retry = argc == 2 && !strcmp(argv[1], "--retry");
    BOOL callback = argc == 2 && !strcmp(argv[1], "--callback");
    if (argc > 2 || (argc == 2 && !retry && !callback && strcmp(argv[1], "--local"))) goto done;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = L"FineWineGesturePaste";
    if (!RegisterClassW(&cls)) goto done;
    window = CreateWindowW(cls.lpszClassName, callback ? L"FineWine Gesture Setup" : L"FineWine Gesture Paste",
                           WS_OVERLAPPEDWINDOW,
                           64, 64, 400, 180, NULL, NULL, cls.hInstance, NULL);
    if (!window || !GetModuleHandleW(L"wineobelisk.drv")) goto done;
    edit = CreateWindowW(L"EDIT", L"", WS_CHILD | WS_VISIBLE | WS_BORDER | ES_MULTILINE | ES_AUTOVSCROLL,
                         8, 8, 350, 100, window, (HMENU)EDIT_ID, cls.hInstance, NULL);
    if (!edit) goto done;
    if (callback)
    {
        result = observe_callback(window, edit);
        goto done;
    }
    if (!prime_clipboard(window)) goto done;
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
