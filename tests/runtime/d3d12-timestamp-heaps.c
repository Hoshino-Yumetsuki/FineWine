/* d3d12-timestamp-heaps: more timestamp query heaps than Metal has counter heaps.
 *
 * Metal allows a process 32 counter heaps of at most 4096 entries. Unreal Engine 5 makes
 * timestamp query heaps of 8192 as it goes; with a counter heap per 4096 queries of every
 * pool, the 17th failed with E_OUTOFMEMORY (patches/kosmickrisp/0071).
 *
 * Usage: d3d12-timestamp-heaps [entries per heap] [heaps]. Makes that many heaps (8192 and 40
 * by default) and says how many were made. Exit status 0 when all were.
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <d3d12.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv)
{
    UINT count = argc > 1 ? atoi(argv[1]) : 8192, want = argc > 2 ? atoi(argv[2]) : 40, i;
    D3D12_QUERY_HEAP_DESC hd = { D3D12_QUERY_HEAP_TYPE_TIMESTAMP, count, 0 };
    ID3D12Device *device; ID3D12QueryHeap *heap; HRESULT hr;

    if (FAILED(hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&device)))
    { printf("D3D12CreateDevice failed 0x%08lx\n", (unsigned long)hr); return 1; }
    for (i = 0; i < want; i++)
        if (FAILED(hr = ID3D12Device_CreateQueryHeap(device, &hd, &IID_ID3D12QueryHeap, (void **)&heap)))
            break;
    printf("timestamp heaps of %u made: %u of %u (last hr 0x%08lx)\n", count, i, want, (unsigned long)hr);
    fflush(stdout);
    return i == want ? 0 : 2;
}
