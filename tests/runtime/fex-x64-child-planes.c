/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run once without arguments. Link with -ld3d11 -ldxguid -lgdi32 -luser32.
 * Neptune passes the exact HWND for a WS_CHILD owned by the calling process,
 * even if the root is local. Use two foreign presenters so they also have
 * independent WSD connections, buffer namespaces and disconnects. Only WSD
 * can attest that both children were shown, not just submitted to DXGI.
 */
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { LEFT, RIGHT, COUNT };
enum { IDLE, PRIME, BOTH, HIDE_LEFT, SHOW_LEFT, RESIZE_RIGHT, RIGHT_ONLY, STOP };
enum { WIDTH = 192, HEIGHT = 128, HOLD_MS = 2000, TIMEOUT_MS = 45000 };
static const char *const phases[] = {"idle", "prime", "both", "hide-left", "show-left", "resize-right", "right-only"};
static const char *const names[] = {"left", "right"};
static const WCHAR host_class[] = L"FineWineChildPlanes";
static const RECT initial[] = {{16, 16, 208, 144}, {224, 40, 416, 168}};
static const RECT resized = {256, 16, 400, 112};

/* One unnamed, inherited mapping. The host posts a command, the worker
 * publishes its cumulative DXGI results by returning the mailbox to IDLE. */
struct plane {
    LONG command;
    HWND hwnd;
    UINT calls, ok, statuses, errors;
    HRESULT last;
};
struct run {
    HWND host;
    DWORD owner;
    ULONGLONG deadline;
    struct plane planes[COUNT];
};

static void pump(DWORD ms)
{
    ULONGLONG end = GetTickCount64() + ms;
    MSG msg;
    do {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        Sleep(10);
    } while (GetTickCount64() < end);
}

/* RGBA8: red | magenta on the left, cyan over green on the right. Move a
 * white tab along the bottom each phase to distinguish fresh frames. */
static DWORD pixels[HEIGHT][WIDTH];
static void pattern(UINT side, UINT phase)
{
    for (UINT y = 0; y < HEIGHT; ++y)
        for (UINT x = 0; x < WIDTH; ++x)
            pixels[y][x] = side == LEFT ? (x < WIDTH / 2 ? 0xff0000ff : 0xffff00ff)
                                       : (y < HEIGHT / 2 ? 0xffffff00 : 0xff00ff00);
    for (UINT y = HEIGHT - 12; y < HEIGHT; ++y)
        memset(&pixels[y][(phase - 1) * 32 + 8], 0xff, 16 * sizeof(DWORD));
}

static HRESULT readback(ID3D11DeviceContext *ctx, ID3D11Texture2D *back, ID3D11Texture2D *copy)
{
    D3D11_MAPPED_SUBRESOURCE map;
    HRESULT hr;
    ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)copy, (ID3D11Resource *)back);
    hr = ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)copy, 0, D3D11_MAP_READ, 0, &map);
    if (hr != S_OK) return hr;
    for (UINT y = 0; y < HEIGHT; ++y)
        if (memcmp((BYTE *)map.pData + y * map.RowPitch, pixels[y], sizeof(pixels[y]))) { hr = E_FAIL; break; }
    ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)copy, 0);
    return hr;
}

#define CHECK(call) do { HRESULT hr = (call); if (hr != S_OK) { \
    fprintf(stderr, "fex-x64-child-planes: %s %s returned 0x%08lx\n", names[side], #call, (ULONG)hr); goto done; \
} } while (0)
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)

static int render(struct run *run, UINT side)
{
    struct plane *p = &run->planes[side];
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    DXGI_SWAP_CHAIN_DESC swap = {0};
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *ctx = NULL;
    IDXGISwapChain *chain = NULL;
    ID3D11Texture2D *back = NULL, *copy = NULL;
    WCHAR name[64];
    DWORD pid;
    int result = 1;

    if (!GetWindowThreadProcessId(run->host, &pid) || pid != run->owner || pid == GetCurrentProcessId() ||
        !GetClassNameW(run->host, name, ARRAYSIZE(name)) || wcscmp(name, host_class) ||
        !GetPropW(run->host, L"__fw_surface")) return 2;
    p->hwnd = CreateWindowW(L"STATIC", L"", WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS,
                            initial[side].left, initial[side].top, WIDTH, HEIGHT,
                            run->host, NULL, GetModuleHandleW(NULL), NULL);
    if (!p->hwnd) return 3;
    swap.OutputWindow = p->hwnd;
    swap.Windowed = TRUE;
    swap.BufferCount = 2;
    swap.BufferDesc.Width = WIDTH;
    swap.BufferDesc.Height = HEIGHT;
    swap.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    swap.SampleDesc.Count = 1;
    swap.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    CHECK(D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
          D3D11_SDK_VERSION, &swap, &chain, &device, NULL, &ctx));
    CHECK(IDXGISwapChain_GetBuffer(chain, 0, &IID_ID3D11Texture2D, (void **)&back));
    ID3D11Texture2D_GetDesc(back, &desc);
    if (desc.Width != WIDTH || desc.Height != HEIGHT || desc.Format != swap.BufferDesc.Format) goto done;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.BindFlags = desc.MiscFlags = 0;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &copy));

    for (;;)
    {
        LONG phase = InterlockedCompareExchange(&p->command, IDLE, IDLE);
        if (GetTickCount64() >= run->deadline || !IsWindow(run->host)) goto done;
        if (phase == IDLE) { pump(20); continue; }
        if (phase == STOP) break;
        if (side == LEFT && phase == HIDE_LEFT) ShowWindow(p->hwnd, SW_HIDE);
        else
        {
            if (side == LEFT && phase == SHOW_LEFT) ShowWindow(p->hwnd, SW_SHOWNOACTIVATE);
            /* Keep the original texture. WSD must follow the child client rect. */
            if (side == RIGHT && phase == RESIZE_RIGHT &&
                !SetWindowPos(p->hwnd, NULL, resized.left, resized.top, resized.right - resized.left,
                              resized.bottom - resized.top, SWP_NOACTIVATE | SWP_NOZORDER)) goto done;
            pattern(side, phase);
            for (UINT frame = 0; frame < (phase == PRIME ? 1u : 20u); ++frame)
            {
                ID3D11DeviceContext_UpdateSubresource(ctx, (ID3D11Resource *)back, 0, NULL, pixels, sizeof(pixels[0]), 0);
                if (!frame) CHECK(readback(ctx, back, copy));
                ++p->calls;
                p->last = IDXGISwapChain_Present(chain, 1, 0);
                if (p->last == S_OK) ++p->ok;
                else if (FAILED(p->last)) ++p->errors;
                else ++p->statuses;
                if (p->last != S_OK) CHECK(p->last);
                pump(40);
            }
        }
        InterlockedExchange(&p->command, IDLE);
    }
    CHECK(ID3D11Device_GetDeviceRemovedReason(device));
    result = 0;
done:
    RELEASE(copy);
    RELEASE(back);
    RELEASE(chain);
    RELEASE(ctx);
    RELEASE(device);
    if (!DestroyWindow(p->hwnd)) result = 4;
    return result;
}

static BOOL launch(HANDLE mapping, UINT side, PROCESS_INFORMATION *pi)
{
    STARTUPINFOW si = {0};
    WCHAR path[MAX_PATH], line[96];
    DWORD len = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    if (!len || len >= ARRAYSIZE(path)) return FALSE;
    swprintf(line, ARRAYSIZE(line), L"planes.exe --child %llu %u", (unsigned long long)(UINT_PTR)mapping, side);
    si.cb = sizeof(si);
    if (!CreateProcessW(path, line, NULL, NULL, TRUE, 0, NULL, NULL, &si, pi)) return FALSE;
    CloseHandle(pi->hThread);
    return TRUE;
}

/* A blocking process wait can deadlock cross-process window creation and teardown. */
static BOOL await_phase(struct run *run, PROCESS_INFORMATION *pi, UINT side, UINT phase)
{
    struct plane *p = &run->planes[side];
    const RECT *expected = side == RIGHT && phase >= RESIZE_RIGHT ? &resized : &initial[side];
    DWORD pid, code;
    RECT rect;
    BOOL visible;
    for (;;)
    {
        DWORD status = WaitForSingleObject(pi->hProcess, 0);
        if (status == WAIT_OBJECT_0)
        {
            if (!GetExitCodeProcess(pi->hProcess, &code)) return FALSE;
            printf("fex-x64-child-planes: %s exit=%lu destroyed=%d\n", names[side], code, !IsWindow(p->hwnd));
            if (phase == STOP) return !code && !IsWindow(p->hwnd);
            break;
        }
        if (status != WAIT_TIMEOUT || GetTickCount64() >= run->deadline) return FALSE;
        if (InterlockedCompareExchange(&p->command, IDLE, IDLE) == IDLE) break;
        pump(20);
    }
    printf("fex-x64-child-planes: phase=%s %s pid=%lu hwnd=%lu calls=%u ok=%u statuses=%u errors=%u last=0x%08lx\n",
           phases[phase], names[side], pi->dwProcessId, HandleToULong(p->hwnd), p->calls, p->ok,
           p->statuses, p->errors, (ULONG)p->last);
    if (!GetWindowThreadProcessId(p->hwnd, &pid) || pid != pi->dwProcessId ||
        GetParent(p->hwnd) != run->host || GetAncestor(p->hwnd, GA_ROOT) != run->host ||
        !GetClientRect(p->hwnd, &rect)) return FALSE;
    MapWindowPoints(p->hwnd, run->host, (POINT *)&rect, 2);
    visible = IsWindowVisible(p->hwnd);
    printf("fex-x64-child-planes: %s visible=%d rect=%ld,%ld %ldx%ld\n", names[side], visible,
           rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top);
    return EqualRect(&rect, expected) && visible == !(side == LEFT && phase == HIDE_LEFT) && p->calls && p->ok == p->calls;
}

static int run_host(struct run *run, HANDLE mapping)
{
    WNDCLASSW wc = {0};
    PROCESS_INFORMATION pi[COUNT] = {0};
    int result = 1;
    wc.lpfnWndProc = DefWindowProcW;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = host_class;
    wc.hbrBackground = GetStockObject(BLACK_BRUSH);
    if (!RegisterClassW(&wc)) return 1;
    run->owner = GetCurrentProcessId();
    run->deadline = GetTickCount64() + TIMEOUT_MS;
    run->host = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, host_class, L"FineWine child planes",
                                WS_POPUP, 96, 96, 432, 184, NULL, NULL, wc.hInstance, NULL);
    if (!run->host) return 1;
    ShowWindow(run->host, SW_SHOWNOACTIVATE);
    UpdateWindow(run->host);
    ULONG slot = HandleToULong(GetPropW(run->host, L"__wine_obelisk_window"));
    if (!IsWindowVisible(run->host) || !slot || !GetModuleHandleW(L"wineobelisk.drv")) goto done;
    printf("fex-x64-child-planes: owner=%lu root=%lu slot=%lu\n", run->owner, HandleToULong(run->host), slot);
    if (!launch(mapping, LEFT, &pi[LEFT])) goto done;
    for (UINT phase = PRIME; phase <= RIGHT_ONLY; ++phase)
    {
        /* Give the old one-plane server a deterministic first claimant. */
        if (phase == BOTH && !launch(mapping, RIGHT, &pi[RIGHT])) goto done;
        if (phase == RIGHT_ONLY)
        {
            InterlockedExchange(&run->planes[LEFT].command, STOP);
            if (!await_phase(run, &pi[LEFT], LEFT, STOP)) goto done;
        }
        UINT start = phase == RIGHT_ONLY ? RIGHT : LEFT, end = phase == PRIME ? RIGHT : COUNT;
        for (UINT side = start; side < end; ++side) InterlockedExchange(&run->planes[side].command, phase);
        for (UINT side = start; side < end; ++side)
            if (!await_phase(run, &pi[side], side, phase)) goto done;
        if (phase == PRIME) continue;
        printf("fex-x64-child-planes: phase=%s hold=%ums\n", phases[phase], HOLD_MS);
        pump(HOLD_MS);
    }
    InterlockedExchange(&run->planes[RIGHT].command, STOP);
    if (!await_phase(run, &pi[RIGHT], RIGHT, STOP)) goto done;
    pump(200);
    result = 0;
done:
    for (UINT side = 0; side < COUNT; ++side)
        if (pi[side].hProcess)
        {
            if (WaitForSingleObject(pi[side].hProcess, 0) == WAIT_TIMEOUT) TerminateProcess(pi[side].hProcess, 5);
            CloseHandle(pi[side].hProcess);
        }
    if (!DestroyWindow(run->host)) result = 1;
    puts(result ? "fex-x64-child-planes: FAILED" : "fex-x64-child-planes: SUBMITTED");
    return result;
}

int main(int argc, char **argv)
{
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    HANDLE mapping;
    struct run *run;
    int result;
    setvbuf(stdout, NULL, _IONBF, 0);
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (argc == 1) mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, sizeof(*run), NULL);
    else if (argc == 4 && !strcmp(argv[1], "--child") && (!strcmp(argv[3], "0") || !strcmp(argv[3], "1")))
        mapping = (HANDLE)(UINT_PTR)strtoull(argv[2], NULL, 10);
    else return 2;
    if (!mapping) return 1;
    run = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*run));
    if (!run) { CloseHandle(mapping); return 1; }
    result = argc == 1 ? run_host(run, mapping) : render(run, argv[3][0] - '0');
    UnmapViewOfFile(run);
    CloseHandle(mapping);
    return result;
}
