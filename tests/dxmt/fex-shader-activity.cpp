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
#include <chrono>
#include <string_view>
#include <d3d12.h>
#include "dxil-shaders.h"
#endif

extern "C" void checkDevice(uint64_t handle);
extern "C" void checkWorkers(int d3d12);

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
static ID3D12Resource *buffer12(ID3D12Device *device, D3D12_HEAP_TYPE type, D3D12_RESOURCE_STATES state) {
    D3D12_HEAP_PROPERTIES heap{type};
    D3D12_RESOURCE_DESC desc{};
    desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    desc.Width = 2048;
    desc.Height = desc.DepthOrArraySize = desc.MipLevels = desc.SampleDesc.Count = 1;
    desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    if (type == D3D12_HEAP_TYPE_DEFAULT) desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    ID3D12Resource *buffer = nullptr;
    CHECK(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &desc, state, nullptr, IID_PPV_ARGS(&buffer)));
    return buffer;
}

// Dispatch the DXIL or DXBC kernel and render a 4x4 target. Distinct b0/b1
// values expose stale root offsets even when the library loads successfully.
static void readback12(ID3D12Device *device, ID3D12CommandQueue *queue, ID3D12RootSignature *root,
                       ID3D12PipelineState *compute, ID3D12PipelineState *graphics, DXGI_FORMAT format,
                       std::string_view mode) {
    ID3D12CommandAllocator *allocator = nullptr;
    ID3D12GraphicsCommandList *list = nullptr;
    CHECK(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&allocator)));
    CHECK(device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, nullptr, IID_PPV_ARGS(&list)));
    auto *upload = buffer12(device, D3D12_HEAP_TYPE_UPLOAD, D3D12_RESOURCE_STATE_GENERIC_READ);
    auto *output = buffer12(device, D3D12_HEAP_TYPE_DEFAULT, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    auto *readback = buffer12(device, D3D12_HEAP_TYPE_READBACK, D3D12_RESOURCE_STATE_COPY_DEST);
    void *mapped = nullptr;
    D3D12_RANGE empty{};
    CHECK(upload->Map(0, &empty, &mapped));
    auto *words = static_cast<UINT *>(mapped);
    memset(words, 0, 2048);
    for (UINT i = 0; i < 64; ++i) {
        words[i] = i;
        words[64 + i] = i + 5;
    }
    words[128] = 3;  // dxil_ps_root_constant index; as float, effectively zero for ps_root_color
    words[130] = words[131] = 0x3f800000;
    words[192] = 5;
    const float vertices[3][12] = {{-1, -1, 0, 1, 2, 2, 0, 1}, {-1, 3, 0, 1, 2, 2, 0, 1}, {3, -1, 0, 1, 2, 2, 0, 1}};
    memcpy(words + 256, vertices, sizeof(vertices));
    upload->Unmap(0, nullptr);
    const auto base = upload->GetGPUVirtualAddress();

    ID3D12DescriptorHeap *cbv = nullptr, *rtvs = nullptr;
    D3D12_DESCRIPTOR_HEAP_DESC hd{D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 1, D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE};
    CHECK(device->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&cbv)));
    D3D12_CONSTANT_BUFFER_VIEW_DESC view{base, 256};
    device->CreateConstantBufferView(&view, cbv->GetCPUDescriptorHandleForHeapStart());
    hd = {D3D12_DESCRIPTOR_HEAP_TYPE_RTV, 1};
    CHECK(device->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&rtvs)));
    D3D12_HEAP_PROPERTIES heap{D3D12_HEAP_TYPE_DEFAULT};
    D3D12_RESOURCE_DESC tex{};
    tex.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    tex.Width = tex.Height = 4;
    tex.DepthOrArraySize = tex.MipLevels = tex.SampleDesc.Count = 1;
    tex.Format = format;
    tex.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    ID3D12Resource *target = nullptr;
    CHECK(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &tex, D3D12_RESOURCE_STATE_RENDER_TARGET,
                                          nullptr, IID_PPV_ARGS(&target)));
    auto rtv = rtvs->GetCPUDescriptorHandleForHeapStart();
    device->CreateRenderTargetView(target, nullptr, rtv);
    if (mode == "12-cs") {
        // cs_or_add atomically adds to the first word instead of overwriting it.
        D3D12_RESOURCE_BARRIER transition{};
        transition.Transition = {output, 0, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_DEST};
        list->ResourceBarrier(1, &transition);
        list->CopyBufferRegion(output, 0, upload, 1536, 64);
        std::swap(transition.Transition.StateBefore, transition.Transition.StateAfter);
        list->ResourceBarrier(1, &transition);
    }
    const UINT b0 = mode == "12-root" ? 3 : 1, b1 = 4 - b0;
    list->SetDescriptorHeaps(1, &cbv);
    list->SetComputeRootSignature(root);
    list->SetPipelineState(compute);
    list->SetComputeRootUnorderedAccessView(0, output->GetGPUVirtualAddress());
    list->SetComputeRootConstantBufferView(b0, base);
    list->SetComputeRootConstantBufferView(b1, base + 256);
    list->SetComputeRootDescriptorTable(2, cbv->GetGPUDescriptorHandleForHeapStart());
    list->Dispatch(1, 1, 1);

    const float red[] = {1, 0, 0, 1};
    D3D12_VIEWPORT vp{0, 0, 4, 4, 0, 1};
    D3D12_RECT scissor{0, 0, 4, 4};
    list->ClearRenderTargetView(rtv, red, 0, nullptr);
    list->OMSetRenderTargets(1, &rtv, FALSE, nullptr);
    list->SetGraphicsRootSignature(root);
    list->SetPipelineState(graphics);
    list->SetGraphicsRootConstantBufferView(b0, base + 512);
    list->SetGraphicsRootConstantBufferView(b1, base + 768);
    list->SetGraphicsRootDescriptorTable(2, cbv->GetGPUDescriptorHandleForHeapStart());
    list->IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    D3D12_VERTEX_BUFFER_VIEW vb{base + 1024, sizeof(vertices), sizeof(vertices[0])};
    if (mode.starts_with("12-layout")) list->IASetVertexBuffers(0, 1, &vb);
    list->RSSetViewports(1, &vp);
    list->RSSetScissorRects(1, &scissor);
    list->DrawInstanced(3, 1, 0, 0);

    D3D12_RESOURCE_BARRIER barriers[2]{};
    barriers[0].Transition = {target, 0, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE};
    barriers[1].Transition = {output, 0, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE};
    list->ResourceBarrier(2, barriers);
    list->CopyBufferRegion(readback, 0, output, 0, 64);
    D3D12_TEXTURE_COPY_LOCATION dst{readback, D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT};
    dst.PlacedFootprint = {512, {format, 4, 4, 1, 256}};
    D3D12_TEXTURE_COPY_LOCATION src{target, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX};
    list->CopyTextureRegion(&dst, 0, 0, 0, &src, nullptr);
    CHECK(list->Close());
    ID3D12CommandList *lists[] = {list};
    ID3D12Fence *fence = nullptr;
    CHECK(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)));
    queue->ExecuteCommandLists(1, lists);
    CHECK(queue->Signal(fence, 1));
    CHECK(fence->SetEventOnCompletion(1, nullptr));
    CHECK(device->GetDeviceRemovedReason());

    CHECK(readback->Map(0, nullptr, &mapped));
    words = static_cast<UINT *>(mapped);
    for (UINT i = 0; i < 16; ++i) {
        UINT lo = 16 * (i / 2) + 2 * (i % 2);
        UINT expected = mode == "12-cs" ? (i == 0 ? 3u : 0u) : 0x0c080400u + lo * 0x01010101u;
        assert(words[i] == expected);
    }
    UINT pixel = format == DXGI_FORMAT_B8G8R8A8_UNORM ? 0xff00ffbfu : 0xffbfff00u;
    if (mode == "12-shader") pixel = 0xffff0000u;
    if (mode == "12-mask" || mode == "12-layout-offset") pixel = 0xff0000ffu;
    for (UINT y = 0; y < 4; ++y)
        for (UINT x = 0; x < 4; ++x) {
            UINT actual = words[128 + 64 * y + x];
            if (actual != pixel) {
                fprintf(stderr, "%s pixel (%u,%u): %#x, expected %#x\n", mode.data(), x, y, actual, pixel);
                exit(1);
            }
        }
    printf("readback=16 words (%#x...) + 16 pixels (%#x)\n", words[0], pixel);
    readback->Unmap(0, &empty);
    fence->Release(); list->Release(); allocator->Release(); rtvs->Release(); cbv->Release();
    target->Release(); upload->Release(); output->Release(); readback->Release();
}

static void pipelines12(void *image, IMTLDXGIAdapter *adapter, std::string_view mode) {
    ID3D12Device *device = nullptr;
    auto create = symbol<decltype(&D3D12CreateDevice)>(image, "D3D12CreateDevice");
    CHECK(create(adapter, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device)));
    checkDevice(adapter->GetMTLDevice().handle);
    // Creating a queue builds DXMT's occlusion-query resolver, not a game PSO.
    ID3D12CommandQueue *queue = nullptr;
    D3D12_COMMAND_QUEUE_DESC queueDesc{};
    CHECK(device->CreateCommandQueue(&queueDesc, IID_PPV_ARGS(&queue)));
    auto serialize = symbol<decltype(&D3D12SerializeRootSignature)>(image, "D3D12SerializeRootSignature");
    D3D12_DESCRIPTOR_RANGE range{D3D12_DESCRIPTOR_RANGE_TYPE_CBV, 1, 0, 1, 0};
    D3D12_ROOT_PARAMETER params[4]{};
    params[0].ParameterType = D3D12_ROOT_PARAMETER_TYPE_UAV;
    params[1].ParameterType = D3D12_ROOT_PARAMETER_TYPE_CBV;
    params[2].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
    params[2].DescriptorTable = {1, &range};
    params[3].ParameterType = D3D12_ROOT_PARAMETER_TYPE_CBV;
    params[3].Descriptor.ShaderRegister = 1;
    if (mode == "12-root") std::swap(params[1], params[3]);
    D3D12_ROOT_SIGNATURE_DESC desc{4, params, 0, nullptr, D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT};
    ID3DBlob *blob = nullptr;
    CHECK(serialize(&desc, D3D_ROOT_SIGNATURE_VERSION_1_0, &blob, nullptr));
    ID3D12RootSignature *root = nullptr;
    CHECK(device->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(), IID_PPV_ARGS(&root)));
    blob->Release();
    idle();
    D3D12_COMPUTE_PIPELINE_STATE_DESC cs{};
    cs.pRootSignature = root;
    cs.CS = {dxil_cs_int64, sizeof(dxil_cs_int64)};
    if (mode == "12-cs") cs.CS = {cs_or_add, sizeof(cs_or_add)};
    ID3D12PipelineState *compute = nullptr, *graphics = nullptr;
    D3D12_GRAPHICS_PIPELINE_STATE_DESC gfx{};
    gfx.pRootSignature = root;
    gfx.VS = {dxil_vs_fullscreen, sizeof(dxil_vs_fullscreen)};
    gfx.PS = {dxil_ps_root_constant, sizeof(dxil_ps_root_constant)};
    if (mode == "12-shader") gfx.PS = {ps_root_color, sizeof(ps_root_color)};
    const D3D12_INPUT_ELEMENT_DESC layout[] = {
        {"SV_POSITION", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, mode == "12-layout-offset" ? 16u : 0u},
        {"COLOR", 0, DXGI_FORMAT_R32G32B32A32_FLOAT, 0, 32},
    };
    if (mode.starts_with("12-layout")) {
        gfx.VS = {vs_passthrough, sizeof(vs_passthrough)};
        gfx.InputLayout = {layout, 2};
    }
    gfx.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
    gfx.SampleMask = mode == "12-mask" ? 0 : ~0u;
    gfx.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
    gfx.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
    gfx.RasterizerState.DepthClipEnable = TRUE;
    gfx.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
    gfx.NumRenderTargets = 1;
    gfx.RTVFormats[0] = mode == "12-format" ? DXGI_FORMAT_B8G8R8A8_UNORM : DXGI_FORMAT_R8G8B8A8_UNORM;
    gfx.SampleDesc.Count = 1;
    // Also time repeated creation with the same translation inputs. The
    // timer excludes validation readback, startup, device and root creation.
    const unsigned pairs = mode == "12-batch" ? 32 : 1;
    using namespace std::chrono;
    auto start = steady_clock::now();
    for (unsigned i = 0; i < pairs; ++i) {
        if (i) {
            compute->Release(); graphics->Release();
            compute = nullptr; graphics = nullptr;
        }
        CHECK(device->CreateComputePipelineState(&cs, IID_PPV_ARGS(&compute)));
        CHECK(device->CreateGraphicsPipelineState(&gfx, IID_PPV_ARGS(&graphics)));
    }
    auto elapsed = duration<double, std::micro>(steady_clock::now() - start);
    printf("pairs=%u pipeline-us=%.3f\n", pairs, elapsed.count());
    readback12(device, queue, root, compute, graphics, gfx.RTVFormats[0], mode);
    checkWorkers(1);
    graphics->Release(); compute->Release(); root->Release(); queue->Release(); device->Release();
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
        checkWorkers(0);
        ctx->Release(); device->Release();
    }
#ifdef TEST_D3D12
    else if (std::string_view(mode).starts_with("12")) pipelines12(image, metal, mode);
#endif
    else return 2;
    metal->Release(); adapter->Release(); factory->Release();
    return 0;
}
