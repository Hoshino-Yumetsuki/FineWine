/* Direct3D 11 drawing into a window through a swap chain, the way every game does it: create
 * the window, device and swap chain, clear to a colour, present a few frames, and read the
 * back buffer to see the colour is there. Prints "d3d11-window: ok" or what went wrong.
 * Usage: d3d11-window.exe [x y [width height [seconds [sync interval]]]]  (the window's position, the size of
 * the swap chain's buffers when it is not to be the window's, and how long to keep presenting).
 * --child presents in another process's layered host. --local-child makes the same host here. */
#define _WIN32_WINNT 0x0a00
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <stdio.h>
#include <stdlib.h>
#include "d3d11-layered.h"

/* Transparent corners in the buffer, not an HWND region or a macOS corner mask. */
static void clear_corners(ID3D11DeviceContext *ctx, ID3D11Texture2D *back, UINT width, UINT height)
{
    static const DWORD clear[48 * 48];
    for (int i = 0; i < 4; ++i)
    {
        UINT x = (i & 1) ? width - 48 : 0, y = (i & 2) ? height - 48 : 0;
        D3D11_BOX box = {x, y, 0, x + 48, y + 48, 1};
        ID3D11DeviceContext_UpdateSubresource(ctx, (ID3D11Resource *)back, 0, &box, clear, 48 * 4, 0);
    }
}

int main(int argc, char **argv)
{
    WNDCLASSA cls = { 0 };
    DXGI_SWAP_CHAIN_DESC desc = { 0 };
    D3D11_TEXTURE2D_DESC tex_desc;
    D3D11_MAPPED_SUBRESOURCE map;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *ctx = NULL;
    IDXGISwapChain *swap = NULL;
    ID3D11Texture2D *back = NULL, *copy = NULL;
    ID3D11RenderTargetView *rtv = NULL;
    const float colour[4] = { 0.0f, 0.5f, 1.0f, 1.0f };
    int x = argc > 2 ? atoi(argv[1]) : 120, y = argc > 2 ? atoi(argv[2]) : 120, i, ok = 0;
    unsigned char *p;
    HRESULT hr;
    HWND hwnd, host = NULL;
    MSG msg;

    BOOL local = argc == 2 && !strcmp(argv[1], "--local-child");
    if (local)
    {
        if (!(host = create_layered_host())) return 1;
    }
    else if (argc == 2 && !strcmp(argv[1], "--child"))
    {
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        for (i = 0; i < 100 && !host; i++)
        {
            host = FindWindowA("FineWineLayeredHost", NULL);
            if (!host) Sleep(50);
        }
        if (!host) return 1;
    }

    cls.lpfnWndProc = DefWindowProcA;
    cls.hInstance = GetModuleHandleA(NULL);
    cls.lpszClassName = "FineWineD3D11Window";
    RegisterClassA(&cls);
    /* D3D11_WINDOW_LAYERED requests a layered but fully opaque top-level window. */
    if (host)
        hwnd = CreateWindowA(cls.lpszClassName, "GPU child", WS_CHILD, 40, 60, 240, 140, host, NULL, cls.hInstance, NULL);
    else
    {
        const char *layered = getenv("D3D11_WINDOW_LAYERED");
        hwnd = CreateWindowExA(layered ? WS_EX_LAYERED : 0, cls.lpszClassName, "Direct3D 11 window",
                               (layered ? WS_POPUP : WS_OVERLAPPEDWINDOW) | WS_VISIBLE, x, y, 480, 320, NULL, NULL, cls.hInstance, NULL);
        if (layered && hwnd) SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
    }

    desc.BufferCount = 2;
    desc.BufferDesc.Width = argc > 4 ? atoi(argv[3]) : 480;
    desc.BufferDesc.Height = argc > 4 ? atoi(argv[4]) : 320;
    desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.OutputWindow = hwnd;
    desc.SampleDesc.Count = 1;
    desc.Windowed = TRUE;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    hr = D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0, D3D11_SDK_VERSION, &desc, &swap, &device, NULL, &ctx);
    if (FAILED(hr)) { printf("d3d11-window: no device and swap chain (%#lx)\n", hr); return 1; }
    if (FAILED(hr = IDXGISwapChain_GetBuffer(swap, 0, &IID_ID3D11Texture2D, (void **)&back))) { printf("d3d11-window: no back buffer (%#lx)\n", hr); return 1; }
    if (FAILED(hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)back, NULL, &rtv))) { printf("d3d11-window: no render target (%#lx)\n", hr); return 1; }

    for (i = 0; i < 20; i++)
    {
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
        ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv, NULL);
        ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, colour);
        if (FAILED(hr = IDXGISwapChain_Present(swap, 1, 0))) { printf("d3d11-window: present failed (%#lx)\n", hr); return 1; }
    }
    if (getenv("D3D11_WINDOW_RECREATE"))
    {
        IDXGIDevice *dxgi_dev = NULL;
        IDXGIAdapter *adapter = NULL;
        IDXGIFactory *factory = NULL;
        IDXGISwapChain *swap2 = NULL;
        ID3D11Texture2D *back2 = NULL;
        ID3D11RenderTargetView *rtv2 = NULL;

        if (FAILED(hr = ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi_dev)) ||
            FAILED(hr = IDXGIDevice_GetAdapter(dxgi_dev, &adapter)) ||
            FAILED(hr = IDXGIAdapter_GetParent(adapter, &IID_IDXGIFactory, (void **)&factory)))
        {
            printf("d3d11-window: no dxgi factory (%#lx)\n", hr);
            return 1;
        }
        desc.BufferDesc.Width = 640;
        desc.BufferDesc.Height = 480;
        hr = IDXGIFactory_CreateSwapChain(factory, (IUnknown *)device, &desc, &swap2);
        IDXGIFactory_Release(factory);
        IDXGIAdapter_Release(adapter);
        IDXGIDevice_Release(dxgi_dev);
        if (FAILED(hr)) { printf("d3d11-window: second swap chain failed (%#lx)\n", hr); return 1; }
        if (FAILED(hr = IDXGISwapChain_GetBuffer(swap2, 0, &IID_ID3D11Texture2D, (void **)&back2))) { printf("d3d11-window: no second back buffer (%#lx)\n", hr); return 1; }
        if (FAILED(hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)back2, NULL, &rtv2))) { printf("d3d11-window: no second render target (%#lx)\n", hr); return 1; }

        for (i = 0; i < 5; i++)
        {
            while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
            ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv2, NULL);
            ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv2, colour);
            if (FAILED(hr = IDXGISwapChain_Present(swap2, 1, 0))) { printf("d3d11-window: second present failed (%#lx)\n", hr); return 1; }
        }
        ID3D11RenderTargetView_Release(rtv);
        ID3D11Texture2D_Release(back);
        IDXGISwapChain_Release(swap);
        swap = swap2;
        back = back2;
        rtv = rtv2;
        for (i = 0; i < 5; i++)
        {
            while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
            ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv, NULL);
            ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, colour);
            if (FAILED(hr = IDXGISwapChain_Present(swap, 1, 0))) { printf("d3d11-window: post-release present failed (%#lx)\n", hr); return 1; }
        }
    }
    ID3D11Texture2D_GetDesc(back, &tex_desc);
    tex_desc.Usage = D3D11_USAGE_STAGING; tex_desc.BindFlags = 0; tex_desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; tex_desc.MiscFlags = 0;
    if (SUCCEEDED(ID3D11Device_CreateTexture2D(device, &tex_desc, NULL, &copy)))
    {
        if (host) clear_corners(ctx, back, tex_desc.Width, tex_desc.Height);
        ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)copy, (ID3D11Resource *)back);
        if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)copy, 0, D3D11_MAP_READ, 0, &map)))
        {
            p = (unsigned char *)map.pData + (tex_desc.Height / 2) * map.RowPitch + (tex_desc.Width / 2) * 4;
            ok = p[0] == 0 && p[1] >= 126 && p[1] <= 129 && p[2] == 255 && p[3] == 255;
            if (!ok) printf("d3d11-window: back buffer is %u,%u,%u,%u\n", p[0], p[1], p[2], p[3]);
            if (host) for (i = 0; i < 4; i++)
            {
                UINT x = (i & 1) ? tex_desc.Width - 2 : 1, y = (i & 2) ? tex_desc.Height - 2 : 1;
                p = (unsigned char *)map.pData + y * map.RowPitch + x * 4;
                if (p[3]) { printf("d3d11-window: corner %d alpha %u\n", i, p[3]); ok = 0; }
            }
            ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)copy, 0);
        }
    }
    /* stays up long enough to be looked at, still presenting when asked to for longer */
    if (host)
    {
        /* Only the remote test exercises the hidden/move/resize sequence.
         * In both tests, change just the host's blend mode on the last two steps. */
        for (int step = local ? 4 : 0; step < 7; step++)
        {
            DWORD_PTR result;
            if (step == 1 || step == 4) ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            if (step == 2 && !MoveWindow(hwnd, 300, 260, 320, 200, FALSE)) return 1;
            if (step == 3) ShowWindow(hwnd, SW_HIDE);
            if (step >= 5 && (!SendMessageTimeoutA(host, SET_HOST_ALPHA, step == 5 ? 0 : AC_SRC_ALPHA,
                                                    0, SMTO_ABORTIFHUNG, 3000, &result) || !result)) return 1;
            DWORD start = GetTickCount();
            while (GetTickCount() - start < 600)
            {
                while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&msg);
                ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, colour);
                clear_corners(ctx, back, tex_desc.Width, tex_desc.Height);
                if (FAILED(IDXGISwapChain_Present(swap, 1, 0))) return 1;
                Sleep(10);
            }
        }
        if (local)
        {
            /* Toggling WS_EX_LAYERED resets ULW. Whole-window opacity must not
             * turn on the per-pixel marker, even when the alpha is below 255. */
            LONG style = GetWindowLongA(host, GWL_EXSTYLE);
            POINT pos = {165, 180};
            if (!UpdateLayeredWindow(host, NULL, &pos, NULL, NULL, NULL, 0, NULL, 0) ||
                !GetPropA(host, "__wine_mac_src_alpha")) return 1;
            SetWindowLongA(host, GWL_EXSTYLE, style & ~WS_EX_LAYERED);
            if (GetPropA(host, "__wine_mac_src_alpha")) return 1;
            SetWindowLongA(host, GWL_EXSTYLE, style);
            if (!SetLayeredWindowAttributes(host, 0, 192, LWA_ALPHA) || GetPropA(host, "__wine_mac_src_alpha") ||
                !SetLayeredWindowAttributes(host, 0, 255, LWA_ALPHA) || GetPropA(host, "__wine_mac_src_alpha")) return 1;
        }
        DestroyWindow(hwnd);
        if (copy) ID3D11Texture2D_Release(copy);
        ID3D11RenderTargetView_Release(rtv);
        ID3D11Texture2D_Release(back);
        IDXGISwapChain_Release(swap);
        ID3D11DeviceContext_Release(ctx);
        ID3D11Device_Release(device);
        Sleep(600);
        if (local) DestroyWindow(host);
        else PostMessageA(host, WM_CLOSE, 0, 0);
    }
    else if (argc > 5)
    {
        DWORD end = GetTickCount() + atoi(argv[5]) * 1000;
        while (GetTickCount() < end)
        {
            while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
            ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv, NULL);
            ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, colour);
            if (FAILED(hr = IDXGISwapChain_Present(swap, argc > 6 ? atoi(argv[6]) : 1, 0))) { printf("d3d11-window: present failed (%#lx)\n", hr); return 1; }
            /* the program's own count of what it presented, a second at a time, to hold
             * against what a frame counter drawn over the window (Metal's HUD) says */
            { static DWORD second_start; static unsigned in_second; DWORD now = GetTickCount();
              if (!second_start) second_start = now;
              in_second++;
              if (now - second_start >= 1000) { printf("d3d11-window: %.1f frames a second\n", in_second * 1000.0 / (now - second_start)); second_start = now; in_second = 0; } }
        }
    }
    else Sleep(1500);
    printf(ok ? "d3d11-window: ok\n" : "d3d11-window: FAILED\n");
    return !ok;
}
