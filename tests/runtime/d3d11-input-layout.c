/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen D3D11 input-layout regression. Run all, one named case, or --create-only.
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror d3d11-input-layout.c -o d3d11-input-layout.exe -ld3d11 -ld3dcompiler_47
 */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { PLAIN, PACKED, SYSTEM_IDS, VS_COUNT };
static const char *const entries[] = {"plain", "packed", "ids"};
static const char shader[] =
    "struct V { float4 value : COLOR0; float4 pos : SV_Position; };\n"
    "V plain(float2 p : POSITION, float2 a : TEXCOORD0, float2 b : TEXCOORD1) {\n"
    "    V o; o.pos = float4(2*p.x, p.y, 0.5, 1); o.value = float4(a, b); return o; }\n"
    "V packed(float2 p : POSITION, float4 c : COLOR0, float2 uv : TEXCOORD0,\n"
    "         float2 n : NORMAL, float4 t : TANGENT, uint4 j : BLENDINDICES, uint i : SV_InstanceID) {\n"
    "    V o; o.pos = float4(p.x*0.5 + i - 0.5, p.y, 0.5, 1);\n"
    "    o.value = float4(c.y, uv.x, n.y, t.z + j.x); return o; }\n"
    "V ids(uint v : SV_VertexID, uint i : SV_InstanceID) {\n"
    "    V o; o.pos = float4(v*0.5 + i - 1.0, (v & 1)*2.0 - 1.0, 0.5, 1);\n"
    "    o.value = float4(i, 0.25, 0.5, 1); return o; }\n"
    "float4 ps(float4 value : COLOR0) : SV_Target { return value; }\n";

static HRESULT compile(const char *entry, const char *profile, ID3DBlob **code)
{
    ID3DBlob *messages = NULL;
    HRESULT hr = D3DCompile(shader, sizeof(shader) - 1, NULL, NULL, NULL, entry, profile, 0, 0, code, &messages);
    if (messages)
    {
        fwrite(ID3D10Blob_GetBufferPointer(messages), 1, ID3D10Blob_GetBufferSize(messages), stderr);
        ID3D10Blob_Release(messages);
    }
    return hr;
}

/* One wide clockwise triangle, or one narrow triangle per pixel for DrawInstanced.
 * The spare float between TEXCOORD0 and TEXCOORD1 must still advance APPEND. */
static const float vertices[][7] = {
    {-1, -1, 0.125f, 0.25f, 0.875f, 0.5f, 0.75f},
    { 0,  1, 0.125f, 0.25f, 0.875f, 0.5f, 0.75f},
    { 1, -1, 0.125f, 0.25f, 0.875f, 0.5f, 0.75f},
};
static const struct {
    BYTE color[4];
    WORD uv[2]; /* binary16: 0.25 and 0.75 */
    SHORT normal[2];
    UINT tangent;
    BYTE joints[4];
} instances[] = {
    {{1,  51, 3, 4}, {0x3400, 0}, {0, -32767}, 341u << 20, {7, 0, 0, 0}},
    {{5, 204, 7, 8}, {0x3a00, 0}, {0,  32767}, 682u << 20, {9, 0, 0, 0}},
};

static int check_pixels(const char *name, UINT vs, const float *pixels)
{
    static const float expected[VS_COUNT][2][4] = {
        {{0.125f, 0.25f, 0.5f, 0.75f}, {0.125f, 0.25f, 0.5f, 0.75f}},
        {{0.2f, 0.25f, -1, 7 + 1/3.f}, {0.8f, 0.75f, 1, 9 + 2/3.f}},
        {{0, 0.25f, 0.5f, 1}, {1, 0.25f, 0.5f, 1}},
    };
    int ok = 1;
    for (UINT x = 0; x < 2; ++x)
    {
        const float *p = pixels + 4*x, *e = expected[vs][x];
        for (UINT c = 0; c < 4; ++c)
        {
            if (fabsf(p[c] - e[c]) < 0.001f) continue;
            fprintf(stderr, "%s: pixel %u got (%g,%g,%g,%g), expected (%g,%g,%g,%g)\n",
                    name, x, p[0], p[1], p[2], p[3], e[0], e[1], e[2], e[3]);
            ok = 0;
            break;
        }
    }
    return ok;
}

#define CHECK(call) do { HRESULT result = (call); if (result != S_OK) { \
    fprintf(stderr, "d3d11-input-layout: %s returned 0x%08lx\n", #call, (ULONG)result); \
    goto done; } } while (0)
#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)
#define CODE(blob) ID3D10Blob_GetBufferPointer(blob)
#define SIZE(blob) ID3D10Blob_GetBufferSize(blob)

int main(int argc, char **argv)
{
    const D3D11_INPUT_ELEMENT_DESC ordered[] = {
        {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0,  0, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0,  8, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 1, DXGI_FORMAT_R32G32_FLOAT, 0, 20, D3D11_INPUT_PER_VERTEX_DATA, 0},
    };
    const D3D11_INPUT_ELEMENT_DESC reversed[] = {ordered[2], ordered[1], ordered[0]};
    const D3D11_INPUT_ELEMENT_DESC swapped[] = {ordered[0], ordered[2], ordered[1]};
    D3D11_INPUT_ELEMENT_DESC mixed[] = {ordered[0], ordered[1], ordered[2]};
    const D3D11_INPUT_ELEMENT_DESC extra[] = {
        ordered[0], ordered[1],
        {"UNUSED", 0, DXGI_FORMAT_R32_FLOAT, 0, D3D11_APPEND_ALIGNED_ELEMENT, D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 1, DXGI_FORMAT_R32G32_FLOAT, 0, D3D11_APPEND_ALIGNED_ELEMENT, D3D11_INPUT_PER_VERTEX_DATA, 0},
    };
    const D3D11_INPUT_ELEMENT_DESC packed[] = {
        {"COLOR", 0, DXGI_FORMAT_R8G8B8A8_UNORM, 1, 0, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        ordered[0], /* APPEND on slot 1 must be independent of slot 0. */
        {"TEXCOORD", 0, DXGI_FORMAT_R16G16_FLOAT, 1, D3D11_APPEND_ALIGNED_ELEMENT, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"NORMAL", 0, DXGI_FORMAT_R16G16_SNORM, 1, D3D11_APPEND_ALIGNED_ELEMENT, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"TANGENT", 0, DXGI_FORMAT_R10G10B10A2_UNORM, 1, D3D11_APPEND_ALIGNED_ELEMENT, D3D11_INPUT_PER_INSTANCE_DATA, 1},
        {"BLENDINDICES", 0, DXGI_FORMAT_R8G8B8A8_UINT, 1, D3D11_APPEND_ALIGNED_ELEMENT, D3D11_INPUT_PER_INSTANCE_DATA, 1},
    };
    D3D11_INPUT_ELEMENT_DESC wrong_index[] = {ordered[0], ordered[1], ordered[2]};
    D3D11_INPUT_ELEMENT_DESC wrong_name[] = {ordered[0], ordered[1], ordered[2]};
    const struct {
        const char *name;
        UINT vs;
        const D3D11_INPUT_ELEMENT_DESC *elements;
        UINT count;
        HRESULT expected;
        BOOL validate_only;
    } cases[] = {
        {"ordered", PLAIN, ordered, ARRAYSIZE(ordered), S_OK, FALSE},
        {"reversed", PLAIN, reversed, ARRAYSIZE(reversed), S_OK, FALSE},
        {"swapped-uv", PLAIN, swapped, ARRAYSIZE(swapped), S_OK, FALSE},
        {"mixed-case", PLAIN, mixed, ARRAYSIZE(mixed), S_OK, FALSE},
        {"unused-append", PLAIN, extra, ARRAYSIZE(extra), S_OK, FALSE},
        {"packed-instance", PACKED, packed, ARRAYSIZE(packed), S_OK, FALSE},
        /* An empty array and a null descriptor pointer are distinct on D3D11. */
        {"system-only", SYSTEM_IDS, ordered, 0, S_OK, FALSE},
        {"null-descriptors", SYSTEM_IDS, NULL, 0, E_INVALIDARG, FALSE},
        {"empty-required", PLAIN, ordered, 0, E_INVALIDARG, FALSE},
        {"missing", PLAIN, ordered, 2, E_INVALIDARG, FALSE},
        {"wrong-index", PLAIN, wrong_index, ARRAYSIZE(wrong_index), E_INVALIDARG, FALSE},
        {"wrong-name", PLAIN, wrong_name, ARRAYSIZE(wrong_name), E_INVALIDARG, FALSE},
        /* ppInputLayout == NULL validates the signature without allocating a layout. */
        {"validate-valid", PLAIN, ordered, ARRAYSIZE(ordered), S_FALSE, TRUE},
        {"validate-wrong-name", PLAIN, wrong_name, ARRAYSIZE(wrong_name), E_INVALIDARG, TRUE},
        {"validate-empty", SYSTEM_IDS, ordered, 0, S_FALSE, TRUE},
    };
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    const D3D11_VIEWPORT viewport = {0, 0, 2, 1, 0, 1};
    const float clear[4] = {-1, -1, -1, -1};
    const UINT strides[] = {sizeof(vertices[0]), sizeof(instances[0])}, offsets[] = {0, 0};
    const D3D11_SUBRESOURCE_DATA data[] = {{vertices, 0, 0}, {instances, 0, 0}};
    D3D11_BUFFER_DESC bd = {0};
    D3D11_TEXTURE2D_DESC td = {0};
    D3D11_MAPPED_SUBRESOURCE map;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *ctx = NULL;
    ID3D11InputLayout *layout = NULL;
    ID3D11Buffer *buffers[2] = {0}, *unbound[2] = {0};
    ID3D11Texture2D *target = NULL, *staging = NULL;
    ID3D11RenderTargetView *rtv = NULL;
    ID3DBlob *code[VS_COUNT] = {0}, *pixel = NULL;
    ID3D11VertexShader *vs[VS_COUNT] = {0};
    ID3D11PixelShader *ps = NULL;
    int create_only = argc > 1 && !strcmp(argv[1], "--create-only");
    const char *filter = argc > 1 + create_only ? argv[1 + create_only] : NULL;
    int failures = 0, ok = 0;

    if (filter)
    {
        UINT k;
        for (k = 0; k < ARRAYSIZE(cases); ++k) if (!strcmp(filter, cases[k].name)) break;
        if (k == ARRAYSIZE(cases) || argc > 2 + create_only)
        {
            fprintf(stderr, "usage: d3d11-input-layout.exe [--create-only] [case-name]\ncases:");
            for (k = 0; k < ARRAYSIZE(cases); ++k) fprintf(stderr, " %s", cases[k].name);
            fprintf(stderr, "\n");
            return 2;
        }
        if (cases[k].expected != S_OK) create_only = 1;
    }
    mixed[0].SemanticName = "pOsItIoN";
    mixed[1].SemanticName = "texcoord";
    mixed[2].SemanticName = "TexCoord";
    wrong_index[2].SemanticIndex = 2;
    wrong_name[2].SemanticName = "COLOR";
    CHECK(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
          D3D11_SDK_VERSION, &device, NULL, &ctx));
    if (!create_only)
    {
        CHECK(compile("ps", "ps_4_0", &pixel));
        CHECK(ID3D11Device_CreatePixelShader(device, CODE(pixel), SIZE(pixel), NULL, &ps));
        bd.Usage = D3D11_USAGE_IMMUTABLE;
        bd.BindFlags = D3D11_BIND_VERTEX_BUFFER;
        for (UINT i = 0; i < ARRAYSIZE(buffers); ++i)
        {
            bd.ByteWidth = i ? sizeof(instances) : sizeof(vertices);
            CHECK(ID3D11Device_CreateBuffer(device, &bd, &data[i], &buffers[i]));
        }
        td.Width = 2;
        td.Height = td.MipLevels = td.ArraySize = td.SampleDesc.Count = 1;
        td.Format = DXGI_FORMAT_R32G32B32A32_FLOAT;
        td.BindFlags = D3D11_BIND_RENDER_TARGET;
        CHECK(ID3D11Device_CreateTexture2D(device, &td, NULL, &target));
        CHECK(ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)target, NULL, &rtv));
        td.Usage = D3D11_USAGE_STAGING;
        td.BindFlags = 0;
        td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        CHECK(ID3D11Device_CreateTexture2D(device, &td, NULL, &staging));
        ID3D11DeviceContext_RSSetViewports(ctx, 1, &viewport);
        ID3D11DeviceContext_IASetPrimitiveTopology(ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        ID3D11DeviceContext_PSSetShader(ctx, ps, NULL, 0);
    }
    for (UINT k = 0; k < ARRAYSIZE(cases); ++k)
    {
        const char *name = cases[k].name;
        UINT s = cases[k].vs;
        HRESULT hr;
        if (filter && strcmp(filter, name)) continue;
        fprintf(stderr, "d3d11-input-layout: %s\n", name);
        if (!code[s]) CHECK(compile(entries[s], "vs_4_0", &code[s]));
        hr = ID3D11Device_CreateInputLayout(device, cases[k].elements, cases[k].count,
                                            CODE(code[s]), SIZE(code[s]), cases[k].validate_only ? NULL : &layout);
        if (hr != cases[k].expected || !!layout != (hr == S_OK))
        {
            fprintf(stderr, "%s: CreateInputLayout returned 0x%08lx layout=%p, expected 0x%08lx\n",
                    name, (ULONG)hr, (void *)layout, (ULONG)cases[k].expected);
            ++failures;
        }
        else if (layout && !create_only)
        {
            if (!vs[s]) CHECK(ID3D11Device_CreateVertexShader(device, CODE(code[s]), SIZE(code[s]), NULL, &vs[s]));
            ID3D11DeviceContext_ClearRenderTargetView(ctx, rtv, clear);
            ID3D11DeviceContext_OMSetRenderTargets(ctx, 1, &rtv, NULL);
            ID3D11DeviceContext_IASetInputLayout(ctx, layout);
            ID3D11DeviceContext_IASetVertexBuffers(ctx, 0, s == PLAIN ? 1 : 2,
                                                  s == SYSTEM_IDS ? unbound : buffers, strides, offsets);
            ID3D11DeviceContext_VSSetShader(ctx, vs[s], NULL, 0);
            if (s == PLAIN) ID3D11DeviceContext_Draw(ctx, 3, 0);
            else ID3D11DeviceContext_DrawInstanced(ctx, 3, 2, 0, 0);
            ID3D11DeviceContext_OMSetRenderTargets(ctx, 0, NULL, NULL);
            ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)staging, (ID3D11Resource *)target);
            CHECK(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &map));
            failures += !check_pixels(name, s, map.pData);
            ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)staging, 0);
        }
        RELEASE(layout);
        layout = NULL;
    }
    CHECK(ID3D11Device_GetDeviceRemovedReason(device));
    ok = !failures;
done:
    if (ctx) ID3D11DeviceContext_ClearState(ctx);
    RELEASE(layout);
    for (UINT s = 0; s < VS_COUNT; ++s) { RELEASE(vs[s]); RELEASE(code[s]); }
    RELEASE(ps);
    RELEASE(pixel);
    RELEASE(rtv);
    RELEASE(staging);
    RELEASE(target);
    RELEASE(buffers[1]);
    RELEASE(buffers[0]);
    RELEASE(ctx);
    RELEASE(device);
    puts(ok ? "d3d11-input-layout: ok" : "d3d11-input-layout: FAILED");
    return !ok;
}
