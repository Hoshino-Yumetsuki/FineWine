/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 Win32 owned-popup probe for WSD. Link with -lgdi32 -luser32.
 * No input injection, foreground requests or external window enumeration.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

enum { MAIN, PEER, PIN, MASK, PANEL, COUNT };
static const char *const names[] = { "Probe main", "Peer", "Unowned pin", "Mask", "Test panel" };
static const char class_name[] = "FineWineOwnedProbe";
static HWND windows[COUNT];
static DWORD start;
static unsigned app_switches;
static int errors;

static int role(HWND hwnd)
{
    for (int i = 0; hwnd && i < COUNT; ++i)
        if (windows[i] == hwnd) return i;
    return COUNT;
}

static const char *name(HWND hwnd)
{
    int id = role(hwnd);
    return id != COUNT ? names[id] : hwnd ? "other" : "none";
}

static void stage(const char *text)
{
    SYSTEMTIME now;
    GetLocalTime(&now);
    fprintf(stderr, "fex-x64-owned %02u:%02u:%02u.%03u +%lums: %s\n",
            now.wHour, now.wMinute, now.wSecond, now.wMilliseconds, GetTickCount() - start, text);
}

static BOOL failure(const char *call, DWORD error)
{
    fprintf(stderr, "  %s failed: GetLastError=%lu\n", call, error);
    ++errors;
    return FALSE;
}

static void expect(BOOL ok, int id, const char *condition)
{
    if (ok) return;
    fprintf(stderr, "  MISMATCH %s: %s\n", names[id], condition);
    ++errors;
}

static void fill(HDC dc, RECT r, COLORREF color)
{
    SetDCBrushColor(dc, color);
    FillRect(dc, &r, GetStockObject(DC_BRUSH));
}

static void paint(HWND hwnd, int id)
{
    static const COLORREF colors[] = { RGB(25, 137, 176), RGB(50, 165, 120), RGB(185, 76, 46),
                                       RGB(0, 0, 0), RGB(238, 240, 250) };
    PAINTSTRUCT ps;
    RECT r;
    HDC dc = BeginPaint(hwnd, &ps);
    if (!dc) { failure("BeginPaint", GetLastError()); return; }
    GetClientRect(hwnd, &r);
    fill(dc, r, colors[id]);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    if (id == PANEL)
    {
        /* Painted shapes only: no edit controls or credential input. */
        fill(dc, (RECT){0, 0, 256, 40}, RGB(53, 55, 105));
        fill(dc, (RECT){24, 56, 232, 82}, RGB(206, 212, 229));
        fill(dc, (RECT){24, 92, 232, 118}, RGB(206, 212, 229));
        fill(dc, (RECT){72, 136, 184, 166}, RGB(85, 75, 202));
        r.bottom = 40;
    }
    if (id != MASK) DrawTextA(dc, names[id], -1, &r, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
    EndPaint(hwnd, &ps);
}

static LRESULT CALLBACK window_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    int id = role(hwnd);
    if (id != COUNT) switch (msg)
    {
    case WM_PAINT:
        paint(hwnd, id);
        return 0;
    case WM_ACTIVATEAPP:
        ++app_switches;
        break;
    case WM_ACTIVATE:
        fprintf(stderr, "  +%lums %s WM_ACTIVATE=%u other=%s\n", GetTickCount() - start,
                names[id], LOWORD(wp), name((HWND)lp));
        if (id == MASK || id == PIN) expect(LOWORD(wp) == WA_INACTIVE, id, "unexpected activation");
        break;
    case WM_SHOWWINDOW:
        fprintf(stderr, "  +%lums %s WM_SHOWWINDOW=%d reason=%u\n", GetTickCount() - start,
                names[id], (int)wp, (unsigned)lp);
        break;
    case WM_DESTROY:
        fprintf(stderr, "  +%lums %s WM_DESTROY\n", GetTickCount() - start, names[id]);
        break;
    case WM_CLOSE:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static BOOL create(int id, HWND owner, DWORD ex, int x, int y, int w, int h)
{
    DWORD style = id == MAIN || id == PEER ? WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX : WS_POPUP;
    HWND before = GetActiveWindow();
    HWND hwnd = CreateWindowExA(ex, class_name, names[id], style, x, y, w, h,
                                 owner, NULL, GetModuleHandleA(NULL), NULL);
    if (!hwnd) return failure("CreateWindowExA", GetLastError());
    windows[id] = hwnd;
    fprintf(stderr, "  %s hwnd=%p owner=%s ex=%#lx rect=(%d,%d %dx%d)\n",
            names[id], (void *)hwnd, name(owner), ex, x, y, w, h);
    if (id == MASK && !SetLayeredWindowAttributes(hwnd, 0, 128, LWA_ALPHA))
        return failure("SetLayeredWindowAttributes(128)", GetLastError());
    if (!SetWindowPos(hwnd, ex & WS_EX_TOPMOST ? HWND_TOPMOST : HWND_TOP, 0, 0, 0, 0,
                      SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOMOVE | SWP_NOSIZE))
        return failure("SetWindowPos(show)", GetLastError());
    if (!UpdateWindow(hwnd)) return failure("UpdateWindow", GetLastError());
    if (ex & WS_EX_NOACTIVATE) expect(GetActiveWindow() == before, id, "show changed active window");
    return TRUE;
}

/* Only request activation in our own input queue. Never force foreground. */
static void activate(int id)
{
    HWND previous = SetActiveWindow(windows[id]);
    HWND active = GetActiveWindow();
    fprintf(stderr, "  SetActiveWindow(%s) previous=%s active=%s focus=%s\n",
            names[id], name(previous), name(active), name(GetFocus()));
    expect(active == windows[id], id, "thread activation did not take effect");
}

static BOOL set_owner(HWND owner)
{
    HWND panel = windows[PANEL], before = GetWindow(panel, GW_OWNER), previous;
    DWORD error;
    SetLastError(0);
    previous = (HWND)SetWindowLongPtrA(panel, GWLP_HWNDPARENT, (LONG_PTR)owner);
    error = GetLastError();
    fprintf(stderr, "  SetWindowLongPtr(GWLP_HWNDPARENT) %s -> %s returned=%s GW_OWNER=%s\n",
            name(before), name(owner), name(previous), name(GetWindow(panel, GW_OWNER)));
    if (!previous && error) return failure("SetWindowLongPtr", error);
    expect(previous == before, PANEL, "wrong previous owner");
    expect(GetWindow(panel, GW_OWNER) == owner, PANEL, "owner change did not take effect");
    return TRUE;
}

static void set_minimized(int id, BOOL minimize)
{
    unsigned switches = app_switches;
    HWND before = GetActiveWindow();
    BOOL was_visible = ShowWindow(windows[id], minimize ? SW_SHOWMINNOACTIVE : SW_SHOWNOACTIVATE);
    HWND after = GetActiveWindow();
    fprintf(stderr, "  ShowWindow(%s, %s) was_visible=%d active=%s -> %s\n", names[id],
            minimize ? "SW_SHOWMINNOACTIVE" : "SW_SHOWNOACTIVATE", was_visible, name(before), name(after));
    if (minimize) return;
    /* Compare only across the synchronous call, not the later WSD sampling interval. */
    if (switches != app_switches)
        fprintf(stderr, "  SW_SHOWNOACTIVATE active check skipped: WM_ACTIVATEAPP during restore\n");
    else expect(after == before, id, "SW_SHOWNOACTIVATE changed active window");
}

/* Give WSD its show+1s sample. Win32 visibility is not host occlusion. */
static BOOL observe(HWND panel_owner, HWND minimized)
{
    DWORD since = GetTickCount();
    MSG msg;
    while (GetTickCount() - since < 1250)
    {
        if (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
        {
            if (msg.message == WM_QUIT) return FALSE;
            DispatchMessageA(&msg);
        }
        else Sleep(10);
    }
    fprintf(stderr, "  +%lums active=%s focus=%s\n", GetTickCount() - start,
            name(GetActiveWindow()), name(GetFocus()));
    for (int i = 0; i < COUNT; ++i)
    {
        HWND hwnd = windows[i], owner, root;
        HWND expected = i == PANEL ? panel_owner : i == MASK ? windows[MAIN] : NULL;
        HWND expected_root = expected ? expected : hwnd;
        BOOL visible, iconic;
        DWORD ex;
        if (!hwnd) continue;
        if (expected_root == windows[MASK]) expected_root = windows[MAIN];
        if (!IsWindow(hwnd)) { expect(FALSE, i, "unexpected destruction"); return FALSE; }
        owner = GetWindow(hwnd, GW_OWNER);
        root = GetAncestor(hwnd, GA_ROOTOWNER);
        ex = GetWindowLongA(hwnd, GWL_EXSTYLE);
        visible = IsWindowVisible(hwnd);
        iconic = IsIconic(hwnd);
        fprintf(stderr, "  %s GW_OWNER=%s root=%s visible=%d iconic=%d topmost=%d noactivate=%d\n",
                names[i], name(owner), name(root), visible, iconic,
                !!(ex & WS_EX_TOPMOST), !!(ex & WS_EX_NOACTIVATE));
        expect(owner == expected, i, "GW_OWNER mismatch");
        expect(root == expected_root, i, "GA_ROOTOWNER mismatch");
        expect(!!iconic == (hwnd == minimized), i, "unexpected iconic state");
        if (i == PANEL || i == PIN) expect(ex & WS_EX_TOPMOST, i, "lost topmost style");
        if (i == MASK || i == PIN) expect(ex & WS_EX_NOACTIVATE, i, "lost noactivate style");
        if (minimized && expected && (expected == minimized || expected_root == minimized))
            expect(!visible, i, "still visible with minimized owner");
        else expect(visible, i, "unexpectedly hidden");
    }
    return TRUE;
}

static BOOL destroy(int id)
{
    if (!DestroyWindow(windows[id])) return failure("DestroyWindow", GetLastError());
    windows[id] = NULL;
    return TRUE;
}

int main(void)
{
    WNDCLASSA cls = {0};
    RECT area, client;
    POINT origin = {0, 0};
    int x, y, complete = 0;
    setvbuf(stderr, NULL, _IONBF, 0);
    start = GetTickCount();
    SetProcessDPIAware();
    if (!SystemParametersInfoA(SPI_GETWORKAREA, 0, &area, 0))
    {
        failure("SPI_GETWORKAREA", GetLastError());
        return 1;
    }
    x = area.left + max(0, (area.right - area.left - 640) / 2);
    y = area.top + max(0, (area.bottom - area.top - 360) / 2);
    cls.hInstance = GetModuleHandleA(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = class_name;
    cls.hCursor = LoadCursorA(NULL, IDC_ARROW);
    if (!RegisterClassA(&cls))
    {
        failure("RegisterClassA", GetLastError());
        return 1;
    }

    stage("1 independent main / peer / ownerless topmost pin");
    if (!create(MAIN, NULL, 0, x, y, 480, 360) || !create(PEER, NULL, 0, x + 496, y, 144, 112) ||
        !create(PIN, NULL, WS_EX_TOPMOST | WS_EX_NOACTIVATE, x + 496, y + 128, 144, 64)) goto done;
    activate(MAIN);
    if (!observe(NULL, NULL)) goto done;

    stage("2 main owns black mask, alpha=128, no activation");
    if (!GetClientRect(windows[MAIN], &client) || !ClientToScreen(windows[MAIN], &origin))
    {
        failure("main client geometry", GetLastError());
        goto done;
    }
    if (!create(MASK, windows[MAIN], WS_EX_LAYERED | WS_EX_NOACTIVATE,
                origin.x, origin.y, client.right, client.bottom) || !observe(NULL, NULL)) goto done;

    stage("3 main owns centered topmost panel; activate panel");
    if (!create(PANEL, windows[MAIN], WS_EX_TOPMOST, origin.x + (client.right - 256) / 2,
                origin.y + (client.bottom - 184) / 2, 256, 184)) goto done;
    activate(PANEL);
    if (!observe(windows[MAIN], NULL)) goto done;

    stage("4 activate unrelated peer, ownership unchanged");
    activate(PEER);
    if (!observe(windows[MAIN], NULL)) goto done;

    stage("5 minimize main: observe mask and panel together");
    set_minimized(MAIN, TRUE);
    if (!observe(windows[MAIN], windows[MAIN])) goto done;
    stage("6 restore main without activation");
    set_minimized(MAIN, FALSE);
    if (!observe(windows[MAIN], NULL)) goto done;

    stage("7 transfer panel to peer, mask stays with main");
    if (!set_owner(windows[PEER])) goto done;
    activate(MAIN);
    if (!observe(windows[PEER], NULL)) goto done;
    stage("8 minimize peer: only panel follows peer");
    set_minimized(PEER, TRUE);
    if (!observe(windows[PEER], windows[PEER])) goto done;
    stage("9 restore peer");
    set_minimized(PEER, FALSE);
    if (!observe(windows[PEER], NULL)) goto done;

    stage("10 detach panel; both topmost windows now unowned");
    if (!set_owner(NULL) || !observe(NULL, NULL)) goto done;
    stage("11 destroy former owner: detached panel must survive");
    if (!destroy(PEER) || !observe(NULL, NULL)) goto done;
    stage("12 rebind panel to main");
    if (!set_owner(windows[MAIN]) || !observe(windows[MAIN], NULL)) goto done;

    stage("13 main <- mask <- topmost panel: GW_OWNER=mask, GA_ROOTOWNER=main");
    if (!set_owner(windows[MASK])) goto done;
    activate(PANEL);
    if (!observe(windows[MASK], NULL)) goto done;

    /* The peer was destroyed in stage 11. Do not explicitly activate a replacement. */
    stage("14 main WM_SYSCOMMAND SC_MINIMIZE: hide mask and nested panel, keep pin visible");
    SendMessageA(windows[MAIN], WM_SYSCOMMAND, SC_MINIMIZE, 0);
    if (!observe(windows[MASK], windows[MAIN])) goto done;

    stage("15 main WM_SYSCOMMAND SC_RESTORE: show mask and nested panel again");
    SendMessageA(windows[MAIN], WM_SYSCOMMAND, SC_RESTORE, 0);
    if (!observe(windows[MASK], NULL)) goto done;

    stage("16 destroy main: mask and panel must disappear, pin must survive");
    if (!destroy(MAIN)) goto done;
    for (int i = MASK; i <= PANEL; ++i)
    {
        BOOL alive = IsWindow(windows[i]);
        fprintf(stderr, "  %s IsWindow after owner destruction=%d\n", names[i], alive);
        expect(!alive, i, "survived owner destruction");
        if (!alive) windows[i] = NULL;
    }
    complete = observe(NULL, NULL);
done:
    stage("cleanup");
    for (int i = COUNT - 1; i >= 0; --i)
        if (windows[i] && IsWindow(windows[i])) destroy(i);
    if (!UnregisterClassA(class_name, cls.hInstance)) failure("UnregisterClassA", GetLastError());
    fprintf(stderr, "fex-x64-owned: complete=%d errors=%d; host presentation not verified\n", complete, errors);
    return !complete || errors != 0;
}
