/* SPDX-License-Identifier: LGPL-2.1-or-later
 * One AMD64 executable, two WSD connections with overlapping slot 1. Link -luser32.
 * Only the owner changes state after the child reports its two popup HWNDs. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static const WCHAR cls[] = L"FineWineOwnerProcess";
static HWND shown, hidden;

static ULONG slot(HWND w) { return HandleToULong(GetPropW(w, L"__wine_obelisk_window")); }

static int child(HWND owner, DWORD parent)
{
    DWORD pid;
    MSG msg;
    if (!GetWindowThreadProcessId(owner, &pid) || pid != parent || pid == GetCurrentProcessId()) return 2;
    DWORD ex = WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
    shown = CreateWindowExW(ex, cls, L"Visible", WS_POPUP, 120, 140, 160, 80, owner, NULL, GetModuleHandleW(NULL), NULL);
    hidden = CreateWindowExW(ex, cls, L"Hidden", WS_POPUP, 300, 140, 120, 60, owner, NULL, GetModuleHandleW(NULL), NULL);
    if (!shown || !hidden) return 3;
    ShowWindow(shown, SW_SHOWNOACTIVATE);
    ShowWindow(hidden, SW_SHOWNOACTIVATE);
    if (!ShowWindow(hidden, SW_HIDE) || slot(shown) != 1 ||
        !PostMessageW(owner, WM_APP, (WPARAM)shown, (LPARAM)hidden)) return 4;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) DispatchMessageW(&msg);
    return !DestroyWindow(hidden) || !DestroyWindow(shown);
}

/* Keep servicing cross-process window messages during startup and teardown. */
static void pump(HWND owner, DWORD ms)
{
    DWORD start = GetTickCount();
    MSG msg;
    do {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
        {
            if (msg.hwnd == owner && msg.message == WM_APP)
            {
                shown = (HWND)msg.wParam;
                hidden = (HWND)msg.lParam;
            }
            else DispatchMessageW(&msg);
        }
        Sleep(10);
    } while (GetTickCount() - start < ms);
}

static BOOL observe(HWND owner, DWORD pid, const char *phase, BOOL minimized)
{
    DWORD a = 0, b = 0;
    pump(owner, 300);
    GetWindowThreadProcessId(shown, &a);
    GetWindowThreadProcessId(hidden, &b);
    BOOL iconic = IsIconic(owner), first = IsWindowVisible(shown), second = IsWindowVisible(hidden);
    printf("%s iconic=%d visible=%d hidden=%d\n", phase, iconic, first, second);
    return a == pid && b == pid && shown != hidden && GetWindow(shown, GW_OWNER) == owner &&
           GetWindow(hidden, GW_OWNER) == owner && IsWindowVisible(owner) && iconic == minimized &&
           first == !minimized && !second;
}

int main(int argc, char **argv)
{
    WNDCLASSW wc = {0};
    STARTUPINFOW si = {0};
    PROCESS_INFORMATION pi = {0};
    WCHAR path[MAX_PATH], line[96];
    DWORD start, code = 1, len;
    BOOL ok = FALSE;
    setvbuf(stdout, NULL, _IONBF, 0);
    SetProcessDPIAware();
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.lpszClassName = cls;
    if (!RegisterClassW(&wc)) return 1;
    if (argc == 4 && !strcmp(argv[1], "--child"))
        return child((HWND)(UINT_PTR)strtoull(argv[2], NULL, 10), strtoul(argv[3], NULL, 10));
    if (argc != 1) return 2;
    HWND owner = CreateWindowW(cls, L"Owner", WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                               80, 80, 400, 240, NULL, NULL, wc.hInstance, NULL);
    if (!owner) return 1;
    ShowWindow(owner, SW_SHOWNOACTIVATE);
    len = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    if (slot(owner) != 1 || !len || len >= ARRAYSIZE(path)) goto done;
    swprintf(line, ARRAYSIZE(line), L"owner.exe --child %llu %lu", (unsigned long long)(UINT_PTR)owner, GetCurrentProcessId());
    si.cb = sizeof(si);
    if (!CreateProcessW(path, line, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) goto done;
    CloseHandle(pi.hThread);
    start = GetTickCount();
    while (!shown && GetTickCount() - start < 15000 && WaitForSingleObject(pi.hProcess, 0) == WAIT_TIMEOUT)
        pump(owner, 10);
    if (shown && hidden)
    {
        printf("parent=%lu child=%lu slots=%lu/%lu\n", GetCurrentProcessId(), pi.dwProcessId, slot(owner), slot(shown));
        ok = observe(owner, pi.dwProcessId, "initial", FALSE);
        ShowWindow(owner, SW_SHOWMINNOACTIVE);
        if (!observe(owner, pi.dwProcessId, "minimized", TRUE)) ok = FALSE;
        ShowWindow(owner, SW_SHOWNOACTIVATE);
        if (!observe(owner, pi.dwProcessId, "restored", FALSE)) ok = FALSE;
    }
    PostThreadMessageW(pi.dwThreadId, WM_QUIT, 0, 0);
    start = GetTickCount();
    while (GetTickCount() - start < 5000 && WaitForSingleObject(pi.hProcess, 0) == WAIT_TIMEOUT) pump(owner, 10);
    if (!GetExitCodeProcess(pi.hProcess, &code) || code) ok = FALSE;
    if (code == STILL_ACTIVE) TerminateProcess(pi.hProcess, 5);
    CloseHandle(pi.hProcess);
done:
    if (!DestroyWindow(owner)) ok = FALSE;
    printf("fex-x64-owner-process: %s child-exit=%lu\n", ok ? "ok" : "FAILED", code);
    return !ok;
}
