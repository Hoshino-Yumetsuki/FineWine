/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run with fex-x64-swapchain-api.py. Hidden HWNDs only. Verify the API of
 * each returned buffer rather than relying on a factory or an imported DLL.
 */
#define COBJMACROS
#define WIDL_C_INLINE_WRAPPERS
#include <windows.h>
#include <d3d11.h>
#include <d3d12.h>
#include <dxgi1_6.h>
#include <stdio.h>
#include <string.h>

#define CHECK(test) do { if (!(test)) { printf("FAIL line %d: %s\n", __LINE__, #test); return 1; } } while (0)
#define OK(call) do { HRESULT status = (call); if (status != S_OK) { \
    printf("FAIL line %d: %s => %#lx\n", __LINE__, #call, status); return 1; } } while (0)

static int check_routes(IDXGIFactory6 *factory, IDXGIAdapter1 *adapter, ID3D12Device *device)
{
    DXGI_ADAPTER_DESC1 desc;
    IDXGIAdapter1 *found = NULL;
    ID3D12Device *other = NULL;
    LUID luid = ID3D12Device_GetAdapterLuid(device);
    HRESULT hr;
    int errors = 0;

    OK(IDXGIAdapter1_GetDesc1(adapter, &desc));
    printf("vendor=%04x LUID=%08lx:%08lx device=%08lx:%08lx\n", desc.VendorId,
           desc.AdapterLuid.HighPart, desc.AdapterLuid.LowPart, luid.HighPart, luid.LowPart);
    CHECK(!memcmp(&desc.AdapterLuid, &luid, sizeof(luid)));
    OK(IDXGIFactory6_EnumAdapterByLuid(factory, luid, &IID_IDXGIAdapter1, (void **)&found));
    OK(IDXGIAdapter1_GetDesc1(found, &desc));
    CHECK(!memcmp(&desc.AdapterLuid, &luid, sizeof(luid)));
    IDXGIAdapter1_Release(found);
    found = NULL;
    luid.HighPart ^= 0x40000000;
    hr = IDXGIFactory6_EnumAdapterByLuid(factory, luid, &IID_IDXGIAdapter1, (void **)&found);
    printf("foreign LUID hr=%#lx adapter=%p\n", hr, (void *)found);
    errors += hr != DXGI_ERROR_NOT_FOUND || found != NULL;
    if (found) IDXGIAdapter1_Release(found);
    found = NULL;
    hr = IDXGIFactory6_EnumWarpAdapter(factory, &IID_IDXGIAdapter1, (void **)&found);
    printf("WARP hr=%#lx adapter=%p\n", hr, (void *)found);
    errors += hr != DXGI_ERROR_NOT_FOUND || found != NULL;
    if (found) IDXGIAdapter1_Release(found);

    /* A real IUnknown, but not an adapter. It must not select adapter 0. */
    hr = D3D12CreateDevice((IUnknown *)factory, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, NULL);
    printf("non-adapter probe hr=%#lx\n", hr);
    errors += SUCCEEDED(hr);
    hr = D3D12CreateDevice((IUnknown *)factory, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&other);
    printf("non-adapter create hr=%#lx device=%p\n", hr, (void *)other);
    errors += SUCCEEDED(hr) || other != NULL;
    if (other) ID3D12Device_Release(other);
    other = device;
    hr = D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_12_0, &IID_ID3D12Device, (void **)&other);
    printf("FL12_0 hr=%#lx device=%p\n", hr, (void *)other);
    errors += hr != DXGI_ERROR_UNSUPPORTED || other != NULL;
    hr = D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_1, &IID_ID3D12Device5, NULL);
    printf("Device5 probe hr=%#lx\n", hr);
    errors += hr != S_FALSE;
    hr = D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_1, &IID_ID3D12Device6, NULL);
    printf("Device6 probe hr=%#lx\n", hr);
    errors += hr != E_NOINTERFACE;
    other = NULL;
    hr = D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_1, &IID_ID3D12Device6, (void **)&other);
    printf("Device6 create hr=%#lx device=%p\n", hr, (void *)other);
    errors += hr != E_NOINTERFACE || other != NULL;
    if (other) ID3D12Device_Release(other);
    return errors;
}

static int check_features(ID3D12Device *device)
{
    static const struct { UINT ask, expect; } models[] = {
        {0x51, 0x51}, {0x60, 0x60}, {0x66, 0x60}, {0x67, 0x60}, {0x52, 0}, {0x7f, 0},
    };
    static const struct { DXGI_FORMAT format; UINT required, forbidden, required2, forbidden2; } formats[] = {
        {DXGI_FORMAT_R8G8B8A8_UNORM, D3D12_FORMAT_SUPPORT1_RENDER_TARGET | D3D12_FORMAT_SUPPORT1_TEXTURE2D,
            D3D12_FORMAT_SUPPORT1_DEPTH_STENCIL | D3D12_FORMAT_SUPPORT1_IA_INDEX_BUFFER,
            D3D12_FORMAT_SUPPORT2_UAV_TYPED_LOAD | D3D12_FORMAT_SUPPORT2_UAV_TYPED_STORE,
            D3D12_FORMAT_SUPPORT2_UAV_ATOMIC_ADD},
        {DXGI_FORMAT_R32_UINT, D3D12_FORMAT_SUPPORT1_IA_INDEX_BUFFER | D3D12_FORMAT_SUPPORT1_BUFFER,
            D3D12_FORMAT_SUPPORT1_BLENDABLE, D3D12_FORMAT_SUPPORT2_UAV_ATOMIC_ADD, 0},
        {DXGI_FORMAT_R32G32B32_FLOAT, D3D12_FORMAT_SUPPORT1_IA_VERTEX_BUFFER,
            D3D12_FORMAT_SUPPORT1_TEXTURE2D | D3D12_FORMAT_SUPPORT1_RENDER_TARGET, 0, ~0u},
        {DXGI_FORMAT_D32_FLOAT, D3D12_FORMAT_SUPPORT1_DEPTH_STENCIL,
            D3D12_FORMAT_SUPPORT1_TYPED_UNORDERED_ACCESS_VIEW | D3D12_FORMAT_SUPPORT1_RENDER_TARGET, 0, ~0u},
        {DXGI_FORMAT_BC1_UNORM, D3D12_FORMAT_SUPPORT1_SHADER_SAMPLE,
            D3D12_FORMAT_SUPPORT1_RENDER_TARGET | D3D12_FORMAT_SUPPORT1_MULTISAMPLE_RENDERTARGET, 0, ~0u},
    };
    D3D12_FEATURE_DATA_SHADER_MODEL sm;
    D3D12_FEATURE_DATA_D3D12_OPTIONS6 vrs;
    D3D12_FEATURE_DATA_FORMAT_SUPPORT fs;
    HRESULT hr;
    int errors = 0;

    for (unsigned i = 0; i < ARRAYSIZE(models); ++i) {
        sm.HighestShaderModel = (D3D_SHADER_MODEL)models[i].ask;
        hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm));
        printf("SM ask=%#x hr=%#lx result=%#x\n", models[i].ask, hr, sm.HighestShaderModel);
        errors += models[i].expect ? hr != S_OK || sm.HighestShaderModel != models[i].expect : hr != E_INVALIDARG;
    }
    sm.HighestShaderModel = D3D_SHADER_MODEL_6_0;
    CHECK(ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm)-1) == E_INVALIDARG);
    memset(&vrs, 0xff, sizeof(vrs));
    hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS6, &vrs, sizeof(vrs));
    printf("OPTIONS6 hr=%#lx VRS=%u\n", hr, vrs.VariableShadingRateTier);
    errors += hr != S_OK || vrs.VariableShadingRateTier != D3D12_VARIABLE_SHADING_RATE_TIER_NOT_SUPPORTED ||
              vrs.AdditionalShadingRatesSupported || vrs.PerPrimitiveShadingRateSupportedWithViewportIndexing ||
              vrs.ShadingRateImageTileSize || vrs.BackgroundProcessingSupported;
    errors += ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS6, &vrs, sizeof(vrs)-1) != E_INVALIDARG;
    for (unsigned i = 0; i < ARRAYSIZE(formats); ++i) {
        memset(&fs, 0xff, sizeof(fs));
        fs.Format = formats[i].format;
        hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_FORMAT_SUPPORT, &fs, sizeof(fs));
        printf("format=%u hr=%#lx support=%#x/%#x\n", fs.Format, hr, fs.Support1, fs.Support2);
        errors += hr != S_OK || (fs.Support1 & formats[i].required) != formats[i].required ||
                  (fs.Support1 & (formats[i].forbidden | D3D12_FORMAT_SUPPORT1_VIDEO_ENCODER)) ||
                  (fs.Support2 & formats[i].required2) != formats[i].required2 ||
                  (fs.Support2 & (formats[i].forbidden2 | D3D12_FORMAT_SUPPORT2_TILED |
                   D3D12_FORMAT_SUPPORT2_SAMPLER_FEEDBACK | D3D12_FORMAT_SUPPORT2_OUTPUT_MERGER_LOGIC_OP));
    }
    fs.Format = (DXGI_FORMAT)0x7fff;
    hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_FORMAT_SUPPORT, &fs, sizeof(fs));
    printf("unknown numeric format hr=%#lx\n", hr);
    errors += hr != E_INVALIDARG;
    CHECK(ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_FORMAT_SUPPORT, &fs, sizeof(fs)-1) == E_INVALIDARG);
    return errors;
}

/* Repeat CPU-visible allocation, then submit twice without unmapping the
 * upload. A working sync-map fallback must deliver both distinct writes. */
static int check_transfer(ID3D12Device *device, ID3D12CommandQueue *queue)
{
    D3D12_HEAP_PROPERTIES props = {.CreationNodeMask = 1, .VisibleNodeMask = 1};
    D3D12_RESOURCE_DESC desc = {.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER, .Width = 256,
        .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc.Count = 1,
        .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR};
    D3D12_RANGE empty = {0, 0}, word = {0, sizeof(UINT)};
    ID3D12CommandAllocator *allocator = NULL;
    ID3D12GraphicsCommandList *list = NULL;
    ID3D12Fence *fence = NULL;
    UINT serial = 0;

    OK(ID3D12Device_CreateCommandAllocator(device, D3D12_COMMAND_LIST_TYPE_DIRECT, &IID_ID3D12CommandAllocator,
                                           (void **)&allocator));
    OK(ID3D12Device_CreateCommandList(device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, NULL,
                                      &IID_ID3D12GraphicsCommandList, (void **)&list));
    OK(ID3D12GraphicsCommandList_Close(list));
    OK(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence));
    for (unsigned i = 0; i < 3; ++i) {
        ID3D12Resource *upload = NULL, *readback = NULL;
        UINT *src = NULL, *dst = NULL;
        props.Type = D3D12_HEAP_TYPE_UPLOAD;
        OK(ID3D12Device_CreateCommittedResource(device, &props, D3D12_HEAP_FLAG_NONE, &desc,
             D3D12_RESOURCE_STATE_GENERIC_READ, NULL, &IID_ID3D12Resource, (void **)&upload));
        props.Type = D3D12_HEAP_TYPE_READBACK;
        OK(ID3D12Device_CreateCommittedResource(device, &props, D3D12_HEAP_FLAG_NONE, &desc,
             D3D12_RESOURCE_STATE_COPY_DEST, NULL, &IID_ID3D12Resource, (void **)&readback));
        OK(ID3D12Resource_Map(upload, 0, &empty, (void **)&src));
        for (unsigned j = 0; j < 2; ++j) {
            ID3D12CommandList *commands[] = {(ID3D12CommandList *)list};
            UINT expected = 0xa57c0000u + ++serial;
            *src = expected;
            OK(ID3D12CommandAllocator_Reset(allocator));
            OK(ID3D12GraphicsCommandList_Reset(list, allocator, NULL));
            ID3D12GraphicsCommandList_CopyBufferRegion(list, readback, 0, upload, 0, sizeof(UINT));
            OK(ID3D12GraphicsCommandList_Close(list));
            ID3D12CommandQueue_ExecuteCommandLists(queue, 1, commands);
            OK(ID3D12CommandQueue_Signal(queue, fence, serial));
            ULONGLONG start = GetTickCount64();
            while (ID3D12Fence_GetCompletedValue(fence) < serial && GetTickCount64() - start < 5000) Sleep(1);
            CHECK(ID3D12Fence_GetCompletedValue(fence) == serial);
            OK(ID3D12Resource_Map(readback, 0, &word, (void **)&dst));
            printf("copy=%u expected=%#x got=%#x\n", serial, expected, *dst);
            CHECK(*dst == expected);
            ID3D12Resource_Unmap(readback, 0, &empty);
        }
        ID3D12Resource_Unmap(upload, 0, &word);
        ID3D12Resource_Release(upload);
        ID3D12Resource_Release(readback);
    }
    ID3D12Fence_Release(fence);
    ID3D12GraphicsCommandList_Release(list);
    ID3D12CommandAllocator_Release(allocator);
    return 0;
}

static int check_rejected(IDXGIFactory6 *factory, ID3D12CommandQueue *queue, HWND window,
                          const DXGI_SWAP_CHAIN_DESC1 *desc, const char *reason)
{
    IDXGISwapChain1 *chain = NULL;
    HRESULT hr = IDXGIFactory6_CreateSwapChainForHwnd(factory, (IUnknown *)queue, window, desc, NULL, NULL, &chain);
    printf("reject %s hr=%#lx chain=%p\n", reason, hr, (void *)chain);
    if (chain) IDXGISwapChain1_Release(chain);
    return hr != DXGI_ERROR_INVALID_CALL || chain != NULL;
}

int main(int argc, char **argv)
{
    IDXGIFactory6 *factory = NULL;
    IDXGIAdapter1 *adapter = NULL;
    ID3D12Device *device = NULL;
    ID3D12CommandQueue *queue = NULL;
    D3D12_COMMAND_QUEUE_DESC q = {.Type = D3D12_COMMAND_LIST_TYPE_DIRECT};
    IDXGISwapChain1 *chain = NULL;
    DXGI_SWAP_CHAIN_DESC1 d = {.Width = 144, .Height = 96, .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
        .SampleDesc.Count = 1, .BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT, .BufferCount = 2,
        .SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD};
    HWND window;
    int errors = 0;

    setbuf(stdout, NULL);
    CHECK(argc == 2);
    if (!strcmp(argv[1], "redirected")) {
        HANDLE sink = CreateFileW(L"NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                                  OPEN_EXISTING, 0, NULL);
        CHECK(sink != INVALID_HANDLE_VALUE && SetStdHandle(STD_ERROR_HANDLE, sink));
    }
    window = CreateWindowW(L"STATIC", L"api", WS_POPUP, 0, 0, 160, 100, NULL, NULL, NULL, NULL);
    CHECK(window);
    printf("%s pid=0x%04lx hwnd=0x%llx\n", argv[1], GetCurrentProcessId(), (unsigned long long)(uintptr_t)window);
    OK(CreateDXGIFactory1(&IID_IDXGIFactory6, (void **)&factory));
    OK(IDXGIFactory6_EnumAdapterByGpuPreference(factory, 0, DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE,
                                                &IID_IDXGIAdapter1, (void **)&adapter));
    CHECK(D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_12_0, &IID_ID3D12Device, NULL) == DXGI_ERROR_UNSUPPORTED);
    CHECK(D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_1, &IID_ID3D12Device, NULL) == S_FALSE);
    if (strcmp(argv[1], "fallback")) {
        OK(D3D12CreateDevice((IUnknown *)adapter, D3D_FEATURE_LEVEL_11_1, &IID_ID3D12Device, (void **)&device));
        OK(ID3D12Device_CreateCommandQueue(device, &q, &IID_ID3D12CommandQueue, (void **)&queue));
        d.BufferCount = 1;
        errors += check_rejected(factory, queue, window, &d, "one-buffer");
        d.BufferCount = 2;
    }
    if (!strcmp(argv[1], "probe")) {
        ID3D12CommandQueue *other = NULL;
        errors += check_routes(factory, adapter, device);
        errors += check_features(device);
        errors += check_transfer(device, queue);
        d.SampleDesc.Quality = 1;
        errors += check_rejected(factory, queue, window, &d, "quality");
        d.SampleDesc.Quality = 0;
        d.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
        errors += check_rejected(factory, queue, window, &d, "non-flip");
        d.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        q.Type = D3D12_COMMAND_LIST_TYPE_COMPUTE;
        OK(ID3D12Device_CreateCommandQueue(device, &q, &IID_ID3D12CommandQueue, (void **)&other));
        errors += check_rejected(factory, other, window, &d, "compute");
        ID3D12CommandQueue_Release(other);
        q.Type = D3D12_COMMAND_LIST_TYPE_COPY;
        OK(ID3D12Device_CreateCommandQueue(device, &q, &IID_ID3D12CommandQueue, (void **)&other));
        errors += check_rejected(factory, other, window, &d, "copy");
        ID3D12CommandQueue_Release(other);
    } else {
        ID3D11Device *dev11 = NULL;
        ID3D11Texture2D *tex = NULL;
        IDXGISwapChain *legacy = NULL;
        DXGI_SWAP_CHAIN_DESC sd = {.BufferDesc = {.Width = 128, .Height = 80, .Format = DXGI_FORMAT_R8G8B8A8_UNORM},
            .SampleDesc.Count = 1, .BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT, .BufferCount = 1,
            .OutputWindow = window, .Windowed = TRUE, .SwapEffect = DXGI_SWAP_EFFECT_DISCARD};
        OK(D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0, D3D11_SDK_VERSION,
                                         &sd, &legacy, &dev11, NULL, NULL));
        OK(IDXGISwapChain_GetBuffer(legacy, 0, &IID_ID3D11Texture2D, (void **)&tex));
        ID3D11Texture2D_Release(tex);
        IDXGISwapChain_Release(legacy);
        ID3D11Device_Release(dev11);
    }
    if (queue && strcmp(argv[1], "probe")) {
        ID3D12Resource *resource = NULL;
        OK(IDXGIFactory6_CreateSwapChainForHwnd(factory, (IUnknown *)queue, window, &d, NULL, NULL, &chain));
        OK(IDXGISwapChain1_GetBuffer(chain, 0, &IID_ID3D12Resource, (void **)&resource));
        ID3D12Resource_Release(resource);
        OK(IDXGISwapChain1_ResizeBuffers(chain, 2, 152, 88, DXGI_FORMAT_UNKNOWN, 0));
        IDXGISwapChain1_Release(chain);
    }
    if (queue) ID3D12CommandQueue_Release(queue);
    if (device) ID3D12Device_Release(device);
    IDXGIAdapter1_Release(adapter);
    IDXGIFactory6_Release(factory);
    DestroyWindow(window);
    printf("%s errors=%d\n", argv[1], errors);
    return errors != 0;
}
