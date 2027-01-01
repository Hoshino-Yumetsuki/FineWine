/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A minimum level asks for at least that much capability, not a change to
 * the adapter. Check sparse feature queries and probe both adapter paths.
 */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>
#include <dxgi.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int check_list(ID3D12Device *device, const D3D_FEATURE_LEVEL *levels, UINT count, D3D_FEATURE_LEVEL expected)
{
    D3D12_FEATURE_DATA_FEATURE_LEVELS data = {count, levels, 0};
    HRESULT hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_FEATURE_LEVELS, &data, sizeof(data));
    printf("levels: %u requested, expected %#x, got %#x, hr %#lx\n", count, expected, data.MaxSupportedFeatureLevel, hr);
    return hr != S_OK || data.MaxSupportedFeatureLevel != expected;
}

static int check_options9(ID3D12Device *device)
{
    D3D12_FEATURE_DATA_D3D12_OPTIONS9 data;
    HRESULT hr;

    memset(&data, 0xa5, sizeof(data));
    hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS9, &data, sizeof(data));
    printf("options9: hr %#lx\n", hr);
    if (hr != S_OK || data.MeshShaderPipelineStatsSupported || data.MeshShaderSupportsFullRangeRenderTargetArrayIndex ||
        data.AtomicInt64OnTypedResourceSupported || data.AtomicInt64OnGroupSharedSupported ||
        data.DerivativesInMeshAndAmplificationShadersSupported || data.WaveMMATier != D3D12_WAVE_MMA_TIER_NOT_SUPPORTED)
        return 1;
    hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS9, &data, sizeof(data) - 1);
    printf("options9 short buffer: hr %#lx\n", hr);
    return hr != E_INVALIDARG;
}

/* Neptune can seed the initial value locally. Require a transition from
 * the command queue, not just a successful read of that initial value. */
static int check_fence(ID3D12Device *device, const char *path)
{
    const D3D12_COMMAND_QUEUE_DESC desc = {.Type = D3D12_COMMAND_LIST_TYPE_DIRECT};
    ID3D12CommandQueue *queue = NULL;
    ID3D12Fence *fence = NULL;
    UINT64 value;
    ULONGLONG start;
    HRESULT hr;
    int failed = 1;

    hr = ID3D12Device_CreateFence(device, 7, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence);
    printf("create fence: hr %#lx\n", hr);
    if (hr != S_OK || !fence) goto done;
    value = ID3D12Fence_GetCompletedValue(fence);
    printf("%s fence initial: %llu\n", path, (unsigned long long)value);
    if (value != 7) goto done;

    hr = ID3D12Device_CreateCommandQueue(device, &desc, &IID_ID3D12CommandQueue, (void **)&queue);
    printf("%s create queue: hr %#lx\n", path, hr);
    if (hr != S_OK || !queue) goto done;
    hr = ID3D12CommandQueue_Signal(queue, fence, 8);
    printf("%s queue Signal(8): hr %#lx\n", path, hr);
    if (hr != S_OK) goto done;

    start = GetTickCount64();
    while ((value = ID3D12Fence_GetCompletedValue(fence)) == 7 && GetTickCount64() - start < 10000)
        Sleep(5);
    printf("%s fence completed: %llu\n", path, (unsigned long long)value);
    if (value == UINT64_MAX) fprintf(stderr, "%s fence reported device removal\n", path);
    else if (value == 7) fprintf(stderr, "%s fence timed out waiting for 8\n", path);
    failed = value != 8;

done:
    hr = ID3D12Device_GetDeviceRemovedReason(device);
    printf("%s device removed reason: hr %#lx\n", path, hr);
    if (queue) ID3D12CommandQueue_Release(queue);
    if (fence) ID3D12Fence_Release(fence);
    return failed || hr != S_OK;
}

static int check_probes(IUnknown *adapter)
{
    static const struct {
        D3D_FEATURE_LEVEL minimum;
        HRESULT expected;
    } probes[] = {
        {(D3D_FEATURE_LEVEL)0x1000, S_FALSE},
        {D3D_FEATURE_LEVEL_11_0, S_FALSE},
        {D3D_FEATURE_LEVEL_11_1, S_FALSE},
        {D3D_FEATURE_LEVEL_12_0, DXGI_ERROR_UNSUPPORTED},
        {D3D_FEATURE_LEVEL_10_0, E_INVALIDARG},
    };
    ID3D12Device *device = NULL;
    HRESULT hr;
    int failed = 0;

    for (UINT i = 0; i < ARRAYSIZE(probes); ++i) {
        hr = D3D12CreateDevice(adapter, probes[i].minimum, &IID_ID3D12Device, NULL);
        printf("%s probe %#x: expected %#lx, got %#lx\n", adapter ? "explicit" : "default",
               probes[i].minimum, probes[i].expected, hr);
        failed |= hr != probes[i].expected;
        if (FAILED(probes[i].expected)) {
            hr = D3D12CreateDevice(adapter, probes[i].minimum, &IID_ID3D12Device, (void **)&device);
            printf("create %#x: hr %#lx, device %p\n", probes[i].minimum, hr, (void *)device);
            if (device) {
                ID3D12Device_Release(device);
                return 1;
            }
            failed |= hr != probes[i].expected;
        }
    }

    /* A real device must still work after both successful and rejected probes. */
    hr = D3D12CreateDevice(adapter, D3D_FEATURE_LEVEL_11_1, &IID_ID3D12Device, (void **)&device);
    printf("create 11_1 after probes: hr %#lx\n", hr);
    if (hr == S_OK && device) {
        failed |= check_fence(device, adapter ? "explicit" : "default");
    } else {
        failed = 1;
    }
    if (device) ID3D12Device_Release(device);
    return failed;
}

int main(void)
{
    static const D3D_FEATURE_LEVEL levels[] = {0xc200, 0xc000, 0xb000, 0xb100};
    ID3D12Device *device = NULL;
    IDXGIFactory1 *factory = NULL;
    IDXGIAdapter1 *adapter = NULL;
    HRESULT hr;
    int failed;

    /* Exercise default creation before the application creates any DXGI factory. */
    hr = D3D12CreateDevice(NULL, (D3D_FEATURE_LEVEL)0x1000, &IID_ID3D12Device, (void **)&device);
    if (hr != S_OK || !device) {
        printf("compute minimum failed: %#lx\n", hr);
        return 1;
    }
    /* The pinned native DXMT device reports FL 11_1. It must not offer 11_1
     * when it is missing from the list or accept a higher minimum. */
    failed = check_list(device, levels, 4, D3D_FEATURE_LEVEL_11_1);
    failed |= check_list(device, levels, 3, D3D_FEATURE_LEVEL_11_0);
    failed |= check_list(device, levels, 2, 0);
    failed |= check_options9(device);
    ID3D12Device_Release(device);
    failed |= check_probes(NULL);

    hr = CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory);
    printf("factory: hr %#lx\n", hr);
    if (hr != S_OK || !factory) return 1;
    hr = IDXGIFactory1_EnumAdapters1(factory, 0, &adapter);
    printf("adapter 0: hr %#lx\n", hr);
    if (hr == S_OK && adapter)
        failed |= check_probes((IUnknown *)adapter);
    else
        failed = 1;
    if (adapter) IDXGIAdapter1_Release(adapter);
    IDXGIFactory1_Release(factory);
    if (failed) return 1;
    puts("fex-x64-d3d12-levels: ok");
    return 0;
}
