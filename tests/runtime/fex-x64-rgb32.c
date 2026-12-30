/* SPDX-License-Identifier: LGPL-2.1-or-later
 * DXMT 0011: offscreen D3D11 typed buffer loads. No swap chain or window.
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror fex-x64-rgb32.c -o fex-x64-rgb32.exe -ld3d11 -ld3dcompiler_47
 */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <stdio.h>
#include <string.h>

enum { FIRST = 2, COUNT = 5, WIDTH = COUNT + 1 };

/* As in fex-x64-d3d.c, cover the target with one oversized triangle. */
static const char vertex_shader[] =
    "float4 main(uint i : SV_VertexID) : SV_Position {"
    "    float2 p = float2((i << 1) & 2, i & 2);"
    "    return float4(p.x * 2 - 1, 1 - p.y * 2, 0.5, 1);"
    "}";
static const char pixel_shader[] =
    "Buffer<float3> triples : register(t0);\n"
    "Buffer<float> scalars : register(t1);\n"
    "float4 main(float4 pos : SV_Position) : SV_Target {"
    "    int i = (int)pos.x;"
    "    return float4(triples.Load(i), scalars.Load(i));"
    "}";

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

#define CHECK(call) do { \
    HRESULT result = (call); \
    if (result != S_OK) { \
        fprintf(stderr, "fex-x64-rgb32: %s returned 0x%08lx\n", #call, (ULONG)result); \
        goto done; \
    } \
} while (0)
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)

int main(void)
{
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    const D3D11_VIEWPORT viewport = {0, 0, WIDTH, 1, 0, 1};
    const float clear[4] = {0};
    /* Keep a nonzero triple after the view. Index COUNT must read zero even
     * though its backing bytes exist. The R32 control in alpha never reads OOB. */
    float data[3 * (FIRST + COUNT + 1)];
    D3D11_SUBRESOURCE_DATA initial = {data, 0, 0};
    D3D11_BUFFER_DESC buffer_desc = {0};
    D3D11_SHADER_RESOURCE_VIEW_DESC view = {0};
    D3D11_TEXTURE2D_DESC desc = {0};
    D3D11_MAPPED_SUBRESOURCE map;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *context = NULL;
    ID3D11Buffer *buffer = NULL;
    ID3D11ShaderResourceView *srv[2] = {NULL, NULL};
    ID3D11Texture2D *output = NULL, *staging = NULL;
    ID3D11RenderTargetView *target = NULL;
    ID3D11VertexShader *vs = NULL;
    ID3D11PixelShader *ps = NULL;
    ID3DBlob *v = NULL, *p = NULL;
    int ok = 0, mismatches = 0;

    CHECK(compile(vertex_shader, "vs_4_0", &v));
    CHECK(compile(pixel_shader, "ps_4_0", &p));
    CHECK(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
          D3D11_SDK_VERSION, &device, NULL, &context));
    CHECK(ID3D11Device_CreateVertexShader(device, ID3D10Blob_GetBufferPointer(v),
          ID3D10Blob_GetBufferSize(v), NULL, &vs));
    CHECK(ID3D11Device_CreatePixelShader(device, ID3D10Blob_GetBufferPointer(p),
          ID3D10Blob_GetBufferSize(p), NULL, &ps));

    for (UINT i = 0; i < ARRAYSIZE(data); ++i) data[i] = (float)(i + 1);
    buffer_desc.ByteWidth = sizeof(data);
    buffer_desc.Usage = D3D11_USAGE_IMMUTABLE;
    buffer_desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    CHECK(ID3D11Device_CreateBuffer(device, &buffer_desc, &initial, &buffer));
    view.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
    view.Format = DXGI_FORMAT_R32G32B32_FLOAT;
    view.Buffer.FirstElement = FIRST;
    view.Buffer.NumElements = COUNT;
    CHECK(ID3D11Device_CreateShaderResourceView(device, (ID3D11Resource *)buffer, &view, &srv[0]));
    view.Format = DXGI_FORMAT_R32_FLOAT;
    view.Buffer.FirstElement = 0;
    view.Buffer.NumElements = ARRAYSIZE(data);
    CHECK(ID3D11Device_CreateShaderResourceView(device, (ID3D11Resource *)buffer, &view, &srv[1]));

    /* Full float output preserves the small integers exactly, without UNORM clamping. */
    desc.Width = WIDTH;
    desc.Height = desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_R32G32B32A32_FLOAT;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_RENDER_TARGET;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &output));
    CHECK(ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)output, NULL, &target));
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    CHECK(ID3D11Device_CreateTexture2D(device, &desc, NULL, &staging));

    ID3D11DeviceContext_ClearRenderTargetView(context, target, clear);
    ID3D11DeviceContext_OMSetRenderTargets(context, 1, &target, NULL);
    ID3D11DeviceContext_RSSetViewports(context, 1, &viewport);
    ID3D11DeviceContext_IASetPrimitiveTopology(context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ID3D11DeviceContext_VSSetShader(context, vs, NULL, 0);
    ID3D11DeviceContext_PSSetShader(context, ps, NULL, 0);
    ID3D11DeviceContext_PSSetShaderResources(context, 0, 2, srv);
    ID3D11DeviceContext_Draw(context, 3, 0);
    ID3D11DeviceContext_OMSetRenderTargets(context, 0, NULL, NULL);
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)staging, (ID3D11Resource *)output);
    CHECK(ID3D11DeviceContext_Map(context, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map));
    for (UINT i = 0; i < WIDTH; ++i)
    {
        const float *pixel = (const float *)map.pData + 4 * i;
        const float zero[3] = {0};
        const float *rgb = i < COUNT ? data + 3 * (FIRST + i) : zero;
        /* Before 0011, index 0 returns (3,0,0) rather than (7,8,9). */
        if (pixel[0] == rgb[0] && pixel[1] == rgb[1] && pixel[2] == rgb[2] && pixel[3] == data[i]) continue;
        fprintf(stderr, "fex-x64-rgb32: FirstElement=%u index=%u got (%g,%g,%g) R32=%g, expected (%g,%g,%g) R32=%g\n",
                FIRST, i, pixel[0], pixel[1], pixel[2], pixel[3], rgb[0], rgb[1], rgb[2], data[i]);
        ++mismatches;
    }
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)staging, 0);
    CHECK(ID3D11Device_GetDeviceRemovedReason(device));
    ok = !mismatches;
done:
    if (context) ID3D11DeviceContext_ClearState(context);
    RELEASE(v);
    RELEASE(p);
    RELEASE(vs);
    RELEASE(ps);
    RELEASE(target);
    RELEASE(staging);
    RELEASE(output);
    RELEASE(srv[1]);
    RELEASE(srv[0]);
    RELEASE(buffer);
    RELEASE(context);
    RELEASE(device);
    puts(ok ? "fex-x64-rgb32: PASS" : "fex-x64-rgb32: FAIL");
    return !ok;
}
