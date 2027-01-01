/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -std=c11 -Wall -Wextra -Werror d3d11-quiesce.c \
 *     -o d3d11-quiesce.exe -ld3d11 -ldxgi -ldxguid -luser32
 * Back-buffer checks cover the submitted pixels. Check actual presentation
 * independently in the host WSI trace.
 */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct image {
    UINT width, height;
    BYTE rgba[4];
    ID3D11Texture2D *staging;
};

static struct image original = {160, 112, {0, 0, 255, 255}, NULL};
static struct image resized = {192, 128, {0, 255, 255, 255}, NULL};
static struct image survivor = {144, 96, {0, 255, 0, 255}, NULL};
static ID3D11Device *device;
static ID3D11DeviceContext *context;
static IDXGISwapChain *a, *b;
static LARGE_INTEGER frequency;
static unsigned checked;

static int win_error(const char *call)
{
    fprintf(stderr, "d3d11-quiesce: %s error=%lu\n", call, GetLastError());
    return 0;
}

static int success(const char *call, HRESULT hr)
{
    /* For Present, in particular, do not count DXGI_STATUS_OCCLUDED. */
    if (hr == S_OK) return 1;
    fprintf(stderr, "d3d11-quiesce: %s hr=0x%08lx\n", call, (ULONG)hr);
    return 0;
}

#define OK(call) success(#call, (call))
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)

static int show_window(HWND *window, const WCHAR *title, int x, const struct image *image)
{
    *window = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, L"STATIC", title,
                              WS_POPUP, x, 80, image->width, image->height, NULL, NULL,
                              GetModuleHandleW(NULL), NULL);
    if (!*window) return win_error("CreateWindowExW");
    if (!SetWindowPos(*window, HWND_TOP, 0, 0, 0, 0,
                      SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW))
        return win_error("SetWindowPos");
    return 1;
}

static int create_chain(IDXGIFactory *factory, HWND window, const struct image *image,
                        IDXGISwapChain **chain)
{
    DXGI_SWAP_CHAIN_DESC desc = {0};
    desc.OutputWindow = window;
    desc.Windowed = TRUE;
    desc.BufferDesc.Width = image->width;
    desc.BufferDesc.Height = image->height;
    desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.BufferCount = 2;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    return OK(IDXGIFactory_CreateSwapChain(factory, (IUnknown *)device, &desc, chain));
}

static int submit(IDXGISwapChain *chain, struct image *image)
{
    ID3D11Texture2D *back = NULL;
    ID3D11RenderTargetView *view = NULL;
    D3D11_TEXTURE2D_DESC desc;
    float colour[4];
    MSG msg;
    int ready = 0;

    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
    if (!OK(IDXGISwapChain_GetBuffer(chain, 0, &IID_ID3D11Texture2D, (void **)&back))) goto done;
    ID3D11Texture2D_GetDesc(back, &desc);
    if (desc.Width != image->width || desc.Height != image->height ||
        desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM)
    {
        fprintf(stderr, "d3d11-quiesce: buffer=%ux%u format=%u expected=%ux%u RGBA8\n",
                desc.Width, desc.Height, (unsigned)desc.Format, image->width, image->height);
        goto done;
    }
    if (!image->staging)
    {
        desc.Usage = D3D11_USAGE_STAGING;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        desc.BindFlags = desc.MiscFlags = 0;
        if (!OK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &image->staging))) goto done;
    }
    if (!OK(ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)back, NULL, &view)))
        goto done;

    /* Change red every frame so stale pixels fail even on the unmodified B chain. */
    image->rgba[0] += 37;
    for (unsigned i = 0; i < 4; ++i) colour[i] = image->rgba[i] / 255.0f;
    ID3D11DeviceContext_ClearRenderTargetView(context, view, colour);
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)image->staging,
                                     (ID3D11Resource *)back);
    ready = 1;
done:
    /* ClearRenderTargetView needs no OM binding. Drop both references before Present. */
    RELEASE(view);
    RELEASE(back);
    return ready && OK(IDXGISwapChain_Present(chain, 1, 0));
}

static int readback(const struct image *image)
{
    ID3D11Resource *staging = (ID3D11Resource *)image->staging;
    D3D11_MAPPED_SUBRESOURCE map;
    if (!OK(ID3D11DeviceContext_Map(context, staging, 0, D3D11_MAP_READ, 0, &map))) return 0;
    for (UINT y = 0; y < image->height; ++y)
    {
        const BYTE *row = (const BYTE *)map.pData + y * map.RowPitch;
        for (UINT x = 0; x < image->width; ++x)
        {
            const BYTE *p = row + 4 * x;
            const BYTE *e = image->rgba;
            if (!memcmp(p, e, 4)) continue;
            fprintf(stderr, "d3d11-quiesce: %ux%u pixel=%u,%u rgba=%02x%02x%02x%02x "
                    "expected=%02x%02x%02x%02x\n", image->width, image->height, x, y,
                    p[0], p[1], p[2], p[3], e[0], e[1], e[2], e[3]);
            ID3D11DeviceContext_Unmap(context, staging, 0);
            return 0;
        }
    }
    ID3D11DeviceContext_Unmap(context, staging, 0);
    ++checked;
    return 1;
}

enum action { KEEP_CHAIN, RESIZE_CHAIN, RELEASE_CHAIN };

static int change_chain(IDXGISwapChain **chain, char id, enum action action, unsigned round)
{
    LARGE_INTEGER start, end;
    HRESULT hr = S_OK;
    ULONG refs = 0;
    if (!QueryPerformanceCounter(&start)) return win_error("QueryPerformanceCounter");
    if (action == RESIZE_CHAIN)
        hr = IDXGISwapChain_ResizeBuffers(*chain, 0, resized.width, resized.height,
                                        DXGI_FORMAT_UNKNOWN, 0);
    else
        refs = IDXGISwapChain_Release(*chain);
    int measured = QueryPerformanceCounter(&end) || win_error("QueryPerformanceCounter");
    if (action == RELEASE_CHAIN) *chain = NULL;
    if (measured)
    {
        long long ticks = end.QuadPart - start.QuadPart;
        printf("d3d11-quiesce: round=%u chain=%c op=%s ticks=%lld us=%.3f\n", round, id,
               action == RESIZE_CHAIN ? "ResizeBuffers" : "Release", ticks,
               ticks * 1000000.0 / frequency.QuadPart);
        fflush(stdout);
    }
    if (refs)
    {
        fprintf(stderr, "d3d11-quiesce: chain=%c Release refs=%lu\n", id, refs);
        return 0;
    }
    return success("ResizeBuffers", hr) && measured;
}

static int pair(struct image *image_a, enum action action, unsigned round)
{
    /* Keep both copies in flight. Map only after the operation on A so a CPU
     * wait for the pixels cannot drain the last present before the sample. */
    if (!submit(b, &survivor) || !submit(a, image_a)) return 0;
    if (action != KEEP_CHAIN && !change_chain(&a, 'A', action, round)) return 0;
    return readback(image_a) && readback(&survivor);
}

int main(int argc, char **argv)
{
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    IDXGIDevice *dxgi = NULL;
    IDXGIAdapter *adapter = NULL;
    IDXGIFactory *factory = NULL;
    HWND window_a = NULL, window_b = NULL;
    unsigned rounds = 5;
    int ok = 0;

    if (argc > 1)
    {
        char *end;
        long n = strtol(argv[1], &end, 10);
        if (argc != 2 || argv[1][0] < '0' || argv[1][0] > '9' || *end || n < 1 || n > 20)
        {
            fprintf(stderr, "usage: d3d11-quiesce.exe [1..20]\n");
            return 2;
        }
        rounds = (unsigned)n;
    }
    /* Keep each measurement together when host and guest share the log. */
    setvbuf(stdout, NULL, _IOFBF, 1024);
    if (!QueryPerformanceFrequency(&frequency))
    {
        win_error("QueryPerformanceFrequency");
        goto done;
    }
    printf("d3d11-quiesce: rounds=%u qpc_hz=%lld\n", rounds, (long long)frequency.QuadPart);
    fflush(stdout);
    if (!show_window(&window_a, L"D3D11 A", 64, &original) ||
        !show_window(&window_b, L"D3D11 B", 288, &survivor)) goto done;
    if (!OK(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
                              D3D11_SDK_VERSION, &device, NULL, &context)) ||
        !OK(ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi)) ||
        !OK(IDXGIDevice_GetAdapter(dxgi, &adapter)) ||
        !OK(IDXGIAdapter_GetParent(adapter, &IID_IDXGIFactory, (void **)&factory)) ||
        !create_chain(factory, window_a, &original, &a) ||
        !create_chain(factory, window_b, &survivor, &b)) goto done;

    for (unsigned i = 0; i < 3; ++i)
        if (!pair(&original, KEEP_CHAIN, 0)) goto done;
    for (unsigned i = 1; i <= rounds; ++i)
    {
        if (!pair(&original, RESIZE_CHAIN, i) || !pair(&resized, RELEASE_CHAIN, i)) goto done;
        /* Exercise B with A absent, then recreate A on exactly the same HWND. */
        if (!submit(b, &survivor) || !readback(&survivor) ||
            !create_chain(factory, window_a, &original, &a)) goto done;
    }
    /* Check the final recreation even for a single round. Tear each chain
     * down directly after its own final Present, including the last live B. */
    if (!pair(&original, RELEASE_CHAIN, rounds + 1) || !submit(b, &survivor) ||
        !change_chain(&b, 'B', RELEASE_CHAIN, rounds + 1) || !readback(&survivor)) goto done;
    ok = 1;
done:
    if (device && !OK(ID3D11Device_GetDeviceRemovedReason(device))) ok = 0;
    RELEASE(a);
    RELEASE(b);
    RELEASE(original.staging);
    RELEASE(resized.staging);
    RELEASE(survivor.staging);
    RELEASE(factory);
    RELEASE(adapter);
    RELEASE(dxgi);
    RELEASE(context);
    RELEASE(device);
    if (window_b && !DestroyWindow(window_b)) ok = win_error("DestroyWindow(B)");
    if (window_a && !DestroyWindow(window_a)) ok = win_error("DestroyWindow(A)");
    printf("d3d11-quiesce: checked=%u %s\n", checked, ok ? "PASS" : "FAIL");
    return !ok;
}
