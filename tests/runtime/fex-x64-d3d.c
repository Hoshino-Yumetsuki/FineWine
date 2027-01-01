/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 D3D11 back-buffer and DXGI submission smoke test. Link with
 * -ld3d11 -ldxguid -ld3dcompiler_47 -lgdi32 -luser32.
 */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <string.h>

enum { WIDTH = 256, HEIGHT = 160 };
static const BYTE magenta[] = {255, 0, 255, 255};
static const BYTE cyan[] = {0, 255, 255, 255};

/* One oversized triangle covers every pixel without a vertex buffer. */
static const char vertex_shader[] =
    "float4 main(uint i : SV_VertexID) : SV_Position {"
    "    float2 p = float2((i << 1) & 2, i & 2);"
    "    return float4(p.x * 2 - 1, 1 - p.y * 2, 0.5, 1);"
    "}";
static const char pixel_shader[] =
    "float4 main() : SV_Target { return float4(0, 1, 1, 1); }";

static HRESULT compile(const char *source, const char *profile, ID3DBlob **code)
{
    ID3DBlob *messages = NULL;
    HRESULT hr = D3DCompile(source, strlen(source), NULL, NULL, NULL, "main", profile, 0, 0, code, &messages);
    if (messages)
    {
        fwrite(ID3D10Blob_GetBufferPointer(messages), 1, ID3D10Blob_GetBufferSize(messages), stderr);
        ID3D10Blob_Release(messages);
    }
    return hr;
}

static HRESULT readback(ID3D11DeviceContext *context, ID3D11Texture2D *back, ID3D11Texture2D *staging,
                        const BYTE *expected)
{
    D3D11_MAPPED_SUBRESOURCE map;
    HRESULT hr;
    UINT x, y;

    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)staging, (ID3D11Resource *)back);
    hr = ID3D11DeviceContext_Map(context, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map);
    if (hr != S_OK) return hr;
    for (y = 0; y < HEIGHT; ++y)
    {
        const BYTE *row = (const BYTE *)map.pData + y * map.RowPitch;
        for (x = 0; x < WIDTH; ++x)
        {
            const BYTE *p = row + 4 * x;
            if (!memcmp(p, expected, 4)) continue;
            fprintf(stderr, "fex-x64-d3d: unexpected RGBA %02x%02x%02x%02x at %u,%u\n",
                    p[0], p[1], p[2], p[3], x, y);
            hr = E_FAIL;
            goto done;
        }
    }
done:
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)staging, 0);
    return hr;
}

#define CHECK(call) do { \
    HRESULT result = (call); \
    if (result != S_OK) { \
        fprintf(stderr, "fex-x64-d3d: %s returned 0x%08lx\n", #call, (ULONG)result); \
        goto done; \
    } \
} while (0)
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)

/* Exercise the GDI surface before a swap chain completely covers it. A
 * default STATIC paint followed by immediate device creation may never
 * reach a visible display tick. The supervisor checks the same window's
 * actual base and overlay presentations separately from these readbacks. */
static LRESULT CALLBACK paint_base(HWND window, UINT message, WPARAM wp, LPARAM lp)
{
    if (message == WM_PAINT)
    {
        PAINTSTRUCT paint;
        HDC dc = BeginPaint(window, &paint);
        RECT left = {0, 0, WIDTH / 2, HEIGHT}, right = {WIDTH / 2, 0, WIDTH, HEIGHT};
        SetDCBrushColor(dc, RGB(255, 0, 0));
        FillRect(dc, &left, GetStockObject(DC_BRUSH));
        SetDCBrushColor(dc, RGB(0, 255, 0));
        FillRect(dc, &right, GetStockObject(DC_BRUSH));
        EndPaint(window, &paint);
        return 0;
    }
    return DefWindowProcW(window, message, wp, lp);
}

static BOOL check_base(HWND window)
{
    MSG message;
    DWORD start = GetTickCount();
    HDC dc;
    BOOL valid;
    if (!RedrawWindow(window, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW)) return FALSE;
    /* Cover the independent WSD show+1s observation, pumping Wine's idle
     * surface flush. Never wait for a D3D frame to satisfy a GDI test. */
    do
    {
        while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&message);
        if (!IsWindowVisible(window)) return FALSE;
        MsgWaitForMultipleObjects(0, NULL, FALSE, 16, QS_ALLINPUT);
    } while (GetTickCount() - start < 1200);
    if (!(dc = GetDC(window))) return FALSE;
    valid = GetPixel(dc, WIDTH / 4, HEIGHT / 2) == RGB(255, 0, 0) &&
            GetPixel(dc, WIDTH * 3 / 4, HEIGHT / 2) == RGB(0, 255, 0);
    ReleaseDC(window, dc);
    return valid;
}

int main(void)
{
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    D3D_FEATURE_LEVEL actual;
    const float clear[] = {1, 0, 1, 1};
    const D3D11_VIEWPORT viewport = {0, 0, WIDTH, HEIGHT, 0, 1};
    DXGI_SWAP_CHAIN_DESC swap = {0};
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *context = NULL;
    IDXGISwapChain *chain = NULL;
    ID3D11Texture2D *back = NULL, *staging = NULL;
    ID3D11RenderTargetView *target = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3DBlob *v = NULL, *p = NULL;
    HWND window;
    WNDCLASSW cls = {0};
    MSG msg;
    DWORD start;
    int ok = 0;

    SetProcessDPIAware();
    cls.lpfnWndProc = paint_base;
    cls.hInstance = GetModuleHandleW(NULL);
    cls.lpszClassName = L"FineWineD3D11Base";
    if (!RegisterClassW(&cls)) return 1;
    window = CreateWindowW(cls.lpszClassName, L"FineWine D3D11", WS_POPUP | WS_VISIBLE,
                           96, 96, WIDTH, HEIGHT, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (!window)
    {
        fprintf(stderr, "fex-x64-d3d: CreateWindow failed: %lu\n", GetLastError());
        goto done;
    }
    if (!check_base(window))
    {
        fprintf(stderr, "fex-x64-d3d: GDI base readback failed\n");
        goto done;
    }
    fprintf(stderr, "fex-x64-d3d: GDI base readback passed before swap chain\n");
    swap.OutputWindow = window;
    swap.Windowed = TRUE;
    swap.BufferCount = 2;
    swap.BufferDesc.Width = WIDTH;
    swap.BufferDesc.Height = HEIGHT;
    swap.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    swap.SampleDesc.Count = 1;
    swap.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    swap.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    CHECK(D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
          D3D11_SDK_VERSION, &swap, &chain, &device, NULL, &context));
    actual = ID3D11Device_GetFeatureLevel(device);
    fprintf(stderr, "fex-x64-d3d: feature level 0x%x\n", actual);
    if (actual != level) goto done;
    CHECK(IDXGISwapChain_GetBuffer(chain, 0, &IID_ID3D11Texture2D, (void **)&back));
    CHECK(ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)back, NULL, &target));
    ID3D11Texture2D_GetDesc(back, &desc);
    if (desc.Width != WIDTH || desc.Height != HEIGHT || desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM)
    {
        fprintf(stderr, "fex-x64-d3d: unexpected back buffer %ux%u format=%u\n", desc.Width, desc.Height, desc.Format);
        goto done;
    }
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.BindFlags = desc.MiscFlags = 0;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &staging));
    CHECK(compile(vertex_shader, "vs_4_0", &v));
    CHECK(compile(pixel_shader, "ps_4_0", &p));
    CHECK(ID3D11Device_CreateVertexShader(device, ID3D10Blob_GetBufferPointer(v),
          ID3D10Blob_GetBufferSize(v), NULL, &vs));
    CHECK(ID3D11Device_CreatePixelShader(device, ID3D10Blob_GetBufferPointer(p),
          ID3D10Blob_GetBufferSize(p), NULL, &ps));

    ID3D11DeviceContext_ClearRenderTargetView(context, target, clear);
    CHECK(readback(context, back, staging, magenta));
    CHECK(IDXGISwapChain_Present(chain, 0, 0));
    /* DISCARD leaves the next buffer undefined. A missing draw must stay magenta. */
    ID3D11DeviceContext_ClearRenderTargetView(context, target, clear);
    ID3D11DeviceContext_OMSetRenderTargets(context, 1, &target, NULL);
    ID3D11DeviceContext_RSSetViewports(context, 1, &viewport);
    ID3D11DeviceContext_IASetPrimitiveTopology(context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(context, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(context, ps, NULL, 0);
    ID3D11DeviceContext_Draw(context, 3, 0);
    CHECK(readback(context, back, staging, cyan));
    CHECK(IDXGISwapChain_Present(chain, 0, 0));

    /* Cold Metal compilation can run past WSD's show+1s snapshot. Reach
     * Neptune's first periodic report (60 presents) so that the supervisor
     * can verify real compositor completions even after a slow first frame. */
    for (UINT i = 0; i < 62; ++i)
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        Sleep(16);
        ID3D11DeviceContext_ClearRenderTargetView(context, target, clear);
        if (i & 1) ID3D11DeviceContext_Draw(context, 3, 0);
        CHECK(IDXGISwapChain_Present(chain, 1, 0));
    }
    /* wsd observes presentation separately. Keep the window alive for its show+1s log. */
    start = GetTickCount();
    while (IsWindowVisible(window) && GetTickCount() - start < 1100)
    {
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) DispatchMessageW(&msg);
        Sleep(20);
    }
    CHECK(ID3D11Device_GetDeviceRemovedReason(device));
    fprintf(stderr, "fex-x64-d3d: clear + draw, two full %ux%u back-buffer readbacks, 64 successful Present calls\n",
            WIDTH, HEIGHT);
    ok = 1;
done:
    if (context) ID3D11DeviceContext_ClearState(context);
    RELEASE(v);
    RELEASE(p);
    RELEASE(vs);
    RELEASE(ps);
    RELEASE(target);
    RELEASE(staging);
    RELEASE(back);
    RELEASE(chain);
    RELEASE(context);
    RELEASE(device);
    if (window) DestroyWindow(window);
    puts(ok ? "fex-x64-d3d: PASS" : "fex-x64-d3d: FAIL");
    return !ok;
}
