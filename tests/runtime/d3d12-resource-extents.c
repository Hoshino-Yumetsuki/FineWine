/* SPDX-License-Identifier: LGPL-2.1-or-later
 * d3d12-resource-extents.c: resource sizes at the D3D12 consumer boundary.
 * From tests/runtime (substitute x86_64-w64-mingw32-clang for LLVM MinGW):
 * x86_64-w64-mingw32-gcc -std=c11 -O2 -Wall -Wextra -Werror d3d12-resource-extents.c -o d3d12-resource-extents.exe -ld3d12 -ldxguid -luuid
 * wine ./d3d12-resource-extents.exe
 * Run on FineWine. At tier 0 this deliberately tests the fully resident
 * reserved-buffer fallback. No mappings or sparse residency are tested.
 */
#define COBJMACROS
#define WIDL_C_INLINE_WRAPPERS
#include <windows.h>
#include <d3d12.h>
#include <stdint.h>
#include <stdio.h>

static ID3D12Device *device;
static D3D12_TILED_RESOURCES_TIER tier;
static char sentinel;

enum { ALIGNMENT = D3D12_DEFAULT_RESOURCE_PLACEMENT_ALIGNMENT, TILE_BYTES = 65536 };

static int queries(const D3D12_RESOURCE_DESC *desc, int valid)
{
    D3D12_RESOURCE_ALLOCATION_INFO allocation;
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT layout = {0};
    UINT64 size = 0, total = 0, row_bytes, pitch;
    UINT rows = 0;
    int buffer = desc->Dimension == D3D12_RESOURCE_DIMENSION_BUFFER;

    allocation = ID3D12Device_GetResourceAllocationInfo(device, 0, 1, desc);
    ID3D12Device_GetCopyableFootprints(device, desc, 0, 1, 0, &layout, &rows, &size, &total);
    printf(" alloc=%llu align=%llu copy=%llu", (unsigned long long)allocation.SizeInBytes,
           (unsigned long long)allocation.Alignment, (unsigned long long)total);
    if (!valid) return allocation.SizeInBytes == UINT64_MAX && total == UINT64_MAX;

    /* The last row ends at the last byte of data, not at the padded pitch. */
    row_bytes = desc->Width * (buffer ? 1 : 4);
    pitch = ((row_bytes + D3D12_TEXTURE_DATA_PITCH_ALIGNMENT - 1) / D3D12_TEXTURE_DATA_PITCH_ALIGNMENT)
            * D3D12_TEXTURE_DATA_PITCH_ALIGNMENT;
    if (allocation.Alignment != ALIGNMENT || allocation.SizeInBytes == UINT64_MAX ||
        allocation.SizeInBytes % ALIGNMENT || allocation.SizeInBytes < row_bytes * desc->Height * desc->DepthOrArraySize)
        return 0;
    if (buffer && allocation.SizeInBytes != ((desc->Width + ALIGNMENT - 1) / ALIGNMENT) * ALIGNMENT)
        return 0;
    return !layout.Offset && layout.Footprint.Format == desc->Format && layout.Footprint.Width == desc->Width &&
           layout.Footprint.Height == desc->Height && layout.Footprint.Depth == desc->DepthOrArraySize &&
           layout.Footprint.RowPitch == pitch && rows == desc->Height && size == row_bytes &&
           total == (desc->Height * desc->DepthOrArraySize - 1) * pitch + row_bytes;
}

static int reserved_bounds(ID3D12Resource *resource, UINT64 width)
{
    D3D12_SUBRESOURCE_TILING sub = { .StartTileIndexInOverallResource = UINT32_MAX };
    D3D12_HEAP_PROPERTIES properties = {0};
    UINT total = 0, count = 1;
    HRESULT hr;

    ID3D12Device_GetResourceTiling(device, resource, &total, NULL, NULL, &count, 0, &sub);
    hr = ID3D12Resource_GetHeapProperties(resource, &properties, NULL);
    printf(" tiles=%u heap_hr=0x%08lx", total, (unsigned long)hr);
    if (total != (width + TILE_BYTES - 1) / TILE_BYTES || count != 1 || sub.WidthInTiles != total ||
        sub.HeightInTiles != 1 || sub.DepthInTiles != 1 || sub.StartTileIndexInOverallResource != 0)
        return 0;

    /* The fallback has a committed heap even though it reports tile bounds.
     * A hardware-reserved buffer has no heap to query. */
    if (tier == D3D12_TILED_RESOURCES_TIER_NOT_SUPPORTED)
        return hr == S_OK && properties.Type == D3D12_HEAP_TYPE_DEFAULT;
    return hr == E_INVALIDARG;
}

enum creation { COMMITTED, PLACED, RESERVED, PAST_END };

static int created(enum creation kind, HRESULT hr, void *out, const D3D12_RESOURCE_DESC *expected)
{
    static const char *const names[] = { "committed", "placed", "reserved", "past_end" };
    ID3D12Resource *resource;
    D3D12_RESOURCE_DESC got;
    int ok = 0;

    printf(" %s=0x%08lx/%s", names[kind], (unsigned long)hr, !out ? "null" : out == &sentinel ? "unchanged" : "set");
    if (hr != S_OK || !out || out == &sentinel)
        return !expected && hr == E_INVALIDARG && !out;

    /* Release even an unexpected success, but do not inspect an invalid resource. */
    resource = out;
    if (expected)
    {
        got = ID3D12Resource_GetDesc(resource);
        ok = got.Dimension == expected->Dimension && got.Width == expected->Width && got.Height == expected->Height &&
             got.DepthOrArraySize == expected->DepthOrArraySize && got.MipLevels == expected->MipLevels &&
             got.Alignment == ALIGNMENT && got.Format == expected->Format && got.Layout == expected->Layout &&
             got.SampleDesc.Count == expected->SampleDesc.Count && got.SampleDesc.Quality == expected->SampleDesc.Quality &&
             got.Flags == expected->Flags;
        if (ok && got.Dimension == D3D12_RESOURCE_DIMENSION_BUFFER)
        {
            D3D12_GPU_VIRTUAL_ADDRESS va = ID3D12Resource_GetGPUVirtualAddress(resource);
            ok = va && va <= UINT64_MAX - got.Width;
            if (kind == RESERVED) ok &= reserved_bounds(resource, got.Width);
        }
        if (!ok) printf(" bad_%s=%llux%ux%u", names[kind], (unsigned long long)got.Width, got.Height, (UINT)got.DepthOrArraySize);
    }
    ID3D12Resource_Release(resource);
    return ok;
}

static int test_extent(const D3D12_RESOURCE_DESC *desc, int valid, ID3D12Heap *buffer_heap)
{
    D3D12_HEAP_PROPERTIES properties = { .Type = D3D12_HEAP_TYPE_DEFAULT };
    const D3D12_RESOURCE_DESC *expected = valid ? desc : NULL;
    void *out = &sentinel;
    HRESULT hr;
    int ok;

    printf("FWEXTENT %s=%llux%ux%u valid=%d", buffer_heap ? "buffer" : "texture3d",
           (unsigned long long)desc->Width, desc->Height, (UINT)desc->DepthOrArraySize, valid);
    /* Query failures must not hide creation failures, or the reverse. */
    ok = queries(desc, valid);
    hr = ID3D12Device_CreateCommittedResource(device, &properties, D3D12_HEAP_FLAG_NONE, desc,
            D3D12_RESOURCE_STATE_COMMON, NULL, &IID_ID3D12Resource, &out);
    ok &= created(COMMITTED, hr, out, expected);
    if (buffer_heap)
    {
        out = &sentinel;
        hr = ID3D12Device_CreatePlacedResource(device, buffer_heap, 0, desc, D3D12_RESOURCE_STATE_COMMON,
                NULL, &IID_ID3D12Resource, &out);
        ok &= created(PLACED, hr, out, expected);
        out = &sentinel;
        hr = ID3D12Device_CreateReservedResource(device, desc, D3D12_RESOURCE_STATE_COMMON,
                NULL, &IID_ID3D12Resource, &out);
        ok &= created(RESERVED, hr, out, expected);

        /* The same 65537 bytes fit at offset 0 but exceed the second slot by one byte. */
        if (desc->Width == ALIGNMENT + 1)
        {
            out = &sentinel;
            hr = ID3D12Device_CreatePlacedResource(device, buffer_heap, ALIGNMENT, desc, D3D12_RESOURCE_STATE_COMMON,
                    NULL, &IID_ID3D12Resource, &out);
            ok &= created(PAST_END, hr, out, NULL);
        }
    }
    printf(" ok=%d\n", ok);
    return ok;
}

int main(void)
{
    static const struct { UINT width, height; UINT16 depth; int valid; } buffers[] = {
        { 0, 1, 1, 0 }, { 1, 1, 1, 1 }, { 32, 1, 1, 1 }, { 65537, 1, 1, 1 },
        { 32, 0, 1, 0 }, { 32, 1, 0, 0 }, { 32, 2, 1, 0 }, { 32, 1, 2, 0 },
    }, textures[] = {
        { 1, 1, 1, 1 }, { 3, 2, 2, 1 }, { 0, 1, 1, 0 }, { 1, 0, 1, 0 }, { 1, 1, 0, 0 },
    };
    D3D12_RESOURCE_DESC desc = { .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER,
        .MipLevels = 1, .SampleDesc.Count = 1, .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
    D3D12_HEAP_DESC hd = { .SizeInBytes = 2 * ALIGNMENT, .Properties.Type = D3D12_HEAP_TYPE_DEFAULT,
        .Flags = D3D12_HEAP_FLAG_ALLOW_ONLY_BUFFERS };
    D3D12_FEATURE_DATA_D3D12_OPTIONS options = {0};
    ID3D12Heap *heap;
    void *out = &sentinel;
    HRESULT hr;
    int ok = 0;

    setvbuf(stdout, NULL, _IONBF, 0);
    hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, &out);
    printf("FWEXTENT fl=0xb000 device_hr=0x%08lx\n", (unsigned long)hr);
    if (hr != S_OK || !out || out == &sentinel) goto done;
    device = out;
    hr = ID3D12Device_CheckFeatureSupport(device, D3D12_FEATURE_D3D12_OPTIONS, &options, sizeof(options));
    if (hr != S_OK) { printf("FWEXTENT options_hr=0x%08lx\n", (unsigned long)hr); goto done; }
    tier = options.TiledResourcesTier;
    printf("FWEXTENT advertised_tier=%u reserved_test=%s\n", (UINT)tier,
           tier == D3D12_TILED_RESOURCES_TIER_NOT_SUPPORTED ? "resident_fallback" : "reserved");
    out = &sentinel;
    hr = ID3D12Device_CreateHeap(device, &hd, &IID_ID3D12Heap, &out);
    printf("FWEXTENT heap_hr=0x%08lx\n", (unsigned long)hr);
    if (hr != S_OK || !out || out == &sentinel) goto done;
    heap = out;

    ok = 1;
    for (UINT i = 0; i < sizeof(buffers) / sizeof(buffers[0]); ++i)
    {
        desc.Width = buffers[i].width;
        desc.Height = buffers[i].height;
        desc.DepthOrArraySize = buffers[i].depth;
        ok &= test_extent(&desc, buffers[i].valid, heap);
    }
    ID3D12Heap_Release(heap);

    desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE3D;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    for (UINT i = 0; i < sizeof(textures) / sizeof(textures[0]); ++i)
    {
        desc.Width = textures[i].width;
        desc.Height = textures[i].height;
        desc.DepthOrArraySize = textures[i].depth;
        ok &= test_extent(&desc, textures[i].valid, NULL);
    }
    hr = ID3D12Device_GetDeviceRemovedReason(device);
    printf("FWEXTENT removed_hr=0x%08lx\n", (unsigned long)hr);
    ok &= hr == S_OK;

done:
    if (device) ID3D12Device_Release(device);
    printf("FWEXTENT result=%d\n", !ok);
    return !ok;
}
