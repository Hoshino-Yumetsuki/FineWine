/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A minimum level asks for at least that much capability, not a change to
 * the adapter. Check creation and a sparse feature query against one device.
 */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>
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

int main(void)
{
    static const D3D_FEATURE_LEVEL levels[] = {0xc200, 0xc000, 0xb000, 0xb100};
    ID3D12Device *device = NULL, *other = NULL;
    HRESULT hr;
    int failed;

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

    hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_12_0, &IID_ID3D12Device, (void **)&other);
    printf("unsupported minimum: %#lx\n", hr);
    if (SUCCEEDED(hr) || other) return 1;
    hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_10_0, &IID_ID3D12Device, (void **)&other);
    printf("invalid minimum: %#lx\n", hr);
    if (hr != E_INVALIDARG || other || failed) return 1;
    puts("fex-x64-d3d12-levels: ok");
    return 0;
}
