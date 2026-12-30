/* SPDX-License-Identifier: LGPL-2.1-or-later
 * One run-file invocation, two Win32 processes, one layered host. Like
 * d3d11-host.c + d3d11-window.c --child, but no second runner or FindWindow.
 * Only fex-x64-cross.py can decide PASS from the window server's diagnostics.
 * Link with -ld3d11 -ldxguid -lgdi32 -luser32.
 */
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { HOST_W = 640, HOST_H = 480, FRAME_W = 240, FRAME_H = 140, PHASE = WM_APP + 1 };
static const WCHAR host_class[] = L"FineWineCrossHost";
static RECT bounds[] = {{40, 60, 280, 200}, {300, 260, 620, 460}};
static unsigned int phases = 2, observed;
static DWORD child_pid;
static HWND child_window;

/* Slots are local to each Obelisk connection. Both processes keep slot 1
 * occupied, and the presenter also has a small top-level at the host's slot. */
static ULONG slot(HWND hwnd)
{
    return HandleToULong(GetPropW(hwnd, L"__wine_obelisk_window"));
}

static HWND decoy(int y, int width, ULONG expected)
{
    HWND hwnd = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, L"STATIC", L"", WS_POPUP | SS_GRAYRECT,
                                24, y, width, 48, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (!hwnd) return NULL;
    ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    UpdateWindow(hwnd);
    if (IsWindowVisible(hwnd) && slot(hwnd) == expected) return hwnd;
    fprintf(stderr, "fex-x64-cross: decoy slot %lu, expected %lu\n", slot(hwnd), expected);
    DestroyWindow(hwnd);
    return NULL;
}

static void pump(void)
{
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
}

static void pump_for(DWORD ms)
{
    DWORD start = GetTickCount();
    while (GetTickCount() - start < ms) { pump(); Sleep(10); }
}

static LRESULT CALLBACK host_proc(HWND host, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == PHASE)
    {
        HWND child = (HWND)lp;
        DWORD pid;
        RECT rect;
        if (wp != observed || wp >= phases || !GetWindowThreadProcessId(child, &pid) || pid != child_pid ||
            GetParent(child) != host || !IsWindowVisible(child) || !GetClientRect(child, &rect)) return 0;
        MapWindowPoints(child, host, (POINT *)&rect, 2);
        if (!EqualRect(&rect, &bounds[wp]) || (child_window && child_window != child)) return 0;
        child_window = child;
        printf("fex-x64-cross: phase=%u rect=%ld,%ld %ldx%ld\n", observed++, rect.left, rect.top,
               rect.right - rect.left, rect.bottom - rect.top);
        /* WSD snapshots counters one second after show. Re-arm that sample
         * for each position, even if device creation took longer than 1 s. */
        ShowWindow(host, SW_HIDE);
        ShowWindow(host, SW_SHOWNOACTIVATE);
        return 1;
    }
    return DefWindowProcW(host, msg, wp, lp);
}

static BOOL paint_strip(HWND host)
{
    BITMAPINFO info = {0};
    BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
    SIZE size = {HOST_W, HOST_H};
    POINT zero = {0};
    HDC dc = CreateCompatibleDC(NULL);
    HBITMAP dib, old;
    DWORD *bits;
    BOOL ok = FALSE;
    if (!dc) return FALSE;
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = HOST_W;
    info.bmiHeader.biHeight = -HOST_H;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    dib = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&bits, NULL, 0);
    if (dib && (old = SelectObject(dc, dib)))
    {
        memset(bits, 0, HOST_W * HOST_H * sizeof(*bits));
        for (int i = 0; i < HOST_W * 24; ++i) bits[i] = 0xff204060;
        ok = UpdateLayeredWindow(host, NULL, NULL, &size, dc, &zero, 0, &blend, ULW_ALPHA);
        SelectObject(dc, old);
    }
    if (dib) DeleteObject(dib);
    DeleteDC(dc);
    return ok;
}

static BOOL readback(ID3D11DeviceContext *ctx, ID3D11Texture2D *back, ID3D11Texture2D *copy, UINT phase)
{
    static const BYTE expected[][4] = {{255, 0, 255, 255}, {0, 255, 255, 255}};
    D3D11_MAPPED_SUBRESOURCE map;
    BOOL ok = TRUE;
    ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)copy, (ID3D11Resource *)back);
    if (ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)copy, 0, D3D11_MAP_READ, 0, &map) != S_OK) return FALSE;
    for (UINT y = 0; ok && y < FRAME_H; ++y)
    {
        const BYTE *row = (BYTE *)map.pData + y * map.RowPitch;
        for (UINT x = 0; x < FRAME_W; ++x)
            if (memcmp(row + 4 * x, expected[phase], 4)) { ok = FALSE; break; }
    }
    ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)copy, 0);
    return ok;
}

#define CHECK(call) do { HRESULT hr = (call); if (hr != S_OK) { \
    fprintf(stderr, "fex-x64-cross: %s returned 0x%08lx\n", #call, (ULONG)hr); goto done; \
} } while (0)
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)

static int render(HWND host, DWORD parent_pid)
{
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    const float colors[][4] = {{1, 0, 1, 1}, {0, 1, 1, 1}};
    DXGI_SWAP_CHAIN_DESC swap = {0};
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *ctx = NULL;
    IDXGISwapChain *chain = NULL;
    ID3D11Texture2D *back = NULL, *copy = NULL;
    ID3D11RenderTargetView *rt = NULL;
    WCHAR name[64];
    DWORD pid;
    HWND first, collision = NULL, child = NULL;
    int result = 1;

    if (!GetWindowThreadProcessId(host, &pid) || pid != parent_pid || pid == GetCurrentProcessId() ||
        !GetClassNameW(host, name, ARRAYSIZE(name)) || wcscmp(name, host_class)) return 2;
    first = decoy(160, 80, 1);
    if (!first) return 3;
    collision = decoy(224, 96, 2);
    if (!collision || slot(host) != slot(collision)) goto done;
    child = CreateWindowW(L"STATIC", L"", WS_CHILD | WS_VISIBLE, bounds[0].left, bounds[0].top,
                          FRAME_W, FRAME_H, host, NULL, GetModuleHandleW(NULL), NULL);
    if (!child || GetAncestor(child, GA_ROOT) != host) goto done;
    swap.OutputWindow = child;
    swap.Windowed = TRUE;
    swap.BufferCount = 2;
    swap.BufferDesc.Width = FRAME_W;
    swap.BufferDesc.Height = FRAME_H;
    swap.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    swap.SampleDesc.Count = 1;
    swap.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    CHECK(D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
          D3D11_SDK_VERSION, &swap, &chain, &device, NULL, &ctx));
    CHECK(IDXGISwapChain_GetBuffer(chain, 0, &IID_ID3D11Texture2D, (void **)&back));
    CHECK(ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)back, NULL, &rt));
    ID3D11Texture2D_GetDesc(back, &desc);
    if (desc.Width != FRAME_W || desc.Height != FRAME_H || desc.Format != swap.BufferDesc.Format) goto done;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.BindFlags = desc.MiscFlags = 0;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &copy));

    for (UINT step = 0; step < phases; ++step)
    {
        RECT r = bounds[step];
        /* Keep the same buffers: WSD must follow the HWND, not the texture size. */
        if (step && !MoveWindow(child, r.left, r.top, r.right - r.left, r.bottom - r.top, FALSE)) goto done;
        DWORD_PTR accepted = 0;
        if (!SendMessageTimeoutW(host, PHASE, step, (LPARAM)child, SMTO_ABORTIFHUNG, 5000, &accepted) ||
            !accepted) goto done;
        for (UINT frame = 0; frame < 18; ++frame)
        {
            pump();
            ID3D11DeviceContext_ClearRenderTargetView(ctx, rt, colors[step]);
            if (!frame && !readback(ctx, back, copy, step))
            {
                fprintf(stderr, "fex-x64-cross: phase %u back-buffer mismatch\n", step);
                goto done;
            }
            CHECK(IDXGISwapChain_Present(chain, 1, 0));
            Sleep(75);
        }
    }
    CHECK(ID3D11Device_GetDeviceRemovedReason(device));
    result = 0;
done:
    RELEASE(rt);
    RELEASE(copy);
    RELEASE(back);
    RELEASE(chain);
    RELEASE(ctx);
    RELEASE(device);
    /* Detach the real child while both same-slot top-levels still exist. */
    if (child && !DestroyWindow(child)) result = 4;
    if (collision && !DestroyWindow(collision)) result = 4;
    if (!DestroyWindow(first)) result = 4;
    return result;
}

static int run_host(BOOL opaque)
{
    WNDCLASSW cls = {0};
    STARTUPINFOW si = {0};
    PROCESS_INFORMATION pi = {0};
    WCHAR path[MAX_PATH], line[256];
    DWORD length, start, code = 1;
    HWND first, host;
    int result = 1;

    cls.lpfnWndProc = host_proc;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpszClassName = host_class;
    cls.hbrBackground = GetStockObject(BLACK_BRUSH);
    if (!RegisterClassW(&cls)) return 1;
    first = decoy(96, 64, 1);
    if (!first) return 1;
    host = CreateWindowExW(WS_EX_NOACTIVATE | (opaque ? 0 : WS_EX_LAYERED), host_class, L"FineWine Cross",
                           WS_POPUP, 160, 180, HOST_W, HOST_H, NULL, NULL, cls.hInstance, NULL);
    if (!host) goto done;
    if (!opaque && !paint_strip(host)) goto done;
    ShowWindow(host, SW_SHOWNOACTIVATE);
    UpdateWindow(host);
    if (!IsWindowVisible(host) || slot(host) != 2 || !GetModuleHandleW(L"wineobelisk.drv")) goto done;
    /* The macOS shown event has only a slot. Give it an unambiguous interval
     * before the presenter can create its own window with the same number. */
    pump_for(100);
    length = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    if (!length || length >= ARRAYSIZE(path)) goto done;
    swprintf(line, ARRAYSIZE(line), L"cross.exe --child %llu %lu %ld %ld %ld %ld %u",
             (unsigned long long)(UINT_PTR)host, GetCurrentProcessId(), bounds[0].left, bounds[0].top,
             bounds[1].left, bounds[1].top, phases);
    si.cb = sizeof(si);
    if (!CreateProcessW(path, line, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) goto done;
    CloseHandle(pi.hThread);
    child_pid = pi.dwProcessId;
    start = GetTickCount();
    /* A blocking wait here deadlocks cross-process window creation and painting. */
    while (GetTickCount() - start < 45000)
    {
        DWORD status = MsgWaitForMultipleObjects(1, &pi.hProcess, FALSE, 100, QS_ALLINPUT);
        if (status == WAIT_OBJECT_0) break;
        if (status == WAIT_FAILED) break;
        pump();
    }
    if (WaitForSingleObject(pi.hProcess, 0) != WAIT_OBJECT_0)
    {
        fprintf(stderr, "fex-x64-cross: child timed out\n");
        TerminateProcess(pi.hProcess, 5);
        goto done;
    }
    if (!GetExitCodeProcess(pi.hProcess, &code) || code || observed != phases || IsWindow(child_window))
    {
        fprintf(stderr, "fex-x64-cross: child exit=%lu observed=%u/%u\n", code, observed, phases);
        goto done;
    }
    /* Leave the host alive for asynchronous child-plane detachment. */
    pump_for(200);
    result = 0;
done:
    if (pi.hProcess) CloseHandle(pi.hProcess);
    if (host && !DestroyWindow(host)) result = 1;
    if (!DestroyWindow(first)) result = 1;
    if (!result) printf("fex-x64-cross: SUBMITTED parent=%lu child=%lu hwnd=%lu phases=%u destroyed=1\n",
                        GetCurrentProcessId(), child_pid, HandleToULong(child_window), phases);
    return result;
}

static BOOL position(RECT *r, const char *x, const char *y)
{
    char *end;
    long left = strtol(x, &end, 10), top;
    if (!*x || *end || left < 0 || left > HOST_W - (r->right - r->left)) return FALSE;
    top = strtol(y, &end, 10);
    if (!*y || *end || top < 0 || top > HOST_H - (r->bottom - r->top)) return FALSE;
    return OffsetRect(r, left - r->left, top - r->top);
}

int main(int argc, char **argv)
{
    BOOL opaque = FALSE;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (argc == 9 && !strcmp(argv[1], "--child"))
    {
        if (!position(&bounds[0], argv[4], argv[5]) || !position(&bounds[1], argv[6], argv[7])) return 2;
        if (!strcmp(argv[8], "1")) phases = 1;
        else if (strcmp(argv[8], "2")) return 2;
        return render((HWND)(UINT_PTR)strtoull(argv[2], NULL, 10), strtoul(argv[3], NULL, 10));
    }
    for (int i = 1; i < argc; ++i)
    {
        if (!strcmp(argv[i], "--opaque")) opaque = TRUE;
        else if (!strcmp(argv[i], "--stationary")) phases = 1;
        else if (i + 2 < argc && (!strcmp(argv[i], "--offset") || !strcmp(argv[i], "--move-to")))
        {
            if (!position(&bounds[!strcmp(argv[i], "--move-to")], argv[i + 1], argv[i + 2])) return 2;
            i += 2;
        }
        else return 2;
    }
    return run_host(opaque);
}
