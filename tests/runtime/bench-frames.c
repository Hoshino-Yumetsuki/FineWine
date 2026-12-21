/* bench-frames.c: frame times, 1% lows and shader start-up of a Direct3D 11 program, the same
 * on any runtime, so two runtimes or two configs can be compared with one Windows program.
 *
 * Modes:
 *   default    draws off-screen and waits for the GPU each frame (1-pixel readback).
 *   --present  draws to a real window via IDXGISwapChain::Present(0, 0) (no per-frame readback
 *              stall; measures real swapchain/CAMetalLayer frame pacing).
 *   --hitch    keeps 16 pixel shaders unseen until mid-loop (1 new shader every 10 frames after
 *              frame 20), so cold vs warm cache runs measure live shader-compile hitches in p99
 *              and 1% low.
 *
 * Output, one value per line:
 *   "dxmt 1" (or 0 when Direct3D 11 is not DXMT's), "mode offscreen|present",
 *   "compile_ms <total> <count>", "create_ms <total>", "first_use_ms <total>",
 *   "hitch_max_ms <ms>" (0 when --hitch is off), then "frame_ms <ms>" per frame.
 * Usage: bench-frames.exe [frames] [--present] [--hitch] */
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char shader[] =
    "cbuffer C : register(b0) { float4 offset; float4 colour; };\n"
    "float4 vs(float2 p : POSITION) : SV_Position { return float4(p * 0.02 + offset.xy, 0.0, 1.0); }\n"
    "float4 ps(float4 pos : SV_Position) : SV_Target {\n"
    "    float4 c = colour;\n"
    "    [unroll] for (int i = 0; i < 8; i++) c = frac(c * VARIANT + sin(pos.x * 0.01 + i));\n"
    "    return float4(1.0, c.gba);\n"
    "}\n";

static double now_ms(void) { LARGE_INTEGER c, f; QueryPerformanceCounter(&c); QueryPerformanceFrequency(&f); return 1000.0 * (double)c.QuadPart / (double)f.QuadPart; }
#define CHECK(hr, what) do { if (FAILED(hr)) { printf("bench-frames: %s failed 0x%08lx\n", what, (unsigned long)(hr)); return 1; } } while (0)

enum { TARGET_SIZE = 1024, SHADERS = 32, HITCH_SHADERS = 16, DRAWS = 10000, DRAWS_PER_SHADER = 50 };

static ID3D11DeviceContext *ctx;
static ID3D11Texture2D *target, *staging;

/* Waits for the GPU to finish what was sent: reads one pixel back, inside the triangle drawn
 * with the offset (-0.99, -0.99) (the first draw of every frame). Returns its red value. */
static int finish(void)
{
    D3D11_BOX box = { 5, TARGET_SIZE - 2, 0, 6, TARGET_SIZE - 1, 1 };
    D3D11_MAPPED_SUBRESOURCE map;
    ID3D11DeviceContext_CopySubresourceRegion(ctx, (ID3D11Resource *)staging, 0, 0, 0, 0, (ID3D11Resource *)target, 0, &box);
    if (FAILED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map))) return -1;
    int red = *(unsigned char *)map.pData;
    ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)staging, 0);
    return red;
}

int main(int argc, char **argv)
{
    int frames = 600, use_present = 0, use_hitch = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--present") == 0) use_present = 1;
        else if (strcmp(argv[i], "--hitch") == 0) use_hitch = 1;
        else frames = atoi(argv[i]);
    }
    if (frames < 100) { printf("bench-frames: give at least 100 frames (a 1%% low needs one frame)\n"); return 1; }
    static const D3D_FEATURE_LEVEL wanted[] = { D3D_FEATURE_LEVEL_11_0 };
    static const float verts[6] = { -1, -1, 1, -1, 0, 1 }, clear[4] = { 0, 0, 0, 1 };
    ID3D11Device *device = NULL; IDXGISwapChain *swap = NULL; ID3D11RenderTargetView *view = NULL;
    ID3DBlob *vsb = NULL, *psb[SHADERS], *err = NULL; ID3D11VertexShader *vs; ID3D11PixelShader *ps[SHADERS];
    ID3D11InputLayout *layout; ID3D11Buffer *vb, *cb; D3D11_MAPPED_SUBRESOURCE map; HRESULT hr;
    HWND hwnd = NULL; MSG msg;
    setvbuf(stdout, NULL, _IONBF, 0);

    if (use_present) {
        WNDCLASSA cls = {0};
        DXGI_SWAP_CHAIN_DESC sd = {0};
        cls.lpfnWndProc = DefWindowProcA;
        cls.hInstance = GetModuleHandleA(NULL);
        cls.lpszClassName = "FineWineBenchFrames";
        RegisterClassA(&cls);
        hwnd = CreateWindowExA(0, cls.lpszClassName, "FineWine bench-frames", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                               80, 80, TARGET_SIZE, TARGET_SIZE, NULL, NULL, cls.hInstance, NULL);
        if (!hwnd) { printf("bench-frames: CreateWindowExA failed\n"); return 1; }
        sd.BufferCount = 2;
        sd.BufferDesc.Width = TARGET_SIZE; sd.BufferDesc.Height = TARGET_SIZE;
        sd.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
        sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        sd.OutputWindow = hwnd;
        sd.SampleDesc.Count = 1;
        sd.Windowed = TRUE;
        sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        hr = D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, wanted, 1, D3D11_SDK_VERSION,
                                           &sd, &swap, &device, NULL, &ctx); CHECK(hr, "D3D11CreateDeviceAndSwapChain");
        hr = IDXGISwapChain_GetBuffer(swap, 0, &IID_ID3D11Texture2D, (void **)&target); CHECK(hr, "GetBuffer");
    } else {
        hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, wanted, 1, D3D11_SDK_VERSION, &device, NULL, &ctx); CHECK(hr, "D3D11CreateDevice");
        D3D11_TEXTURE2D_DESC td = {0};
        td.Width = td.Height = TARGET_SIZE; td.MipLevels = td.ArraySize = 1; td.Format = DXGI_FORMAT_R8G8B8A8_UNORM; td.SampleDesc.Count = 1;
        td.BindFlags = D3D11_BIND_RENDER_TARGET;
        hr = ID3D11Device_CreateTexture2D(device, &td, NULL, &target); CHECK(hr, "CreateTexture2D");
    }
    /* DXMT's d3d11 loads winemetal.dll; Wine's own (wined3d) does not. */
    printf("dxmt %d\n", GetModuleHandleA("winemetal.dll") != NULL);
    printf("mode %s\n", use_present ? "present" : "offscreen");
    hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)target, NULL, &view); CHECK(hr, "CreateRenderTargetView");
    {
        D3D11_TEXTURE2D_DESC td = {0};
        td.Width = td.Height = TARGET_SIZE; td.MipLevels = td.ArraySize = 1; td.Format = DXGI_FORMAT_R8G8B8A8_UNORM; td.SampleDesc.Count = 1;
        td.Usage = D3D11_USAGE_STAGING; td.BindFlags = 0; td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        hr = ID3D11Device_CreateTexture2D(device, &td, NULL, &staging); CHECK(hr, "CreateTexture2D (staging)");
    }

    D3D_SHADER_MACRO vs_defines[] = { { "VARIANT", "1.0" }, { NULL, NULL } };
    hr = D3DCompile(shader, sizeof(shader) - 1, "bench", vs_defines, NULL, "vs", "vs_4_0", 0, 0, &vsb, &err);
    if (FAILED(hr)) { printf("bench-frames: vertex shader: %s\n", err ? (char *)ID3D10Blob_GetBufferPointer(err) : "?"); return 1; }
    double t0 = now_ms();
    for (int i = 0; i < SHADERS; i++) {
        char value[16]; snprintf(value, sizeof(value), "%d.%d", 1 + i / 10, i % 10);
        D3D_SHADER_MACRO defines[] = { { "VARIANT", value }, { NULL, NULL } };
        hr = D3DCompile(shader, sizeof(shader) - 1, "bench", defines, NULL, "ps", "ps_4_0", 0, 0, &psb[i], &err);
        if (FAILED(hr)) { printf("bench-frames: pixel shader: %s\n", err ? (char *)ID3D10Blob_GetBufferPointer(err) : "?"); return 1; }
    }
    printf("compile_ms %.3f %d\n", now_ms() - t0, SHADERS);
    hr = ID3D11Device_CreateVertexShader(device, ID3D10Blob_GetBufferPointer(vsb), ID3D10Blob_GetBufferSize(vsb), NULL, &vs); CHECK(hr, "CreateVertexShader");
    t0 = now_ms();
    for (int i = 0; i < SHADERS; i++) {
        hr = ID3D11Device_CreatePixelShader(device, ID3D10Blob_GetBufferPointer(psb[i]), ID3D10Blob_GetBufferSize(psb[i]), NULL, &ps[i]); CHECK(hr, "CreatePixelShader");
    }
    printf("create_ms %.3f\n", now_ms() - t0);

    D3D11_INPUT_ELEMENT_DESC il = { "POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, D3D11_INPUT_PER_VERTEX_DATA, 0 };
    hr = ID3D11Device_CreateInputLayout(device, &il, 1, ID3D10Blob_GetBufferPointer(vsb), ID3D10Blob_GetBufferSize(vsb), &layout); CHECK(hr, "CreateInputLayout");
    D3D11_BUFFER_DESC bd = { sizeof(verts), D3D11_USAGE_IMMUTABLE, D3D11_BIND_VERTEX_BUFFER }; D3D11_SUBRESOURCE_DATA init = { verts };
    hr = ID3D11Device_CreateBuffer(device, &bd, &init, &vb); CHECK(hr, "CreateBuffer (vertices)");
    D3D11_BUFFER_DESC cd = { 32, D3D11_USAGE_DYNAMIC, D3D11_BIND_CONSTANT_BUFFER, D3D11_CPU_ACCESS_WRITE };
    hr = ID3D11Device_CreateBuffer(device, &cd, NULL, &cb); CHECK(hr, "CreateBuffer (constants)");
    D3D11_RASTERIZER_DESC rsd = { D3D11_FILL_SOLID, D3D11_CULL_NONE }; rsd.DepthClipEnable = TRUE; ID3D11RasterizerState *rs;
    hr = ID3D11Device_CreateRasterizerState(device, &rsd, &rs); CHECK(hr, "CreateRasterizerState");
    D3D11_VIEWPORT vp = { 0, 0, TARGET_SIZE, TARGET_SIZE, 0, 1 }; UINT stride = 8, offset = 0;

    ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &view, NULL);
    ID3D11DeviceContext_RSSetViewports(ctx, 1, &vp);
    ID3D11DeviceContext_RSSetState(ctx, rs);
    ID3D11DeviceContext_IASetInputLayout(ctx, layout);
    ID3D11DeviceContext_IASetPrimitiveTopology(ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_IASetVertexBuffers(ctx, 0, 1, &vb, &stride, &offset);
    ID3D11DeviceContext_VSSetShader(ctx, vs, NULL, 0);
    ID3D11DeviceContext_VSSetConstantBuffers(ctx, 0, 1, &cb); ID3D11DeviceContext_PSSetConstantBuffers(ctx, 0, 1, &cb);

    /* Warm up initial shaders. With --hitch, keep HITCH_SHADERS unseen until mid-loop so
     * pipeline compilation stalls show up directly inside frame_ms / p99 / 1% low. */
    int prewarm_shaders = use_hitch ? (SHADERS - HITCH_SHADERS) : SHADERS;
    t0 = now_ms();
    for (int i = 0; i < prewarm_shaders; i++) {
        hr = ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &map); CHECK(hr, "Map (constants)");
        float v[8] = { -0.99f, -0.99f, 0, 0, 1.0f, i / (float)SHADERS, 0.5f, 1.0f };
        memcpy(map.pData, v, sizeof(v));
        ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)cb, 0);
        ID3D11DeviceContext_PSSetShader(ctx, ps[i], NULL, 0);
        ID3D11DeviceContext_Draw(ctx, 3, 0);
        int red = finish();
        if (red <= 0) { printf("bench-frames: read back failed or nothing drawn\n"); return 1; }
    }
    printf("first_use_ms %.3f\n", now_ms() - t0);

    int next_hitch = prewarm_shaders;
    double hitch_max = 0.0;
    for (int f = 0; f < frames; f++) {
        if (use_present) {
            while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) { TranslateMessage(&msg); DispatchMessageA(&msg); }
            ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &view, NULL);
        }
        int is_hitch_frame = (use_hitch && f >= 20 && ((f - 20) % 10 == 0) && next_hitch < SHADERS);
        int hitch_idx = is_hitch_frame ? next_hitch++ : -1;
        t0 = now_ms();
        ID3D11DeviceContext_ClearRenderTargetView(ctx, view, clear);
        for (int d = 0; d < DRAWS; d++) {
            if (d == 0 && hitch_idx >= 0) {
                ID3D11DeviceContext_PSSetShader(ctx, ps[hitch_idx], NULL, 0);
            } else if (d % DRAWS_PER_SHADER == 0) {
                ID3D11DeviceContext_PSSetShader(ctx, ps[(d / DRAWS_PER_SHADER + f) % prewarm_shaders], NULL, 0);
            }
            hr = ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &map); CHECK(hr, "Map (constants)");
            float v[8] = { (d % 100) * 0.02f - 0.99f, (d / 100) * 0.02f - 0.99f, 0, 0, 1.0f, (d % 7) / 7.0f, (f % 5) / 5.0f, 1.0f };
            memcpy(map.pData, v, sizeof(v));
            ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)cb, 0);
            ID3D11DeviceContext_Draw(ctx, 3, 0);
        }
        if (use_present) {
            hr = IDXGISwapChain_Present(swap, 0, 0); CHECK(hr, "Present");
        } else {
            int red = finish();
            if (red <= 0) { printf("bench-frames: nothing was drawn\n"); return 1; }
        }
        double dt = now_ms() - t0;
        if (is_hitch_frame && dt > hitch_max) hitch_max = dt;
        printf("frame_ms %.3f\n", dt);
    }
    printf("hitch_max_ms %.3f\n", hitch_max);
    return 0;
}
