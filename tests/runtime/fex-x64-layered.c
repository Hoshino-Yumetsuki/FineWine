/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 WSD visibility probe. Link with -lgdi32 -luser32. No pixel oracle.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

enum { WIDTH = 640, HEIGHT = 480, HOLD_MS = 1150, LIMIT_MS = 23000 };
enum { BASE, DIM, PATCH, CONTROL, COUNT };
static const char *const names[] = { "base", "dim", "patch", "control" };
static const char class_name[] = "FineWineLayeredProbe";
static const RECT center = {160, 120, 480, 360};
static const COLORREF key_color = RGB(32, 96, 176);
static HWND windows[COUNT];
static BOOL patch_gdi;
static DWORD start;
static int errors;

static BOOL report(const char *call, BOOL ok)
{
    DWORD error = GetLastError();
    if (ok) fprintf(stderr, "  %s -> %d\n", call, ok);
    else
    {
        fprintf(stderr, "  %s -> 0 GetLastError=%lu\n", call, error);
        ++errors;
    }
    return ok;
}

#define CHECK(call) (SetLastError(0), report(#call, (call)))

static LRESULT CALLBACK window_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_CLOSE)
    {
        PostQuitMessage(0);
        return 0;
    }
    if (msg == WM_PAINT && (hwnd != windows[PATCH] || patch_gdi))
    {
        PAINTSTRUCT paint;
        HDC dc;
        if (!CHECK((dc = BeginPaint(hwnd, &paint)) != NULL)) return 0;
        if (hwnd == windows[BASE])
        {
            RECT left = {0, 0, WIDTH / 2, HEIGHT}, right = {WIDTH / 2, 0, WIDTH, HEIGHT};
            HBRUSH brush = GetStockObject(DC_BRUSH);
            CHECK(SetDCBrushColor(dc, RGB(24, 196, 136)) != CLR_INVALID);
            CHECK(FillRect(dc, &left, brush));
            CHECK(SetDCBrushColor(dc, RGB(104, 72, 240)) != CLR_INVALID);
            CHECK(FillRect(dc, &right, brush));
        }
        else if (hwnd == windows[PATCH])
        {
            HBRUSH brush = GetStockObject(DC_BRUSH);
            CHECK(SetDCBrushColor(dc, key_color) != CLR_INVALID);
            CHECK(FillRect(dc, &paint.rcPaint, brush));
            CHECK(SetDCBrushColor(dc, RGB(255, 208, 32)) != CLR_INVALID);
            CHECK(FillRect(dc, &center, brush));
        }
        else CHECK(FillRect(dc, &paint.rcPaint, GetStockObject(BLACK_BRUSH)));
        CHECK(EndPaint(hwnd, &paint));
        return 0;
    }
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static BOOL create(int id, int x, int y)
{
    DWORD ex = (id == DIM || id == PATCH) ? WS_EX_LAYERED : 0;
    HWND owner = id == BASE ? NULL : windows[BASE];
    SetLastError(0);
    windows[id] = CreateWindowExA(ex, class_name, names[id], WS_POPUP, x, y, WIDTH, HEIGHT,
                                  owner, NULL, GetModuleHandleA(NULL), NULL);
    if (!report("CreateWindowExA", windows[id] != NULL)) return FALSE;
    fprintf(stderr, "  %s hwnd=%p owner=%p\n", names[id], (void *)windows[id], (void *)owner);
    return TRUE;
}

static void show(int id)
{
    HWND hwnd = windows[id];
    CHECK(SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW));
    if (id != PATCH) CHECK(RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW));
}

static void destroy(int id)
{
    HWND hwnd = windows[id];
    if (!hwnd) return;
    fprintf(stderr, "  destroy %s hwnd=%p\n", names[id], (void *)hwnd);
    if (CHECK(DestroyWindow(hwnd))) windows[id] = NULL;
}

static void attributes(int id, BYTE alpha, DWORD flags)
{
    HWND hwnd = windows[id];
    COLORREF key = flags & LWA_COLORKEY ? key_color : 0, actual_key = 0;
    BYTE actual_alpha = 0;
    DWORD actual_flags = 0;
    fprintf(stderr, "  %s SLA alpha=%u key=%#lx flags=%#lx\n", names[id], alpha, key, flags);
    CHECK(SetLayeredWindowAttributes(hwnd, key, alpha, flags));
    if (CHECK(GetLayeredWindowAttributes(hwnd, &actual_key, &actual_alpha, &actual_flags)))
        fprintf(stderr, "  %s readback alpha=%u key=%#lx flags=%#lx\n",
                names[id], actual_alpha, actual_key, actual_flags);
    if (id == PATCH) CHECK(RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW));
}

static void upload(BYTE alpha, BYTE format)
{
    BITMAPINFO info = {0};
    BLENDFUNCTION blend = {AC_SRC_OVER, 0, alpha, format};
    POINT origin = {0, 0};
    SIZE size = {WIDTH, HEIGHT};
    HDC dc;
    HBITMAP bitmap;
    HGDIOBJ old;
    DWORD *pixels;

    fprintf(stderr, "  patch ULW_ALPHA SourceConstantAlpha=%u AlphaFormat=%u\n", alpha, format);
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = WIDTH;
    info.bmiHeader.biHeight = -HEIGHT;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    if (!CHECK((dc = CreateCompatibleDC(NULL)) != NULL)) return;
    if (CHECK((bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&pixels, NULL, 0)) != NULL))
    {
        if (CHECK((old = SelectObject(dc, bitmap)) != NULL))
        {
            /* With no source alpha, even the yellow region has a zero high
             * byte. Treating that byte as alpha would hide the entire DIB. */
            for (int i = 0; i < WIDTH * HEIGHT; ++i) pixels[i] = format ? 0 : 0x002060b0;
            for (int y = center.top; y < center.bottom; ++y)
                for (int x = center.left; x < center.right; ++x)
                    pixels[y * WIDTH + x] = format ? 0xffffd020 : 0x00ffd020;

            CHECK(UpdateLayeredWindow(windows[PATCH], NULL, NULL, &size, dc, &origin, 0, &blend, ULW_ALPHA));
            CHECK(SelectObject(dc, old) != NULL);
        }
        CHECK(DeleteObject(bitmap));
    }
    CHECK(DeleteDC(dc));
}

static void move_patch(int x, int y)
{
    POINT pos = {x, y};
    fprintf(stderr, "  patch move only to (%d,%d)\n", x, y);
    CHECK(UpdateLayeredWindow(windows[PATCH], NULL, &pos, NULL, NULL, NULL, 0, NULL, 0));
}

/* Reuse the ULW HWND for GDI only after clearing WS_EX_LAYERED. */
static BOOL toggle_layered(BOOL on)
{
    HWND hwnd = windows[PATCH];
    LONG style, previous;
    SetLastError(0);
    style = GetWindowLongA(hwnd, GWL_EXSTYLE);
    if (!style && GetLastError()) return report("GetWindowLongA(GWL_EXSTYLE)", FALSE);
    style = on ? style | WS_EX_LAYERED : style & ~WS_EX_LAYERED;
    SetLastError(0);
    previous = SetWindowLongA(hwnd, GWL_EXSTYLE, style);
    /* A previous style of zero is valid when enabling layering again. */
    if (!report("SetWindowLongA(GWL_EXSTYLE)", previous != 0 || !GetLastError())) return FALSE;
    fprintf(stderr, "  patch ex: previous=%#lx requested=%#lx\n", (DWORD)previous, (DWORD)style);
    patch_gdi = TRUE;
    CHECK(SetWindowPos(hwnd, NULL, 0, 0, 0, 0,
                       SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER | SWP_FRAMECHANGED));
    if (!on) CHECK(RedrawWindow(hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW));
    return TRUE;
}

static void stage(const char *description)
{
    SYSTEMTIME now;
    GetLocalTime(&now);
    fprintf(stderr, "fex-x64-layered %02u:%02u:%02u.%03u +%lums: %s\n",
            now.wHour, now.wMinute, now.wSecond, now.wMilliseconds, GetTickCount() - start, description);
}

/* Let WSD sample show+1s. Win32 visibility does not imply host presentation. */
static BOOL hold(void)
{
    DWORD since = GetTickCount();
    MSG msg;
    while (GetTickCount() - since < HOLD_MS)
    {
        if (GetTickCount() - start >= LIMIT_MS)
        {
            stage("time limit; stopping early");
            return FALSE;
        }
        if (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE))
        {
            if (msg.message == WM_QUIT) return FALSE;
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        else Sleep(10);
    }
    for (int i = 0; i < COUNT; ++i)
    {
        HWND hwnd = windows[i];
        RECT r;
        DWORD ex;
        if (!hwnd) continue;
        SetLastError(0);
        ex = GetWindowLongA(hwnd, GWL_EXSTYLE);
        if (!ex && GetLastError()) report("GetWindowLongA(GWL_EXSTYLE)", FALSE);
        if (CHECK(GetWindowRect(hwnd, &r)))
            fprintf(stderr, "  %s hwnd=%p rect=(%ld,%ld %ldx%ld) ex=%#lx IsWindowVisible=%d\n",
                    names[i], (void *)hwnd, r.left, r.top, r.right - r.left, r.bottom - r.top,
                    ex, IsWindowVisible(hwnd));
    }
    return TRUE;
}

int main(void)
{
    WNDCLASSA cls = {0};
    int x, y, complete = 0;
    setvbuf(stderr, NULL, _IONBF, 0);
    start = GetTickCount();
    CHECK(SetProcessDPIAware());
    x = (GetSystemMetrics(SM_CXSCREEN) - WIDTH) / 2;
    y = (GetSystemMetrics(SM_CYSCREEN) - HEIGHT) / 2;
    cls.hInstance = GetModuleHandleA(NULL);
    cls.lpfnWndProc = window_proc;
    cls.lpszClassName = class_name;
    cls.hCursor = LoadCursorA(NULL, IDC_ARROW);
    if (!CHECK(RegisterClassA(&cls))) return 1;

    stage("1 base: green / violet GDI, 640x480");
    if (!create(BASE, x, y)) goto done;
    show(BASE);
    if (!hold()) goto done;

    stage("2 dim: black GDI, LWA_ALPHA=128 over base");
    if (create(DIM, x, y))
    {
        attributes(DIM, 128, LWA_ALPHA);
        show(DIM);
        if (!hold()) goto done;
        stage("3 repeat LWA_ALPHA=128 on same dim HWND");
        attributes(DIM, 128, LWA_ALPHA);
        if (!hold()) goto done;
    }

    stage("4 stack: AC_SRC_ALPHA yellow center, transparent surround over dim");
    if (create(PATCH, x, y))
    {
        upload(255, AC_SRC_ALPHA);
        show(PATCH);
        if (!hold()) goto done;
        stage("5 repeat identical AC_SRC_ALPHA on same patch HWND");
        upload(255, AC_SRC_ALPHA);
        if (!hold()) goto done;
    }

    stage("6 update dim: LWA_ALPHA=64 under patch");
    if (windows[DIM]) attributes(DIM, 64, LWA_ALPHA);
    if (!hold()) goto done;

    stage("7 remove dim: patch alone over base");
    destroy(DIM);
    if (!hold()) goto done;

    if (windows[PATCH])
    {
        stage("8 move only: retain AC_SRC_ALPHA, alpha=255");
        move_patch(x + 32, y + 16);
        if (!hold()) goto done;

        stage("9 ULW constant only: alpha=96, all pixel high bytes zero");
        upload(96, 0);
        if (!hold()) goto done;

        stage("10 move back only: retain constant alpha=96, no source alpha");
        move_patch(x, y);
        if (!hold()) goto done;

        stage("11 ULW constant only: update alpha=192");
        upload(192, 0);
        if (!hold()) goto done;

        stage("12 ULW restore AC_SRC_ALPHA with constant alpha=160");
        upload(160, AC_SRC_ALPHA);
        if (!hold()) goto done;

        stage("13 clear WS_EX_LAYERED: reset ULW, opaque GDI blue/yellow");
        if (!toggle_layered(FALSE) || !hold()) goto done;

        stage("14 restore WS_EX_LAYERED: LWA_COLORKEY blue surround only");
        if (!toggle_layered(TRUE)) goto done;
        attributes(PATCH, 255, LWA_COLORKEY);
        if (!hold()) goto done;

        stage("15 clear WS_EX_LAYERED: reset key, opaque GDI blue/yellow");
        if (!toggle_layered(FALSE) || !hold()) goto done;

        stage("16 restore WS_EX_LAYERED: LWA_ALPHA=128, no key or source alpha");
        if (!toggle_layered(TRUE)) goto done;
        attributes(PATCH, 128, LWA_ALPHA);
        if (!hold()) goto done;
    }

    stage("17 remove patch: opaque black GDI control, no WS_EX_LAYERED");
    destroy(PATCH);
    if (create(CONTROL, x, y)) show(CONTROL);
    if (!hold()) goto done;

    stage("18 remove control: base alone");
    destroy(CONTROL);
    complete = hold();
done:
    stage("cleanup");
    for (int i = COUNT - 1; i >= 0; --i) destroy(i);
    CHECK(UnregisterClassA(class_name, cls.hInstance));
    fprintf(stderr, "fex-x64-layered: complete=%d API errors=%d; displayed pixels NOT verified\n", complete, errors);
    return !complete || errors != 0;
}
