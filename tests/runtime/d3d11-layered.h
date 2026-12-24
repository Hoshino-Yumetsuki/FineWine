/* A per-pixel host shared by the local and cross-process DXMT tests.
 * The opaque strip lets the observer distinguish an empty host from no window. */
#define SET_HOST_ALPHA (WM_APP + 1)

static BOOL paint_host(HWND hwnd, BYTE format)
{
    BITMAPINFO info = {{sizeof(BITMAPINFOHEADER), 640, -480, 1, 32, BI_RGB}};
    BLENDFUNCTION blend = {AC_SRC_OVER, 0, format ? 255 : 192, format};
    SIZE size = {640, 480};
    POINT origin = {0, 0};
    HBITMAP bitmap, old;
    DWORD *pixels;
    HDC dc = CreateCompatibleDC(NULL);
    BOOL ok;

    if (!dc) return FALSE;
    bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&pixels, NULL, 0);
    if (!bitmap) { DeleteDC(dc); return FALSE; }
    old = SelectObject(dc, bitmap);
    memset(pixels, 0, size.cx * size.cy * 4);
    for (int i = 0; i < size.cx * 24; i++) pixels[i] = 0xff204060;
    ok = UpdateLayeredWindow(hwnd, NULL, NULL, &size, dc, &origin, 0, &blend, ULW_ALPHA);
    SelectObject(dc, old);
    DeleteObject(bitmap);
    DeleteDC(dc);
    return ok;
}

static LRESULT CALLBACK host_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == SET_HOST_ALPHA) return paint_host(hwnd, (BYTE)wp);
    return DefWindowProcA(hwnd, msg, wp, lp);
}

static HWND create_layered_host(void)
{
    WNDCLASSA cls = {0};
    HWND hwnd;

    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    cls.lpfnWndProc = host_proc;
    cls.hInstance = GetModuleHandleA(NULL);
    cls.lpszClassName = "FineWineLayeredHost";
    if (!RegisterClassA(&cls)) return NULL;
    hwnd = CreateWindowExA(WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_NOACTIVATE, cls.lpszClassName,
                           "Layered host", WS_POPUP, 160, 180, 640, 480, NULL, NULL, cls.hInstance, NULL);
    if (!hwnd || !paint_host(hwnd, AC_SRC_ALPHA)) return NULL;
    ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    return hwnd;
}
