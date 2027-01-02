/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Observe the guest's own input queue without a desktop or host mouse. */
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "motion:%d: %s\n", __LINE__, #x); return 1; } } while (0)

static struct { int moves, raw, dx, dy, down, up; } observed;
static BOOL received, failed;

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_SYSCOMMAND && (wp & 0xfff0) == SC_CLOSE)
    {
        /* Posted by the WSD reader after all events in this phase. Don't close. */
        received = TRUE;
        return 0;
    }
    if (msg == WM_MOUSEMOVE) observed.moves++;
    if (msg == WM_LBUTTONDOWN) observed.down++;
    if (msg == WM_LBUTTONUP) observed.up++;
    if (msg == WM_INPUT)
    {
        RAWINPUT ri;
        UINT size = sizeof(ri);
        if (GetRawInputData((HRAWINPUT)lp, RID_INPUT, &ri, &size, sizeof(RAWINPUTHEADER)) == (UINT)-1)
            failed = TRUE;
        else if (ri.header.dwType == RIM_TYPEMOUSE && (ri.data.mouse.lLastX || ri.data.mouse.lLastY))
        {
            observed.raw++;
            observed.dx += ri.data.mouse.lLastX;
            observed.dy += ri.data.mouse.lLastY;
        }
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void pump(DWORD ms, BOOL wait_for_reader)
{
    ULONGLONG end = GetTickCount64() + ms;
    MSG msg;
    do
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        if (wait_for_reader && received) return;
        MsgWaitForMultipleObjectsEx(0, NULL, 10, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    } while (GetTickCount64() < end);
}

int main(int argc, char **argv)
{
    const WCHAR *phases[] = {L"free", L"down", L"held", L"up", L"released", L"fraction", L"absolute"};
    WNDCLASSW wc = {.lpfnWndProc = proc, .lpszClassName = L"FWMotion", .hInstance = GetModuleHandleW(NULL)};
    RAWINPUTDEVICE rid = {1, 2, RIDEV_INPUTSINK, NULL};
    RECT clip = {96, 96, 736, 576};
    HWND hwnd;
    REQUIRE(argc == 1 || (argc == 2 && !strcmp(argv[1], "no-legacy")));
    if (argc == 2) rid.dwFlags |= RIDEV_NOLEGACY;
    REQUIRE(RegisterClassW(&wc));
    hwnd = CreateWindowExW(WS_EX_APPWINDOW, wc.lpszClassName, L"FWMotion", WS_POPUP | WS_VISIBLE,
                           96, 96, 640, 480, NULL, NULL, wc.hInstance, NULL);
    REQUIRE(hwnd);
    SetForegroundWindow(hwnd);
    SetFocus(hwnd);
    pump(120, FALSE);
    rid.hwndTarget = hwnd;
    REQUIRE(RegisterRawInputDevices(&rid, 1, sizeof(rid)));
    REQUIRE(SetCursorPos(400, 320) && ClipCursor(&clip));
    ShowCursor(FALSE);
    pump(120, FALSE);
    for (unsigned i = 0; i < ARRAYSIZE(phases); ++i)
    {
        POINT pt;
        if (i == ARRAYSIZE(phases) - 1)
        {
            ShowCursor(TRUE);
            REQUIRE(ClipCursor(NULL));
            pump(120, FALSE);
        }
        received = FALSE;
        ZeroMemory(&observed, sizeof(observed));
        REQUIRE(SetWindowTextW(hwnd, phases[i]));
        pump(6000, TRUE);
        REQUIRE(received && !failed && GetCursorPos(&pt));
        printf("%u %d %d %d %d %d %d %ld %ld\n", i, observed.moves, observed.raw, observed.dx, observed.dy,
               observed.down, observed.up, pt.x, pt.y);
    }
    REQUIRE(DestroyWindow(hwnd));
    return 0;
}
