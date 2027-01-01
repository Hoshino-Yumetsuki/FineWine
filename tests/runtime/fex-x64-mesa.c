/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A successful offscreen device is not enough. Check the actual client DIB
 * after Present, twice with contrasting colours so stale paints cannot pass. */
#define COBJMACROS
#include <windows.h>
#include <d3d9.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(call) do { HRESULT hr = (call); if (FAILED(hr)) { \
    fprintf(stderr, "%s failed: %#lx\n", #call, (unsigned long)hr); goto done; } } while (0)

static BOOL check_window(IDirect3DDevice9 *device, HWND hwnd, DWORD pixel)
{
    DWORD start = GetTickCount();
    COLORREF expected = RGB(pixel >> 16, pixel >> 8, pixel);
    MSG message;
    do
    {
        HDC dc;
        COLORREF observed;
        while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
        if (FAILED(IDirect3DDevice9_Clear(device, 0, NULL, D3DCLEAR_TARGET, pixel, 1.0f, 0)) ||
            FAILED(IDirect3DDevice9_Present(device, NULL, NULL, NULL, NULL))) return FALSE;
        /* The WineD3D command stream submits on its own thread. */
        Sleep(30);
        if (!(dc = GetDC(hwnd))) return FALSE;
        observed = GetPixel(dc, 32, 32);
        ReleaseDC(hwnd, dc);
        if (observed == expected)
        {
            printf("client pixel: %#lx\n", (unsigned long)observed);
            return TRUE;
        }
    } while (GetTickCount() - start < 5000);
    return FALSE;
}

int main(void)
{
    IDirect3D9 *d3d = NULL;
    IDirect3DDevice9 *device = NULL;
    IDirect3DSurface9 *back = NULL, *staging = NULL;
    D3DPRESENT_PARAMETERS present = {0};
    D3DLOCKED_RECT data;
    DWORD pixel;
    HWND hwnd;
    const char *limit = getenv("MESA_SHADER_CACHE_MAX_SIZE");
    int status = 1;

    if (!limit) return 1;
    printf("Mesa limit: %s\n", limit);
    SetProcessDPIAware();
    hwnd = CreateWindowExW(WS_EX_NOACTIVATE, L"STATIC", L"WineD3D presentation probe", WS_OVERLAPPEDWINDOW,
                           20, 20, 256, 192, NULL, NULL, NULL, NULL);
    if (!hwnd) return 1;
    ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    UpdateWindow(hwnd);
    if (!(d3d = Direct3DCreate9(D3D_SDK_VERSION)) || !GetModuleHandleW(L"wined3d.dll")) goto done;
    present.Windowed = TRUE;
    present.BackBufferWidth = present.BackBufferHeight = 128;
    present.SwapEffect = D3DSWAPEFFECT_DISCARD;
    present.hDeviceWindow = hwnd;
    present.BackBufferFormat = D3DFMT_X8R8G8B8;
    CHECK(IDirect3D9_CreateDevice(d3d, 0, D3DDEVTYPE_HAL, hwnd, D3DCREATE_SOFTWARE_VERTEXPROCESSING,
                                 &present, &device));
    CHECK(IDirect3DDevice9_CreateOffscreenPlainSurface(device, 128, 128, present.BackBufferFormat,
                                                      D3DPOOL_SYSTEMMEM, &staging, NULL));
    CHECK(IDirect3DDevice9_GetBackBuffer(device, 0, 0, D3DBACKBUFFER_TYPE_MONO, &back));
    CHECK(IDirect3DDevice9_Clear(device, 0, NULL, D3DCLEAR_TARGET, 0xff1a2b3c, 1.0f, 0));
    CHECK(IDirect3DDevice9_GetRenderTargetData(device, back, staging));
    CHECK(IDirect3DSurface9_LockRect(staging, &data, NULL, D3DLOCK_READONLY));
    pixel = *(const DWORD *)data.pBits;
    CHECK(IDirect3DSurface9_UnlockRect(staging));
    if ((pixel & 0xffffff) != 0x1a2b3c || !check_window(device, hwnd, 0xff1a2b3c) ||
        !check_window(device, hwnd, 0xffd4b287)) goto done;
    /* Leave a displayed frame available for the host's presentation counters. */
    Sleep(1200);
    puts("fex-x64-mesa: D3D9 PASS");
    status = 0;
done:
    if (back) IDirect3DSurface9_Release(back);
    if (staging) IDirect3DSurface9_Release(staging);
    if (device) IDirect3DDevice9_Release(device);
    if (d3d) IDirect3D9_Release(d3d);
    DestroyWindow(hwnd);
    return status;
}
