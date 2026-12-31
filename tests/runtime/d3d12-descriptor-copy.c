/* SPDX-License-Identifier: LGPL-2.1-or-later
 * d3d12-descriptor-copy.c: copy CPU descriptors to the same shader-visible slots
 * between dispatches. Rewrite the sources before the GPU sees each copy. The shader
 * reads the copied views and their neighbours and writes through the copied UAV. */
#define COBJMACROS
#define WIDL_C_INLINE_WRAPPERS
#include <windows.h>
#include <d3d12.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <string.h>

static const char shader[] =
    "Buffer<uint> before : register(t0);\n"
    "Texture2D<float> image : register(t1);\n"
    "Buffer<uint> typedData : register(t2);\n"
    "Buffer<uint> between : register(t3);\n"
    "ByteAddressBuffer rawData : register(t4);\n"
    "Texture2D<float> optionalImage : register(t5);\n"
    "Buffer<uint> after : register(t6);\n"
    "cbuffer C : register(b0) { uint constantWord; };\n"
    "RWBuffer<uint> result : register(u0);\n"
    "SamplerState pointSampler : register(s0);\n"
    "[numthreads(1, 1, 1)] void main() {\n"
    "    result[0] = before[0];\n"
    "    result[1] = (uint)image.SampleLevel(pointSampler, float2(1.25, 0.5), 0);\n"
    "    result[2] = typedData[1];\n"
    "    result[3] = between[0];\n"
    "    result[4] = rawData.Load(4);\n"
    "    result[5] = (uint)optionalImage.Load(int3(0, 0, 0));\n"
    "    result[6] = constantWord;\n"
    "    result[7] = after[0];\n"
    "}\n";

enum { WORDS = 8, OUTPUT_BYTES = 2 * WORDS * sizeof(UINT) };
static ID3D12Device *device;
static ID3D12CommandQueue *queue;
static ID3D12CommandAllocator *allocator;
static ID3D12GraphicsCommandList *list;
static ID3D12RootSignature *signature;
static ID3D12PipelineState *pipeline;
static ID3D12Resource *upload, *texture[2], *output, *readback;

struct table
{
    ID3D12DescriptorHeap *source, *visible;
    D3D12_CPU_DESCRIPTOR_HANDLE src, dst;
    D3D12_GPU_DESCRIPTOR_HANDLE gpu;
    UINT step;
};
static struct table views, samplers;

static void failed(const char *what, HRESULT hr)
{
    printf("d3d12-descriptor-copy: %s failed 0x%08lx\n", what, (unsigned long)hr);
    ExitProcess(1);
}
#define CHECK(hr, what) do { HRESULT hr_ = (hr); if (FAILED(hr_)) failed(what, hr_); } while (0)

static void make_pipeline(void)
{
    D3D12_DESCRIPTOR_RANGE ranges[] = {
        { D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 6, 0, 0, 0 },
        { D3D12_DESCRIPTOR_RANGE_TYPE_CBV, 1, 0, 0, 6 },
        { D3D12_DESCRIPTOR_RANGE_TYPE_UAV, 1, 0, 0, 7 },
        { D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 1, 6, 0, 8 },
    };
    D3D12_DESCRIPTOR_RANGE sampler = { D3D12_DESCRIPTOR_RANGE_TYPE_SAMPLER, 1, 0, 0, 0 };
    D3D12_ROOT_PARAMETER params[] = {
        { .ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE, .DescriptorTable = { 4, ranges } },
        { .ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE, .DescriptorTable = { 1, &sampler } },
    };
    D3D12_ROOT_SIGNATURE_DESC root = { .NumParameters = 2, .pParameters = params };
    D3D12_COMPUTE_PIPELINE_STATE_DESC desc = {0};
    ID3DBlob *blob, *messages = NULL;
    HRESULT hr;

    CHECK(D3D12SerializeRootSignature(&root, D3D_ROOT_SIGNATURE_VERSION_1_0, &blob, NULL), "SerializeRootSignature");
    CHECK(ID3D12Device_CreateRootSignature(device, 0, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob),
                                          &IID_ID3D12RootSignature, (void **)&signature), "CreateRootSignature");
    ID3D10Blob_Release(blob);
    hr = D3DCompile(shader, sizeof(shader) - 1, NULL, NULL, NULL, "main", "cs_5_0", 0, 0, &blob, &messages);
    if (messages)
    {
        fwrite(ID3D10Blob_GetBufferPointer(messages), 1, ID3D10Blob_GetBufferSize(messages), stderr);
        ID3D10Blob_Release(messages);
    }
    CHECK(hr, "D3DCompile (cs_5_0)");
    desc.pRootSignature = signature;
    desc.CS.pShaderBytecode = ID3D10Blob_GetBufferPointer(blob);
    desc.CS.BytecodeLength = ID3D10Blob_GetBufferSize(blob);
    CHECK(ID3D12Device_CreateComputePipelineState(device, &desc, &IID_ID3D12PipelineState, (void **)&pipeline),
          "CreateComputePipelineState");
    ID3D10Blob_Release(blob);
}

static void transition(ID3D12Resource *resource, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after)
{
    D3D12_RESOURCE_BARRIER b = { .Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION };
    b.Transition.pResource = resource;
    b.Transition.StateBefore = before;
    b.Transition.StateAfter = after;
    ID3D12GraphicsCommandList_ResourceBarrier(list, 1, &b);
}

static ID3D12Resource *resource(D3D12_HEAP_TYPE type, const D3D12_RESOURCE_DESC *desc, D3D12_RESOURCE_STATES state)
{
    D3D12_HEAP_PROPERTIES heap = { .Type = type };
    ID3D12Resource *r;
    CHECK(ID3D12Device_CreateCommittedResource(device, &heap, D3D12_HEAP_FLAG_NONE, desc, state, NULL,
                                              &IID_ID3D12Resource, (void **)&r), "CreateCommittedResource");
    return r;
}

static void make_resources(void)
{
    static const float texels[2][2] = { { 11, 12 }, { 21, 22 } };
    D3D12_RESOURCE_DESC d = { .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER, .Width = 1024, .Height = 1,
        .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc.Count = 1, .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
    D3D12_RANGE none = { 0, 0 };
    UINT *p, i, j;

    /* Each 512-byte block holds a texture row, then a 256-byte CBV also read through
     * typed and raw views. The padding at byte 128 supplies the UAV fill pattern. */
    upload = resource(D3D12_HEAP_TYPE_UPLOAD, &d, D3D12_RESOURCE_STATE_GENERIC_READ);
    CHECK(ID3D12Resource_Map(upload, 0, &none, (void **)&p), "Map (upload)");
    memset(p + 32, 0xcc, OUTPUT_BYTES);
    for (i = 0; i < 2; i++)
    {
        memcpy(p + i * 128, texels[i], sizeof(texels[i]));
        for (j = 0; j < 64; j++) p[i * 128 + 64 + j] = (i ? 0xb0000000 : 0xa0000000) + j;
    }
    ID3D12Resource_Unmap(upload, 0, NULL);

    d.Width = OUTPUT_BYTES;
    readback = resource(D3D12_HEAP_TYPE_READBACK, &d, D3D12_RESOURCE_STATE_COPY_DEST);
    d.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    output = resource(D3D12_HEAP_TYPE_DEFAULT, &d, D3D12_RESOURCE_STATE_COPY_DEST);
    d.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    d.Width = 2;
    d.Format = DXGI_FORMAT_R32_FLOAT;
    d.Flags = D3D12_RESOURCE_FLAG_NONE;
    d.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    for (i = 0; i < 2; i++)
    {
        D3D12_TEXTURE_COPY_LOCATION src = { .pResource = upload, .Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT };
        D3D12_TEXTURE_COPY_LOCATION dst = { .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX };
        dst.pResource = texture[i] = resource(D3D12_HEAP_TYPE_DEFAULT, &d, D3D12_RESOURCE_STATE_COPY_DEST);
        src.PlacedFootprint.Offset = i * 512;
        src.PlacedFootprint.Footprint = (D3D12_SUBRESOURCE_FOOTPRINT){ d.Format, 2, 1, 1, 256 };
        ID3D12GraphicsCommandList_CopyTextureRegion(list, &dst, 0, 0, 0, &src, NULL);
        transition(texture[i], D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE);
    }
}

static void make_table(struct table *t, D3D12_DESCRIPTOR_HEAP_TYPE type, UINT count, UINT src, UINT dst)
{
    D3D12_DESCRIPTOR_HEAP_DESC d = { .Type = type, .NumDescriptors = src + count };
    CHECK(ID3D12Device_CreateDescriptorHeap(device, &d, &IID_ID3D12DescriptorHeap, (void **)&t->source), "CPU heap");
    d.NumDescriptors = dst + count;
    d.Flags = D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE;
    CHECK(ID3D12Device_CreateDescriptorHeap(device, &d, &IID_ID3D12DescriptorHeap, (void **)&t->visible), "visible heap");
    t->step = ID3D12Device_GetDescriptorHandleIncrementSize(device, type);
    t->src = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(t->source);
    t->dst = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(t->visible);
    t->gpu = ID3D12DescriptorHeap_GetGPUDescriptorHandleForHeapStart(t->visible);
    t->src.ptr += src * t->step;
    t->dst.ptr += dst * t->step;
    t->gpu.ptr += dst * t->step;
}

static D3D12_CPU_DESCRIPTOR_HANDLE view(D3D12_CPU_DESCRIPTOR_HANDLE base, UINT slot)
{
    base.ptr += slot * views.step;
    return base;
}

static void write_source(UINT i)
{
    const UINT first = i * 128 + 64;
    D3D12_SHADER_RESOURCE_VIEW_DESC srv = { .Format = DXGI_FORMAT_R32_UINT, .ViewDimension = D3D12_SRV_DIMENSION_BUFFER,
        .Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING, .Buffer.NumElements = 4 };
    D3D12_CONSTANT_BUFFER_VIEW_DESC cbv = { ID3D12Resource_GetGPUVirtualAddress(upload) + first * 4, 256 };
    D3D12_UNORDERED_ACCESS_VIEW_DESC uav = { .Format = DXGI_FORMAT_R32_UINT, .ViewDimension = D3D12_UAV_DIMENSION_BUFFER,
        .Buffer.FirstElement = i * WORDS, .Buffer.NumElements = WORDS };
    D3D12_SAMPLER_DESC sampler = { .Filter = D3D12_FILTER_MIN_MAG_MIP_POINT, .MaxAnisotropy = 1,
        .ComparisonFunc = D3D12_COMPARISON_FUNC_NEVER, .MaxLOD = D3D12_FLOAT32_MAX };
    D3D12_CPU_DESCRIPTOR_HANDLE src = views.src;

    srv.Buffer.FirstElement = first + 4;
    ID3D12Device_CreateShaderResourceView(device, upload, &srv, view(src, 0));
    ID3D12Device_CreateShaderResourceView(device, texture[i], NULL, view(src, 1));
    srv.Buffer.FirstElement = first + 8;
    ID3D12Device_CreateShaderResourceView(device, upload, &srv, view(src, 2));
    srv.Buffer.FirstElement = first + 12;
    ID3D12Device_CreateShaderResourceView(device, upload, &srv, view(src, 3));
    srv.Buffer.FirstElement = first + 20;
    ID3D12Device_CreateShaderResourceView(device, upload, &srv, view(src, 8));
    srv.Format = DXGI_FORMAT_R32_TYPELESS;
    srv.Buffer.FirstElement = first + 16;
    srv.Buffer.Flags = D3D12_BUFFER_SRV_FLAG_RAW;
    ID3D12Device_CreateShaderResourceView(device, upload, &srv, view(src, 4));
    srv = (D3D12_SHADER_RESOURCE_VIEW_DESC){ .Format = DXGI_FORMAT_R32_FLOAT, .ViewDimension = D3D12_SRV_DIMENSION_TEXTURE2D,
        .Shader4ComponentMapping = D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING, .Texture2D.MipLevels = 1 };
    ID3D12Device_CreateShaderResourceView(device, i ? NULL : texture[0], &srv, view(src, 5));
    ID3D12Device_CreateConstantBufferView(device, &cbv, view(src, 6));
    ID3D12Device_CreateUnorderedAccessView(device, output, NULL, &uav, view(src, 7));
    /* At u = 1.25, clamp selects the second texel and wrap selects the first. */
    sampler.AddressU = sampler.AddressV = sampler.AddressW = i ? D3D12_TEXTURE_ADDRESS_MODE_WRAP : D3D12_TEXTURE_ADDRESS_MODE_CLAMP;
    ID3D12Device_CreateSampler(device, &sampler, samplers.src);
}

static void copy_ranges(void)
{
    D3D12_CPU_DESCRIPTOR_HANDLE src[] = { view(views.src, 1), view(views.src, 2), view(views.src, 5) };
    D3D12_CPU_DESCRIPTOR_HANDLE dst[] = { view(views.dst, 1), view(views.dst, 4) };
    const UINT src_sizes[] = { 1, 2, 3 }, dst_sizes[] = { 2, 4 };

    /* Pack the raw view next to the typed one. This source range now straddles
     * the destination gap. Slots 0, 3 and 8 must retain the first copy's views. */
    ID3D12Device_CopyDescriptorsSimple(device, 1, view(views.src, 3), view(views.src, 4), D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    ID3D12Device_CopyDescriptors(device, 2, dst, dst_sizes, 3, src, src_sizes, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    ID3D12Device_CopyDescriptors(device, 1, &samplers.dst, NULL, 1, &samplers.src, NULL, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER);
}

static void submit(void)
{
    ID3D12CommandList *commands[] = { (ID3D12CommandList *)list };
    ID3D12Fence *fence;
    HANDLE event = CreateEventW(NULL, FALSE, FALSE, NULL);
    DWORD wait;

    if (!event) failed("CreateEvent", HRESULT_FROM_WIN32(GetLastError()));
    CHECK(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence), "CreateFence");
    CHECK(ID3D12GraphicsCommandList_Close(list), "Close");
    ID3D12CommandQueue_ExecuteCommandLists(queue, 1, commands);
    CHECK(ID3D12CommandQueue_Signal(queue, fence, 1), "Signal");
    CHECK(ID3D12Fence_SetEventOnCompletion(fence, 1, event), "SetEventOnCompletion");
    wait = WaitForSingleObject(event, 60000);
    if (wait != WAIT_OBJECT_0) failed("GPU wait", HRESULT_FROM_WIN32(wait == WAIT_FAILED ? GetLastError() : wait));
    CHECK(ID3D12Device_GetDeviceRemovedReason(device), "GetDeviceRemovedReason");
    CloseHandle(event);
    ID3D12Fence_Release(fence);
    CHECK(ID3D12CommandAllocator_Reset(allocator), "allocator Reset");
    CHECK(ID3D12GraphicsCommandList_Reset(list, allocator, NULL), "list Reset");
}

static int dispatch(const char *what, UINT first, const UINT expected[WORDS])
{
    static const char *const names[] = { "left", "sample", "typed", "middle", "raw", "optional", "CBV", "right" };
    ID3D12DescriptorHeap *heaps[] = { views.visible, samplers.visible };
    D3D12_RANGE range = { 0, OUTPUT_BYTES }, none = { 0, 0 };
    UINT *got, i, wrong = 0;

    ID3D12GraphicsCommandList_CopyBufferRegion(list, output, 0, upload, 128, OUTPUT_BYTES);
    transition(output, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS);
    ID3D12GraphicsCommandList_SetPipelineState(list, pipeline);
    ID3D12GraphicsCommandList_SetComputeRootSignature(list, signature);
    ID3D12GraphicsCommandList_SetDescriptorHeaps(list, 2, heaps);
    ID3D12GraphicsCommandList_SetComputeRootDescriptorTable(list, 0, views.gpu);
    ID3D12GraphicsCommandList_SetComputeRootDescriptorTable(list, 1, samplers.gpu);
    ID3D12GraphicsCommandList_Dispatch(list, 1, 1, 1);
    transition(output, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE);
    ID3D12GraphicsCommandList_CopyBufferRegion(list, readback, 0, output, 0, OUTPUT_BYTES);
    transition(output, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COPY_DEST);
    submit();

    CHECK(ID3D12Resource_Map(readback, 0, &range, (void **)&got), "Map (readback)");
    for (i = 0; i < 2 * WORDS; i++)
    {
        UINT index = i - first;
        UINT want = index < WORDS ? expected[index] : 0xcccccccc;
        if (got[i] != want)
        {
            printf("%s: word %u (%s) 0x%08x, expected 0x%08x\n", what, i,
                   index < WORDS ? names[index] : "outside UAV", got[i], want);
            wrong++;
        }
    }
    if (!wrong) printf("%s: ok (UAV +%u, sample %u, optional %u, 16 words exact)\n", what, first, got[first + 1], got[first + 5]);
    ID3D12Resource_Unmap(readback, 0, &none);
    return wrong != 0;
}

int main(void)
{
    static const UINT simple[WORDS] = { 0xa0000004, 12, 0xa0000009, 0xa000000c, 0xa0000011, 11, 0xa0000000, 0xa0000014 };
    UINT ranged[WORDS] = { 0xa0000004, 21, 0xb0000009, 0xa000000c, 0xb0000011, 0, 0xb0000000, 0xa0000014 };
    D3D12_COMMAND_QUEUE_DESC q = { .Type = D3D12_COMMAND_LIST_TYPE_DIRECT };
    int failures;

    setvbuf(stdout, NULL, _IONBF, 0);
    CHECK(D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&device), "D3D12CreateDevice");
    CHECK(ID3D12Device_CreateCommandQueue(device, &q, &IID_ID3D12CommandQueue, (void **)&queue), "CreateCommandQueue");
    CHECK(ID3D12Device_CreateCommandAllocator(device, q.Type, &IID_ID3D12CommandAllocator, (void **)&allocator), "CreateCommandAllocator");
    CHECK(ID3D12Device_CreateCommandList(device, 0, q.Type, allocator, NULL, &IID_ID3D12GraphicsCommandList, (void **)&list), "CreateCommandList");
    make_pipeline();
    make_resources();
    make_table(&views, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 9, 2, 5);
    make_table(&samplers, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER, 1, 3, 1);

    write_source(0);
    ID3D12Device_CopyDescriptorsSimple(device, 9, views.dst, views.src, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
    ID3D12Device_CopyDescriptorsSimple(device, 1, samplers.dst, samplers.src, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER);
    write_source(1);
    failures = dispatch("CopyDescriptorsSimple snapshot", 0, simple);

    copy_ranges();
    write_source(0);
    failures += dispatch("CopyDescriptors 1+2+3 to 2+4", WORDS, ranged);

    /* Replace only the null SRV, then put it back. Both neighbours must stay live. */
    for (UINT i = 0; i < 2; i++)
    {
        ID3D12Device_CopyDescriptorsSimple(device, 1, view(views.dst, 5), view(views.src, 5), D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
        write_source(1 - i);
        ranged[5] = i ? 0 : 11;
        failures += dispatch(i ? "single SRV to null" : "single null to SRV", WORDS, ranged);
    }
    printf(failures ? "d3d12-descriptor-copy: FAILED\n" : "d3d12-descriptor-copy: ok\n");
    return failures != 0;
}
