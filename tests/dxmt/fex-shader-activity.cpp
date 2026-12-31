// SPDX-License-Identifier: LGPL-2.1-or-later
// Headless DXMT probe. Run via run-fex-shader-activity.py, not Wine or WSD.
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include "FineWineShaderIPC.h"
#include "dxgi_interfaces.h"
#include <d3d11.h>
#include "dxbc.h"
#ifdef TEST_D3D12
#include <d3d12.h>
#include "dxil-shaders.h"
#endif

extern "C" void checkDevice(uint64_t handle);

#define CHECK(call) do { HRESULT hr = (call); if (FAILED(hr)) { \
    fprintf(stderr, "%s: %#x\n", #call, unsigned(hr)); exit(1); } } while (0)

template<class T> static T symbol(void *image, const char *name) {
    auto entry = reinterpret_cast<T>(dlsym(image, name));
    if (!entry) { fprintf(stderr, "%s\n", dlerror()); exit(1); }
    return entry;
}

static void idle() {
    auto *c = FWShaderMap(false);
    if (!c) return;
    assert(!c->started && !c->finished && !c->pipelines_started && !c->pipelines_finished && !c->pipelines_cached);
    munmap(c, sizeof(*c));
}

static void compute11(ID3D11Device *device, ID3D11DeviceContext *ctx) {
    ID3D11ComputeShader *shader = nullptr;
    CHECK(device->CreateComputeShader(cs_or_add, sizeof(cs_or_add), nullptr, &shader));
    idle(); // Device setup, internal helpers and shader parsing are not game builds.

    const UINT input[] = {1, 2, 4, 8}, zero[4] = {};
    D3D11_SUBRESOURCE_DATA source = {input}, initial = {zero};
    D3D11_BUFFER_DESC desc = {16, D3D11_USAGE_DEFAULT, D3D11_BIND_CONSTANT_BUFFER};
    ID3D11Buffer *constants = nullptr, *output = nullptr, *readback = nullptr;
    CHECK(device->CreateBuffer(&desc, &source, &constants));
    desc = {16, D3D11_USAGE_DEFAULT, D3D11_BIND_UNORDERED_ACCESS, 0, D3D11_RESOURCE_MISC_BUFFER_STRUCTURED, 4};
    CHECK(device->CreateBuffer(&desc, &initial, &output));
    ID3D11UnorderedAccessView *uav = nullptr;
    D3D11_UNORDERED_ACCESS_VIEW_DESC view = {DXGI_FORMAT_UNKNOWN, D3D11_UAV_DIMENSION_BUFFER};
    view.Buffer.NumElements = 4;
    CHECK(device->CreateUnorderedAccessView(output, &view, &uav));
    desc = {16, D3D11_USAGE_STAGING, 0, D3D11_CPU_ACCESS_READ};
    CHECK(device->CreateBuffer(&desc, nullptr, &readback));
    for (UINT round = 1; round <= 2; ++round) {
        ctx->CSSetShader(shader, nullptr, 0);
        ctx->CSSetConstantBuffers(0, 1, &constants);
        ctx->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
        ctx->Dispatch(1, 1, 1);
        ctx->CopyResource(readback, output);
        D3D11_MAPPED_SUBRESOURCE result{};
        CHECK(ctx->Map(readback, 0, D3D11_MAP_READ, 0, &result));
        assert(*static_cast<UINT *>(result.pData) == 15 * round);
        ctx->Unmap(readback, 0);
        ctx->ClearState(); // Force a lookup of the completed, valid PSO next time.
    }
    readback->Release(); uav->Release(); output->Release(); constants->Release();
    shader->Release();
}

static void draw11(ID3D11Device *device, ID3D11DeviceContext *ctx) {
    // Two shader tasks feed a single PSO. A resumed task isn't another build.
    ID3D11VertexShader *vs = nullptr;
    ID3D11PixelShader *ps = nullptr;
    CHECK(device->CreateVertexShader(vs_passthrough, sizeof(vs_passthrough), nullptr, &vs));
    CHECK(device->CreatePixelShader(ps_root_color, sizeof(ps_root_color), nullptr, &ps));
    const D3D11_INPUT_ELEMENT_DESC elements[] = {
        {"SV_POSITION", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 0},
        {"COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 16},
    };
    ID3D11InputLayout *layout = nullptr;
    CHECK(device->CreateInputLayout(elements, 2, vs_passthrough, sizeof(vs_passthrough), &layout));
    const float positions[3][8] = {{-1, -1, 0, 1}, {-1, 3, 0, 1}, {3, -1, 0, 1}};
    const float green[] = {0, 1, 0, 1}, red[] = {1, 0, 0, 1};
    ID3D11Buffer *vertices = nullptr, *color = nullptr;
    D3D11_BUFFER_DESC buffer = {sizeof(positions), D3D11_USAGE_DEFAULT, D3D11_BIND_VERTEX_BUFFER};
    D3D11_SUBRESOURCE_DATA data = {positions};
    CHECK(device->CreateBuffer(&buffer, &data, &vertices));
    buffer = {sizeof(green), D3D11_USAGE_DEFAULT, D3D11_BIND_CONSTANT_BUFFER};
    data.pSysMem = green;
    CHECK(device->CreateBuffer(&buffer, &data, &color));
    ID3D11Texture2D *target = nullptr, *readback = nullptr;
    ID3D11RenderTargetView *rtv = nullptr;
    D3D11_TEXTURE2D_DESC desc{4, 4, 1, 1, DXGI_FORMAT_R8G8B8A8_UNORM, {1, 0}, D3D11_USAGE_DEFAULT, D3D11_BIND_RENDER_TARGET};
    CHECK(device->CreateTexture2D(&desc, nullptr, &target));
    CHECK(device->CreateRenderTargetView(target, nullptr, &rtv));
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    CHECK(device->CreateTexture2D(&desc, nullptr, &readback));
    idle();
    D3D11_VIEWPORT viewport{0, 0, 4, 4, 0, 1};
    UINT stride = sizeof(positions[0]), offset = 0;
    for (int round = 0; round < 2; ++round) {
        ctx->ClearRenderTargetView(rtv, red);
        ctx->OMSetRenderTargets(1, &rtv, nullptr);
        ctx->RSSetViewports(1, &viewport);
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ctx->IASetInputLayout(layout);
        ctx->IASetVertexBuffers(0, 1, &vertices, &stride, &offset);
        ctx->VSSetShader(vs, nullptr, 0);
        ctx->PSSetShader(ps, nullptr, 0);
        ctx->PSSetConstantBuffers(0, 1, &color);
        ctx->Draw(3, 0);
        ctx->CopyResource(readback, target);
        D3D11_MAPPED_SUBRESOURCE result{};
        CHECK(ctx->Map(readback, 0, D3D11_MAP_READ, 0, &result));
        assert(*static_cast<UINT *>(result.pData) == 0xff00ff00u);
        ctx->Unmap(readback, 0);
        ctx->ClearState();
    }
    readback->Release(); rtv->Release(); target->Release(); vertices->Release(); color->Release();
    layout->Release(); ps->Release(); vs->Release();
}

#ifdef TEST_D3D12
static void pipelines12(void *image, IMTLDXGIAdapter *adapter) {
    ID3D12Device *device = nullptr;
    auto create = symbol<decltype(&D3D12CreateDevice)>(image, "D3D12CreateDevice");
    CHECK(create(adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device)));
    checkDevice(adapter->GetMTLDevice().handle);
    // Creating a queue builds DXMT's occlusion-query resolver, not a game PSO.
    ID3D12CommandQueue *queue = nullptr;
    D3D12_COMMAND_QUEUE_DESC queueDesc{};
    CHECK(device->CreateCommandQueue(&queueDesc, IID_PPV_ARGS(&queue)));
    queue->Release();
    auto serialize = symbol<decltype(&D3D12SerializeRootSignature)>(image, "D3D12SerializeRootSignature");
    D3D12_DESCRIPTOR_RANGE range{D3D12_DESCRIPTOR_RANGE_TYPE_CBV, 1, 0, 1, 0};
    D3D12_ROOT_PARAMETER params[3]{};
    params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
    params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_CBV;
    params[2].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
    params[2].DescriptorTable = {1, &range};
    D3D12_ROOT_SIGNATURE_DESC desc{3, params};
    ID3DBlob *blob = nullptr;
    CHECK(serialize(&desc, D3D_ROOT_SIGNATURE_VERSION_1_0, &blob, nullptr));
    ID3D12RootSignature *root = nullptr;
    CHECK(device->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(), IID_PPV_ARGS(&root)));
    blob->Release();
    idle();
    D3D12_COMPUTE_PIPELINE_STATE_DESC cs{};
    cs.pRootSignature = root;
    cs.CS = {dxil_cs_int64, sizeof(dxil_cs_int64)};
    ID3D12PipelineState *pipeline = nullptr;
    CHECK(device->CreateComputePipelineState(&cs, IID_PPV_ARGS(&pipeline)));
    pipeline->Release();
    D3D12_GRAPHICS_PIPELINE_STATE_DESC gfx{};
    gfx.pRootSignature = root;
    gfx.VS = {dxil_vs_fullscreen, sizeof(dxil_vs_fullscreen)};
    gfx.PS = {dxil_ps_root_constant, sizeof(dxil_ps_root_constant)};
    gfx.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    gfx.SampleMask = ~0u;
    gfx.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    gfx.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    gfx.RasterizerState.DepthClipEnable = TRUE;
    gfx.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    gfx.NumRenderTargets = 1;
    gfx.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM;
    gfx.SampleDesc.Count = 1;
    CHECK(device->CreateGraphicsPipelineState(&gfx, IID_PPV_ARGS(&pipeline)));
    pipeline->Release(); root->Release(); device->Release();
}
#endif

extern "C" int probe(const char *library, const char *mode) {
    void *image = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!image) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    auto create = symbol<decltype(&CreateDXGIFactory1)>(image, "CreateDXGIFactory1");
    IDXGIFactory1 *factory = nullptr;
    IDXGIAdapter *adapter = nullptr;
    IMTLDXGIAdapter *metal = nullptr;
    CHECK(create(IID_PPV_ARGS(&factory)));
    CHECK(factory->EnumAdapters(0, &adapter));
    CHECK(adapter->QueryInterface(IID_PPV_ARGS(&metal)));
    if (!strcmp(mode, "11") || !strcmp(mode, "draw")) {
        ID3D11Device *device = nullptr;
        ID3D11DeviceContext *ctx = nullptr;
        auto create11 = symbol<decltype(&D3D11CreateDevice)>(image, "D3D11CreateDevice");
        CHECK(create11(metal, D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &device, nullptr, &ctx));
        checkDevice(metal->GetMTLDevice().handle);
        if (!strcmp(mode, "11")) compute11(device, ctx);
        else draw11(device, ctx);
        ctx->Release(); device->Release();
    }
#ifdef TEST_D3D12
    else if (!strcmp(mode, "12")) pipelines12(image, metal);
#endif
    else return 2;
    metal->Release(); adapter->Release(); factory->Release();
    return 0;
}
