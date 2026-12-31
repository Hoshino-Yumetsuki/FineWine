/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 WSD edge and sharpness probe. Link with -lgdi32 -luser32.
 * Usage: fex-x64-window-edges.exe [--foreground|--background] [--hold-ms N]
 * N is the observation time per stage (default 2500). Escape aborts.
 * PASS covers the Win32 client DCs, not the compositor or physical display.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { BASE, SHADE, PANEL, COUNT };
enum { EDGE = 12, CARD_W = 480, CARD_H = 144, PAD = 24, GRID = 96 };
/* RGB in a 32-bit BI_RGB DIB, not COLORREF. Top/bottom own the four corners. */
enum { PAPER = 0x101828, KEY = 0xff00ff, RED = 0xe03050, GREEN = 0x10c880,
       BLUE = 0x3080f0, GOLD = 0xffb020, WHITE = 0xffffff };
static const char *const names[] = { "Edge reference", "Black shade", "Keyed reference" };
static const char class_name[] = "FineWineWindowEdges";
static const WCHAR sample[] = L"AaBb 0O1Il 012345 | \x6e05\x6670";
static HWND windows[COUNT];
static RECT bounds[COUNT];
static unsigned paints[COUNT];
static HFONT fonts[2];
static DWORD checker[GRID * GRID];
static DWORD started, hold_ms = 2500;
static BOOL background, failed;

static BOOL failure(const char *call)
{
    DWORD error = GetLastError();
    fprintf(stderr, "fex-x64-window-edges: %s failed, GetLastError=%lu\n", call, error);
    failed = TRUE;
    return FALSE;
}

static COLORREF color(DWORD rgb)
{
    return RGB(rgb >> 16, rgb >> 8, rgb);
}

static BITMAPINFO dib_info(int w, int h)
{
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = w;
    info.bmiHeader.biHeight = -h;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    return info;
}

static void fill(HDC dc, RECT rect, DWORD rgb)
{
    if (SetDCBrushColor(dc, color(rgb)) == CLR_INVALID || !FillRect(dc, &rect, GetStockObject(DC_BRUSH)))
        failure("fill");
}

/* Identical, unscaled specimens on the main surface and on the keyed popup. */
static void specimen(HDC dc, int x, int y)
{
    BITMAPINFO info = dib_info(GRID, GRID);
    fill(dc, (RECT){x + EDGE, y + EDGE, x + CARD_W - EDGE, y + CARD_H - EDGE}, PAPER);
    x += PAD;
    y += PAD;
    RECT grid = {x, y, x + GRID, y + GRID};
    if (RectVisible(dc, &grid) &&
        !SetDIBitsToDevice(dc, x, y, GRID, GRID, 0, 0, 0, GRID, checker, &info, DIB_RGB_COLORS))
        failure("SetDIBitsToDevice");
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, color(WHITE));
    for (int i = 0; i < 2; ++i)
    {
        RECT row = {x + GRID + PAD, y + i * GRID / 2, x + CARD_W - 2 * PAD, y + (i + 1) * GRID / 2};
        HGDIOBJ old = SelectObject(dc, fonts[i]);
        if (!old || !DrawTextW(dc, sample, -1, &row, DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX))
            failure("draw specimen text");
        if (old) SelectObject(dc, old);
    }
}

static LRESULT CALLBACK window_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_CLOSE || (msg == WM_KEYDOWN && wp == VK_ESCAPE))
    {
        PostQuitMessage(0);
        return 0;
    }
    if (msg == WM_PAINT)
    {
        int id = (int)GetWindowLongPtrA(hwnd, GWLP_USERDATA);
        PAINTSTRUCT ps;
        RECT r;
        HDC dc = BeginPaint(hwnd, &ps);
        if (!dc) { failure("BeginPaint"); return 0; }
        if (!GetClientRect(hwnd, &r)) failure("GetClientRect");
        else if (!IsRectEmpty(&ps.rcPaint))
        {
            ++paints[id];
            fill(dc, r, id == BASE ? PAPER : id == SHADE ? 0 : KEY);
            if (id == BASE)
            {
                fill(dc, (RECT){0, 0, r.right, EDGE}, RED);
                fill(dc, (RECT){0, r.bottom - EDGE, r.right, r.bottom}, BLUE);
                fill(dc, (RECT){0, EDGE, EDGE, r.bottom - EDGE}, GOLD);
                fill(dc, (RECT){r.right - EDGE, EDGE, r.right, r.bottom - EDGE}, GREEN);
                specimen(dc, (r.right - CARD_W) / 2, PAD);
            }
            else if (id == PANEL) specimen(dc, 0, 0);
        }
        if (!EndPaint(hwnd, &ps)) failure("EndPaint");
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static BOOL layer(int id, BYTE alpha, DWORD flags)
{
    COLORREF key = flags & LWA_COLORKEY ? color(KEY) : 0, actual = 0;
    BYTE opacity = 0;
    DWORD mode = 0;
    if (!SetLayeredWindowAttributes(windows[id], key, alpha, flags) ||
        !GetLayeredWindowAttributes(windows[id], &actual, &opacity, &mode)) return failure("layer attributes");
    printf("  %s flags=%#lx alpha=%u key=%06lx\n", names[id], mode, opacity, actual);
    if (mode == flags && (!(flags & LWA_ALPHA) || opacity == alpha) && (!(flags & LWA_COLORKEY) || actual == key))
        return TRUE;
    printf("  expected flags=%#lx alpha=%u key=%06lx\n", flags, alpha, key);
    return FALSE;
}

static BOOL show(int id)
{
    RECT r = bounds[id];
    BOOL inactive = background || id != BASE;
    DWORD ex = inactive ? WS_EX_NOACTIVATE : 0;
    HWND owner = id == BASE ? NULL : windows[id - 1];
    if (id != BASE) ex |= WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_TRANSPARENT;
    HWND hwnd = CreateWindowExA(ex, class_name, names[id], WS_POPUP, r.left, r.top,
                                r.right - r.left, r.bottom - r.top, owner, NULL, GetModuleHandleA(NULL), NULL);
    if (!hwnd) return failure("CreateWindowExA");
    windows[id] = hwnd;
    SetLastError(0);
    if (!SetWindowLongPtrA(hwnd, GWLP_USERDATA, id) && GetLastError()) return failure("GWLP_USERDATA");
    if (id == SHADE && !layer(id, 128, LWA_ALPHA)) return FALSE;
    if (id == PANEL && !layer(id, 255, LWA_COLORKEY)) return FALSE;
    if (!SetWindowPos(hwnd, background ? HWND_BOTTOM : HWND_TOP, 0, 0, 0, 0,
                      SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW | (inactive ? SWP_NOACTIVATE : 0)))
        return failure("SetWindowPos");
    if (!RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW)) return failure("RedrawWindow");
    return TRUE;
}

/* Read all border pixels (including the very first and last scanlines), not
 * just the midpoint of each edge. Ignore the unused high byte of BI_RGB. */
static BOOL verify(int id, const DWORD *pixels, int w, int h)
{
    unsigned bad = 0, grid_bad = 0, ink[2] = {0};
    int ox = id == BASE ? (w - CARD_W) / 2 : 0, oy = id == BASE ? PAD : 0;
    for (int y = 0; y < h; ++y)
        for (int x = 0; x < w; ++x)
        {
            DWORD value = pixels[y * w + x] & WHITE;
            DWORD expected;
            if (id == SHADE) expected = 0;
            else if (y < EDGE || y >= h - EDGE || x < EDGE || x >= w - EDGE)
                expected = id == PANEL ? KEY : y < EDGE ? RED : y >= h - EDGE ? BLUE : x < EDGE ? GOLD : GREEN;
            else
            {
                int u = x - ox - PAD, v = y - oy - PAD;
                if (v >= 0 && v < GRID && u >= 0 && u < GRID)
                {
                    if (value != ((u ^ v) & 1 ? WHITE : 0)) ++grid_bad;
                    continue;
                }
                if (v >= 0 && v < GRID && u >= GRID + PAD && u < CARD_W - 2 * PAD)
                {
                    if (GetRValue(value) > 160 && GetGValue(value) > 160 && GetBValue(value) > 160)
                        ++ink[2 * v / GRID];
                    continue;
                }
                expected = PAPER;
            }
            if (value != expected)
            {
                if (!bad) printf("  %s mismatch (%d,%d) rgb=%06lx expected=%06lx\n", names[id], x, y, value, expected);
                ++bad;
            }
        }
    printf("  %s paints=%u solid-errors=%u checker-errors=%u ink=%u/%u\n",
           names[id], paints[id], bad, grid_bad, ink[0], ink[1]);
    return !bad && !grid_bad && (id == SHADE || (ink[0] && ink[1]));
}

/* Source is the actual window DC, not WM_PRINTCLIENT, a reference bitmap,
 * or a desktop capture. No foreground/occlusion assumption enters the check. */
static BOOL check_window(int id)
{
    HWND hwnd = windows[id];
    RECT frame, client;
    POINT origin = {0, 0};
    int w = bounds[id].right - bounds[id].left, h = bounds[id].bottom - bounds[id].top;
    BITMAPINFO info = dib_info(w, h);
    HDC dc, copy = NULL;
    HBITMAP bitmap = NULL;
    HGDIOBJ old = NULL;
    DWORD *pixels = NULL;
    BOOL ok = FALSE;
    if (!GetWindowRect(hwnd, &frame) || !GetClientRect(hwnd, &client) || !ClientToScreen(hwnd, &origin))
        return failure("window geometry");
    printf("  %s frame=(%ld,%ld %ldx%ld) client=(%ld,%ld %ldx%ld) visible=%d iconic=%d\n",
           names[id], frame.left, frame.top, frame.right - frame.left, frame.bottom - frame.top,
           origin.x, origin.y, client.right, client.bottom, IsWindowVisible(hwnd), IsIconic(hwnd));
    if (!paints[id] || !IsWindowVisible(hwnd) || IsIconic(hwnd) || !EqualRect(&frame, &bounds[id]) ||
        origin.x != frame.left || origin.y != frame.top || client.right != w || client.bottom != h) return FALSE;
    if (!(dc = GetDC(hwnd))) return failure("GetDC");
    if (!(copy = CreateCompatibleDC(dc)) ||
        !(bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&pixels, NULL, 0)) || !pixels ||
        !(old = SelectObject(copy, bitmap))) failure("readback DIB setup");
    else
    {
        /* An untouched zero-filled DIB must not pass the black shade check. */
        memset(pixels, 0x5a, (size_t)w * h * sizeof(*pixels));
        if (!BitBlt(copy, 0, 0, w, h, dc, 0, 0, SRCCOPY) || !GdiFlush()) failure("window DC readback");
        else ok = verify(id, pixels, w, h);
    }
    if (old) SelectObject(copy, old);
    if (bitmap) DeleteObject(bitmap);
    if (copy) DeleteDC(copy);
    ReleaseDC(hwnd, dc);
    return ok;
}

static BOOL observe(const char *stage)
{
    DWORD start = GetTickCount();
    MSG msg;
    printf("fex-x64-window-edges: +%lums %s hold=%lums\n", start - started, stage, hold_ms);
    while (GetTickCount() - start < hold_ms)
    {
        if (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
        {
            if (msg.message == WM_QUIT) return FALSE;
            DispatchMessageA(&msg);
        }
        else Sleep(10);
    }
    printf("  foreground=%d (client DCs only)\n", GetForegroundWindow() == windows[BASE]);
    for (int i = 0; i < COUNT; ++i)
        if (windows[i] && !check_window(i)) failed = TRUE;
    return TRUE;
}

static void close_window(int id)
{
    if (!windows[id]) return;
    if (!DestroyWindow(windows[id])) failure("DestroyWindow");
    windows[id] = NULL;
}

int main(int argc, char **argv)
{
    WNDCLASSA cls = {0};
    BOOL complete = FALSE;
    ATOM atom = 0;
    setvbuf(stdout, NULL, _IONBF, 0);
    for (int i = 1; i < argc; ++i)
    {
        if (!strcmp(argv[i], "--background")) background = TRUE;
        else if (!strcmp(argv[i], "--foreground")) background = FALSE;
        else if (!strcmp(argv[i], "--hold-ms") && i + 1 < argc)
        {
            char *end;
            hold_ms = strtoul(argv[++i], &end, 10);
            if (*end || hold_ms < 100 || hold_ms > 60000) goto usage;
        }
        else goto usage;
    }
    started = GetTickCount();
    SetProcessDPIAware();
    int w = GetSystemMetrics(SM_CXSCREEN), h = GetSystemMetrics(SM_CYSCREEN);
    int x = (w - CARD_W) / 2, y = (h - CARD_H) / 2;
    printf("fex-x64-window-edges: %s %dx%d edges=%d top/right/bottom/left=%06x/%06x/%06x/%06x\n",
           background ? "background" : "foreground", w, h, EDGE, RED, GREEN, BLUE, GOLD);
    if (w < 640 || h < 480) { puts("minimum desktop is 640x480"); goto done; }
    bounds[BASE] = bounds[SHADE] = (RECT){0, 0, w, h};
    bounds[PANEL] = (RECT){x, y, x + CARD_W, y + CARD_H};
    for (int i = 0; i < GRID * GRID; ++i) checker[i] = ((i / GRID + i % GRID) & 1) ? WHITE : 0;
    fonts[0] = CreateFontA(-16, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                           CLIP_DEFAULT_PRECIS, NONANTIALIASED_QUALITY, DEFAULT_PITCH, "Arial");
    fonts[1] = CreateFontA(-24, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                           CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY, DEFAULT_PITCH, "Arial");
    if (!fonts[0] || !fonts[1]) { failure("CreateFontA"); goto done; }
    cls.hInstance = GetModuleHandleA(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = class_name;
    cls.hCursor = LoadCursorA(NULL, IDC_ARROW);
    if (!(atom = RegisterClassA(&cls))) { failure("RegisterClassA"); goto done; }
    if (!show(BASE) || !observe("1 base") || !show(SHADE) || !observe("2 shade") ||
        !show(PANEL) || !observe("3 key") || !layer(PANEL, 160, LWA_COLORKEY | LWA_ALPHA) ||
        !observe("4 key+alpha")) goto done;
    close_window(PANEL);
    close_window(SHADE);
    complete = observe("5 restored");
done:
    for (int i = COUNT - 1; i >= 0; --i) close_window(i);
    if (atom && !UnregisterClassA(class_name, cls.hInstance)) failure("UnregisterClassA");
    for (int i = 0; i < 2; ++i) if (fonts[i]) DeleteObject(fonts[i]);
    puts(complete && !failed ? "fex-x64-window-edges: PASS" : "fex-x64-window-edges: FAIL");
    return !complete || failed;
usage:
    fprintf(stderr, "usage: %s [--foreground|--background] [--hold-ms 100..60000]\n", argv[0]);
    return 2;
}
