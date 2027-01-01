/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen D3D11 companion to tests/test-fex-x64-dynamic-upload.py.
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror fex-x64-dynamic-upload.c -o dynamic-upload.exe -ld3d11
 * The real host may keep up with either driver. The offline test controls
 * command consumption and is the deterministic regression test.
 */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <stdio.h>
#include <string.h>

enum { WIDTH = 67, HEIGHT = 11, ROW = WIDTH * 4, FRAMES = 17, TIMEOUT_MS = 30000 };
#define CHECK(call) do { HRESULT hr_ = (call); if (hr_ != S_OK) { \
    fprintf(stderr, "dynamic-upload: %s returned 0x%08lx\n", #call, (ULONG)hr_); goto done; } } while (0)
#define RELEASE(p) do { if (p) IUnknown_Release((IUnknown *)(p)); } while (0)

static void pattern(BYTE *row, UINT frame, UINT y)
{
    for (UINT x = 0; x < ROW; ++x) row[x] = (BYTE)(17 * (frame + 1) + 7 * y + 3 * x);
}

static BOOL batch(ID3D11Device *dev, ID3D11DeviceContext *ctx, UINT count, BOOL release_early)
{
    D3D11_TEXTURE2D_DESC desc = {0};
    ID3D11Texture2D *source = NULL, *copies[FRAMES] = {0};
    BYTE row[ROW];
    BOOL ok = FALSE;

    desc.Width = WIDTH;
    desc.Height = HEIGHT;
    desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.Usage = D3D11_USAGE_DYNAMIC;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    CHECK(ID3D11Device_CreateTexture2D(dev, &desc, NULL, &source));
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.BindFlags = 0;
    for (UINT i = 0; i < count; ++i)
        CHECK(ID3D11Device_CreateTexture2D(dev, &desc, NULL, &copies[i]));

    /* Keep the first Map cold. No flush, allocation or readback between
     * the paired Unmap, the snapshot and the next cached DISCARD. */
    for (UINT i = 0; i < count; ++i) {
        D3D11_MAPPED_SUBRESOURCE map = {0};
        CHECK(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)source, 0, D3D11_MAP_WRITE_DISCARD, 0, &map));
        BOOL valid = map.pData && map.RowPitch >= ROW;
        if (valid) {
            for (UINT y = 0; y < HEIGHT; ++y) {
                pattern(row, i, y);
                memcpy((BYTE *)map.pData + y * map.RowPitch, row, ROW);
            }
        }
        ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)source, 0);
        if (!valid) { fprintf(stderr, "dynamic-upload: invalid write map %u\n", i); goto done; }
        ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)copies[i], (ID3D11Resource *)source);
    }
    if (release_early) { RELEASE(source); source = NULL; }
    ID3D11DeviceContext_Flush(ctx);
    for (UINT i = 0; i < count; ++i) {
        D3D11_MAPPED_SUBRESOURCE map = {0};
        CHECK(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)copies[i], 0, D3D11_MAP_READ, 0, &map));
        BOOL valid = map.pData && map.RowPitch >= ROW;
        for (UINT y = 0; valid && y < HEIGHT; ++y) {
            const BYTE *got = (const BYTE *)map.pData + y * map.RowPitch;
            pattern(row, i, y);
            if (memcmp(row, got, ROW)) {
                UINT x = 0;
                while (x < ROW && row[x] == got[x]) ++x;
                if (x < ROW) fprintf(stderr, "dynamic-upload: frame=%u row=%u byte=%u expected=%02x got=%02x\n",
                                     i, y, x, row[x], got[x]);
                valid = FALSE;
            }
        }
        ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)copies[i], 0);
        if (!valid) { fprintf(stderr, "dynamic-upload: invalid readback %u\n", i); goto done; }
    }
    CHECK(ID3D11Device_GetDeviceRemovedReason(dev));
    printf("dynamic-upload: snapshots=%u early-release=%d ok\n", count, release_early);
    ok = TRUE;
done:
    for (UINT i = 0; i < count; ++i) RELEASE(copies[i]);
    RELEASE(source);
    return ok;
}

static DWORD WINAPI run(void *unused)
{
    ID3D11Device *dev = NULL;
    ID3D11DeviceContext *ctx = NULL;
    const D3D_FEATURE_LEVEL level = D3D_FEATURE_LEVEL_11_0;
    DWORD status = 1;
    (void)unused;
    CHECK(D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, &level, 1,
                            D3D11_SDK_VERSION, &dev, NULL, &ctx));
    if (batch(dev, ctx, 2, FALSE) && batch(dev, ctx, FRAMES, TRUE)) status = 0;
done:
    RELEASE(ctx);
    RELEASE(dev);
    return status;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    HANDLE worker = CreateThread(NULL, 0, run, NULL, 0, NULL);
    DWORD status = 1;
    if (!worker) return 1;
    if (WaitForSingleObject(worker, TIMEOUT_MS) != WAIT_OBJECT_0) {
        fprintf(stderr, "dynamic-upload: timeout or wait failure\n");
        TerminateProcess(GetCurrentProcess(), 124);
        return 124;
    }
    if (!GetExitCodeThread(worker, &status)) status = 1;
    CloseHandle(worker);
    puts(status ? "fex-x64-dynamic-upload: FAIL" : "fex-x64-dynamic-upload: PASS");
    return status ? 1 : 0;
}
