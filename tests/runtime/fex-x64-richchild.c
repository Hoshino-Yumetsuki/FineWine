/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Visible AMD64 RichEdit child: real parent/child paints, dynamic background and
 * colour key. Link with -lgdi32 -luser32. No external data or synthetic painting.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <richedit.h>
#include <stdio.h>
#include <wchar.h>

#define FIRST L"山川河流 "
static const WCHAR text[] = FIRST L"春夏秋冬 日月星辰";
enum { W = 520, H = 86, PAD = 24, INSET = 10, SPLIT = 140,
       LENGTH = ARRAYSIZE(text) - 1, TINT = ARRAYSIZE(FIRST) - 1 };
static const COLORREF key = RGB(255, 0, 255), paper = RGB(255, 255, 255);
static const COLORREF behind = RGB(32, 160, 96);
static const COLORREF shade[] = {RGB(255, 228, 144), RGB(255, 164, 96)};
static const struct {
    const char *name;
    BOOL transparent, keyed;
    int background;
} phases[] = {
    {"opaque", FALSE, FALSE, 0},
    {"transparent", TRUE, FALSE, 0},
    {"parent-repaint", TRUE, FALSE, 1},
    {"colour-key", TRUE, TRUE, 0},
    {"key-repaint", TRUE, TRUE, 1},
    {"key-opaque", FALSE, TRUE, 0},
    {"key-transparent", TRUE, TRUE, 1},
    {"restored", FALSE, FALSE, 0},
};
static unsigned parent_paints, child_paints, erases, screen_samples;
static WNDPROC original;
static COLORREF background;

static LRESULT CALLBACK parent_proc(HWND window, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_PAINT)
    {
        PAINTSTRUCT ps;
        RECT r;
        HDC dc = BeginPaint(window, &ps);
        GetClientRect(window, &r);
        BOOL base = GetWindowLongPtrW(window, GWLP_USERDATA) != 0;
        SetDCBrushColor(dc, base ? behind : background);
        FillRect(dc, &r, GetStockObject(DC_BRUSH));
        if (!base)
        {
            r.right = PAD + SPLIT;
            SetDCBrushColor(dc, key);
            FillRect(dc, &r, GetStockObject(DC_BRUSH));
            if (!IsRectEmpty(&ps.rcPaint)) ++parent_paints;
        }
        EndPaint(window, &ps);
        return 0;
    }
    return DefWindowProcW(window, msg, wp, lp);
}

static LRESULT CALLBACK child_proc(HWND edit, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_PAINT && GetUpdateRect(edit, NULL, FALSE)) ++child_paints;
    if (msg == WM_ERASEBKGND) ++erases;
    return CallWindowProcW(original, edit, msg, wp, lp);
}

static void pump(DWORD ms)
{
    DWORD start = GetTickCount();
    MSG msg;
    do
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE))
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        Sleep(10);
    } while (GetTickCount() - start < ms);
}

static BOOL format_child(HWND edit)
{
    CHARFORMATW fmt = {0};
    RECT rect = {INSET, INSET, W - INSET, H - INSET};
    WCHAR actual[LENGTH + 2];
    SendMessageW(edit, EM_SETBKGNDCOLOR, 0, paper);
    SendMessageW(edit, EM_SETRECT, 0, (LPARAM)&rect);
    fmt.cbSize = sizeof(fmt);
    fmt.dwMask = CFM_FACE | CFM_SIZE | CFM_CHARSET | CFM_COLOR;
    /* Keep the line on one row even for a 192-dpi Retina desktop. */
    HDC dc = GetDC(edit);
    if (!dc) return FALSE;
    int dpi = GetDeviceCaps(dc, LOGPIXELSY);
    ReleaseDC(edit, dc);
    if (dpi <= 0) return FALSE;
    fmt.yHeight = MulDiv(26, 1440, dpi);
    fmt.bCharSet = DEFAULT_CHARSET;
    lstrcpyW(fmt.szFaceName, L"Arial");
    if (!SendMessageW(edit, EM_SETCHARFORMAT, SCF_DEFAULT, (LPARAM)&fmt) || !SetWindowTextW(edit, text)) return FALSE;
    SendMessageW(edit, EM_SETSEL, TINT, LENGTH);
    fmt.dwMask = CFM_COLOR;
    fmt.crTextColor = RGB(0, 96, 208);
    if (!SendMessageW(edit, EM_SETCHARFORMAT, SCF_SELECTION, (LPARAM)&fmt)) return FALSE;
    SendMessageW(edit, EM_SETSEL, 0, 0);
    return GetWindowTextW(edit, actual, ARRAYSIZE(actual)) == LENGTH && !wcscmp(actual, text);
}

static DWORD rgb(COLORREF c)
{
    return RGB(GetBValue(c), GetGValue(c), GetRValue(c)); /* 32-bit BI_RGB, ignoring alpha */
}

/* Threshold only red: both inks have red=0, even over the magenta key. Crop
 * margins so a changed advance cannot make identical missing boxes distinct. */
static DWORD glyph(const DWORD *bits, int x0, int x1)
{
    int left = x1, right = x0, top = H, bottom = 0;
    for (int y = 0; y < H; ++y)
        for (int x = x0; x < x1; ++x)
            if ((bits[y * W + x] & 0xff0000) < 0x800000)
            {
                if (x < left) left = x;
                if (x > right) right = x;
                if (y < top) top = y;
                if (y > bottom) bottom = y;
            }
    if (top == H) return 0;
    DWORD hash = 2166136261u ^ (DWORD)(right - left + 1);
    for (int y = top; y <= bottom; ++y)
        for (int x = left; x <= right; ++x)
            hash = (hash ^ ((bits[y * W + x] & 0xff0000) < 0x800000)) * 16777619u;
    return hash ? hash : 1;
}

static BOOL pixels(HWND edit, HDC dst, DWORD *bits, BOOL transparent)
{
    int x[ARRAYSIZE(text)], distinct = 0, count = 0, blank = 0, black = 0, blue = 0;
    int margin_bad = 0, body_bad = 0, white = 0, keys = 0, shade_pixels = 0;
    DWORD seen[LENGTH];
    HDC src = GetDC(edit);
    if (!src) return FALSE;
    BOOL copied = BitBlt(dst, 0, 0, W, H, src, 0, 0, SRCCOPY);
    ReleaseDC(edit, src);
    if (!copied || !GdiFlush()) { printf(" BitBlt failed"); return FALSE; }
    for (int i = 0; i <= LENGTH; ++i)
    {
        POINTL pt = {-1, -1};
        SendMessageW(edit, EM_POSFROMCHAR, (WPARAM)&pt, i);
        x[i] = pt.x;
        if (x[i] < 0 || x[i] > W || (i && x[i] <= x[i - 1]))
        {
            printf(" layout[%d]=%d", i, x[i]);
            return FALSE;
        }
    }
    for (int y = 0; y < H; ++y)
        for (int j = 0; j < W; ++j)
        {
            DWORD c = bits[y * W + j] & 0xffffff;
            DWORD expected = transparent ? rgb(j < SPLIT ? key : background) : rgb(paper);
            white += c == rgb(paper);
            keys += c == rgb(key);
            shade_pixels += c == rgb(background);
            if (j < INSET || j >= W - INSET || y < INSET || y >= H - INSET)
                margin_bad += c != expected;
            else if (y >= H - INSET - 10 || j >= W - INSET - 10)
                body_bad += c != expected;
            if (j >= x[0] && j < x[TINT] && (c & 0xff0000) < 0x400000 && (c & 255) < 64) ++black;
            if (j >= x[TINT] && j < x[LENGTH] && (c & 0xff0000) < 0x400000 && (c & 255) > 144) ++blue;
        }
    for (int i = 0; i < LENGTH; ++i)
    {
        if (text[i] == L' ') continue;
        DWORD h = glyph(bits, x[i], x[i + 1]);
        ++count;
        if (!h) { ++blank; continue; }
        int k = 0;
        while (k < distinct && seen[k] != h) ++k;
        if (k == distinct) seen[distinct++] = h;
    }
    printf(" white/key/shade=%d/%d/%d bad-margin/body=%d/%d black/blue=%d/%d glyphs=%d/%d blank=%d",
           white, keys, shade_pixels, margin_bad, body_bad, black, blue, distinct, count, blank);
    return !margin_bad && !body_bad && (transparent ? !white : !keys && !shade_pixels) &&
           black && blue && !blank && distinct == count;
}

/* The child DC holds pre-composition RGB. Only trust a screen DC if it shows
 * both the known window behind a keyed parent strip and the solid strip. */
static BOOL screen_check(HWND host, BOOL transparent)
{
    POINT pt = {0, 0};
    if (GetForegroundWindow() != host || !ClientToScreen(host, &pt)) { printf(" screen=not-front"); return TRUE; }
    HDC dc = GetDC(NULL);
    if (!dc) { printf(" screen=unavailable"); return TRUE; }
    COLORREF hole = GetPixel(dc, pt.x + PAD + 2, pt.y + 4);
    COLORREF solid = GetPixel(dc, pt.x + PAD + W - 2, pt.y + 4);
    COLORREF child = GetPixel(dc, pt.x + PAD + 2, pt.y + PAD + H - 4);
    ReleaseDC(NULL, dc);
    if (hole != behind || solid != background)
    {
        printf(" screen=uncalibrated(%06lx/%06lx)", hole, solid);
        return TRUE;
    }
    ++screen_samples;
    printf(" screen-child=%06lx", child);
    return child == (transparent ? behind : paper);
}

static BOOL phase(HWND host, HWND edit, HDC dc, DWORD *bits, UINT i)
{
    BOOL transparent = phases[i].transparent, keyed = phases[i].keyed;
    background = shade[phases[i].background];
    printf("  %s", phases[i].name);
    if (!i || keyed != phases[i - 1].keyed)
    {
        COLORREF actual;
        BYTE alpha;
        DWORD flags;
        if (!SetLayeredWindowAttributes(host, key, 255, keyed ? LWA_COLORKEY : LWA_ALPHA) ||
            !GetLayeredWindowAttributes(host, &actual, &alpha, &flags) ||
            (keyed ? !(flags & LWA_COLORKEY) || actual != key : (flags & LWA_COLORKEY) || alpha != 255))
        { printf(" layer setup failed (%lu)", GetLastError()); return FALSE; }
    }
    LONG style = GetWindowLongW(edit, GWL_EXSTYLE);
    if (!!(style & WS_EX_TRANSPARENT) != transparent)
        SetWindowLongW(edit, GWL_EXSTYLE, style ^ WS_EX_TRANSPARENT);
    if (!!(GetWindowLongW(edit, GWL_EXSTYLE) & WS_EX_TRANSPARENT) != transparent) return FALSE;
    parent_paints = child_paints = erases = 0;
    /* Invalidate only through the parent. No WS_CLIPCHILDREN: it must paint
     * underneath the edit before the edit handles its own nonempty update. */
    if (!RedrawWindow(host, NULL, NULL, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_UPDATENOW)) return FALSE;
    pump(100);
    HDC parent_dc = GetDC(host);
    if (!parent_dc) return FALSE;
    BOOL stripes = GetPixel(parent_dc, PAD + 2, 4) == key && GetPixel(parent_dc, PAD + W - 2, 4) == background;
    /* Read through the parent as well, inside the child, below the glyphs. */
    COLORREF left = GetPixel(parent_dc, PAD + 2, PAD + H - 4);
    COLORREF right = GetPixel(parent_dc, PAD + W - 2 * INSET, PAD + H - 2 * INSET);
    ReleaseDC(host, parent_dc);
    BOOL front = GetForegroundWindow() == host;
    printf(" paints=%u/%u erase=%u parent=%d fg=%d under-child=%06lx/%06lx",
           parent_paints, child_paints, erases, stripes, front, rgb(left), rgb(right));
    BOOL ok = pixels(edit, dc, bits, transparent);
    if (keyed && !screen_check(host, transparent)) ok = FALSE;
    /* A different Mac application may become key during a phase. The
     * parent and child DCs still give valid samples. Only screen_check
     * needs an unobscured foreground window. */
    return ok && parent_paints && child_paints && stripes && IsWindowVisible(edit) && !IsIconic(host) &&
           left == (transparent ? key : paper) && right == (transparent ? background : paper);
}

int main(void)
{
    static const struct { const char *dll; const WCHAR *class_name; } engines[] = {
        {"msftedit.dll", MSFTEDIT_CLASS}, {"riched20.dll", RICHEDIT_CLASSW},
    };
    WNDCLASSW wc = {0};
    BITMAPINFO info = {0};
    HDC dc = NULL;
    HBITMAP dib = NULL;
    HGDIOBJ old = NULL;
    DWORD *bits = NULL;
    HWND base = NULL, host = NULL;
    int failures = 0, ran = 0;
    setvbuf(stdout, NULL, _IONBF, 0);
    SetProcessDPIAware();
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpfnWndProc = parent_proc;
    wc.lpszClassName = L"FineWineRichChild";
    if (!RegisterClassW(&wc)) goto done;
    int width = W + 2 * PAD, height = H + 2 * PAD;
    int x = (GetSystemMetrics(SM_CXSCREEN) - width) / 2, y = (GetSystemMetrics(SM_CYSCREEN) - height) / 2;
    base = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, wc.lpszClassName, L"Backing colour", WS_POPUP,
                           x, y, width, height, NULL, NULL, wc.hInstance, NULL);
    if (!base) goto done;
    SetWindowLongPtrW(base, GWLP_USERDATA, 1);
    ShowWindow(base, SW_SHOWNOACTIVATE);
    UpdateWindow(base);
    background = shade[0];
    host = CreateWindowExW(WS_EX_LAYERED, wc.lpszClassName, L"RichEdit child paint", WS_POPUP,
                           x, y, width, height, base, NULL, wc.hInstance, NULL);
    if (!host || !SetLayeredWindowAttributes(host, key, 255, LWA_ALPHA)) goto done;
    ShowWindow(host, SW_SHOW);
    SetForegroundWindow(host);
    UpdateWindow(host);
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = W;
    info.bmiHeader.biHeight = -H;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    if (!(dc = CreateCompatibleDC(NULL)) || !(dib = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&bits, NULL, 0)) ||
        !bits || !(old = SelectObject(dc, dib))) goto done;
    for (UINT e = 0; e < ARRAYSIZE(engines); ++e)
    {
        HMODULE dll = LoadLibraryA(engines[e].dll);
        if (!dll) { printf("%s load failed %lu\n", engines[e].dll, GetLastError()); ++failures; continue; }
        HWND edit = CreateWindowExW(0, engines[e].class_name, L"", WS_CHILD | WS_VISIBLE | ES_MULTILINE | ES_READONLY,
                                    PAD, PAD, W, H, host, NULL, wc.hInstance, NULL);
        printf("fex-x64-richchild: %s\n", engines[e].dll);
        if (!edit || !(original = (WNDPROC)SetWindowLongPtrW(edit, GWLP_WNDPROC, (LONG_PTR)child_proc)) || !format_child(edit))
        { printf("  setup failed %lu\n", GetLastError()); ++failures; }
        else for (UINT i = 0; i < ARRAYSIZE(phases); ++i)
        {
            BOOL ok = phase(host, edit, dc, bits, i);
            puts(ok ? " ok" : " FAIL");
            ++ran;
            if (!ok) ++failures;
        }
        if (edit) DestroyWindow(edit);
        FreeLibrary(dll);
    }
done:
    if (!ran) printf("fex-x64-richchild: setup failed %lu\n", GetLastError());
    if (old) SelectObject(dc, old);
    if (dib) DeleteObject(dib);
    if (dc) DeleteDC(dc);
    if (host) DestroyWindow(host);
    if (base) DestroyWindow(base);
    printf("fex-x64-richchild: %s phases=%d failures=%d calibrated-screen-samples=%u\n",
           ran && !failures ? "ok" : "FAILED", ran, failures, screen_samples);
    return !ran || failures;
}
