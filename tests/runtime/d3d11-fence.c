/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen AMD64 fence and post-fence readback. No arguments runs every case.
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror d3d11-fence.c -o fence-test.exe -ld3d11 -ldxguid
 */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11_4.h>
#include <stdio.h>
#include <string.h>

enum { FENCE_MS = 5000, TEST_MS = 30000 };
static const struct {
    const char *name;
    D3D11_FENCE_FLAG flags;
    BYTE rgba[4];
} cases[] = {
    /* The Windows SDK and Neptune encode D3D11_FENCE_FLAG_NONE as 0, not MinGW's 1. */
    {"none", (D3D11_FENCE_FLAG)0, {255, 0, 0, 255}},
    {"shared", D3D11_FENCE_FLAG_SHARED, {0, 255, 0, 255}},
    {"cross", D3D11_FENCE_FLAG_SHARED_CROSS_ADAPTER, {0, 0, 255, 255}},
    {"shared-cross", D3D11_FENCE_FLAG_SHARED | D3D11_FENCE_FLAG_SHARED_CROSS_ADAPTER, {255, 0, 255, 255}},
};

#define CHECK(call) do { HRESULT result = (call); if (result != S_OK) { \
    fprintf(stderr, "d3d11-fence: %s returned 0x%08lx\n", #call, (ULONG)result); \
    goto done; } } while (0)
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)

enum fence_result { FENCE_FAILED, FENCE_COMPLETED, FENCE_REFUSED };

static enum fence_result check_fence(ID3D11Device5 *device, ID3D11DeviceContext4 *ctx, D3D11_FENCE_FLAG flags)
{
    /* A failure must overwrite a non-NULL output. Never use or release it on failure. */
    void *out = &out;
    ID3D11Fence *fence;
    UINT64 value;
    ULONGLONG start;
    enum fence_result outcome = FENCE_FAILED;
    HRESULT hr = ID3D11Device5_CreateFence(device, 0, flags, &IID_ID3D11Fence, &out);
    printf("CreateFence hr=0x%08lx fence=%p\n", (ULONG)hr, out);
    if (FAILED(hr))
    {
        if (out) fprintf(stderr, "CreateFence did not clear the output on failure\n");
        if (out || !flags) return FENCE_FAILED;
        if (hr == E_FAIL || hr == E_INVALIDARG || hr == E_NOTIMPL || hr == E_NOINTERFACE ||
            hr == DXGI_ERROR_UNSUPPORTED || hr == HRESULT_FROM_WIN32(ERROR_NOT_SUPPORTED))
            return FENCE_REFUSED;
        return FENCE_FAILED;
    }
    if (hr != S_OK || !out || out == &out) return FENCE_FAILED;
    fence = out;
    puts("GetCompletedValue (initial)");
    value = ID3D11Fence_GetCompletedValue(fence);
    if (value != 0)
    {
        fprintf(stderr, "expected initial value 0, got %llu\n", (unsigned long long)value);
        goto done;
    }
    puts("Signal(1)");
    CHECK(ID3D11DeviceContext4_Signal(ctx, fence, 1));
    puts("Flush");
    ID3D11DeviceContext4_Flush(ctx);
    puts("GetCompletedValue (after signal)");
    start = GetTickCount64();
    while (!(value = ID3D11Fence_GetCompletedValue(fence)) && GetTickCount64() - start < FENCE_MS)
        Sleep(5);
    /* A removed device can return UINT64_MAX. Only our single signal can complete. */
    printf("completed=%llu\n", (unsigned long long)value);
    if (value == 1) outcome = FENCE_COMPLETED;
    if (!value) fprintf(stderr, "fence did not complete in %u ms\n", FENCE_MS);
done:
    ID3D11Fence_Release(fence);
    return outcome;
}

static int readback(ID3D11Device *device, ID3D11DeviceContext *ctx, const BYTE rgba[4])
{
    D3D11_TEXTURE2D_DESC desc = {0};
    D3D11_MAPPED_SUBRESOURCE map;
    ID3D11Texture2D *target = NULL, *staging = NULL;
    ID3D11RenderTargetView *view = NULL;
    float color[4];
    const BYTE *pixel;
    int ok = 0;

    puts("clear + readback");
    for (UINT i = 0; i < 4; ++i) color[i] = rgba[i] / 255.0f;
    desc.Width = desc.Height = desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &target));
    CHECK(ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)target, NULL, &view));
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &staging));
    ID3D11DeviceContext_ClearRenderTargetView(ctx, view, color);
    ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)staging, (ID3D11Resource *)target);
    CHECK(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map));
    pixel = map.pData;
    ok = pixel && !memcmp(pixel, rgba, 4);
    if (pixel) printf("pixel=%02x%02x%02x%02x expected=%02x%02x%02x%02x\n",
                      pixel[0], pixel[1], pixel[2], pixel[3], rgba[0], rgba[1], rgba[2], rgba[3]);
    ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)staging, 0);
done:
    RELEASE(view);
    RELEASE(staging);
    RELEASE(target);
    return ok;
}

static DWORD WINAPI run(void *selected)
{
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    ID3D11Device *device = NULL;
    ID3D11Device5 *device5 = NULL;
    ID3D11DeviceContext *ctx = NULL;
    ID3D11DeviceContext4 *ctx4 = NULL;
    int failed = 1;

    CHECK(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
                            D3D11_SDK_VERSION, &device, NULL, &ctx));
    CHECK(ID3D11Device_QueryInterface(device, &IID_ID3D11Device5, (void **)&device5));
    CHECK(ID3D11DeviceContext_QueryInterface(ctx, &IID_ID3D11DeviceContext4, (void **)&ctx4));
    failed = 0;
    for (UINT i = 0; i < ARRAYSIZE(cases); ++i)
    {
        HRESULT health;
        enum fence_result fence;
        int pixel_ok;
        if (selected && strcmp(selected, cases[i].name)) continue;
        printf("d3d11-fence: %s flags=0x%x CreateFence\n", cases[i].name, (UINT)cases[i].flags);
        fence = check_fence(device5, ctx4, cases[i].flags);
        /* Even after a clean refusal, the same device and queue must still work. */
        pixel_ok = readback(device, ctx, cases[i].rgba);
        health = ID3D11Device_GetDeviceRemovedReason(device);
        printf("%s: fence=%s readback=%s device=0x%08lx\n", cases[i].name,
               fence == FENCE_COMPLETED ? "completed" : fence == FENCE_REFUSED ? "refused" : "FAILED",
               pixel_ok ? "ok" : "FAILED", (ULONG)health);
        if (fence == FENCE_FAILED || !pixel_ok || health != S_OK) failed = 1;
        if (health != S_OK) break;
    }
done:
    RELEASE(ctx4);
    RELEASE(device5);
    RELEASE(ctx);
    RELEASE(device);
    return failed;
}

int main(int argc, char **argv)
{
    HANDLE worker;
    DWORD status = 1;
    UINT i;
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc > 1)
    {
        for (i = 0; i < ARRAYSIZE(cases); ++i) if (!strcmp(argv[1], cases[i].name)) break;
        if (argc != 2 || i == ARRAYSIZE(cases))
        {
            fprintf(stderr, "usage: %s [none|shared|cross|shared-cross]\n", argv[0]);
            return 2;
        }
    }
    /* Old bridges can block inside a single synchronous dispatch, including Map
     * or Release. A deadline around the polling loop alone cannot stop that. */
    worker = CreateThread(NULL, 0, run, argv[1], 0, NULL);
    if (!worker) { fprintf(stderr, "CreateThread failed: %lu\n", GetLastError()); return 1; }
    if (WaitForSingleObject(worker, TEST_MS) != WAIT_OBJECT_0)
    {
        fprintf(stderr, "d3d11-fence: timeout or wait failure (%u ms)\n", TEST_MS);
        TerminateProcess(GetCurrentProcess(), 124);
        return 124;
    }
    if (!GetExitCodeThread(worker, &status)) status = 1;
    CloseHandle(worker);
    puts(status ? "d3d11-fence: FAILED" : "d3d11-fence: ok");
    return (int)status;
}
