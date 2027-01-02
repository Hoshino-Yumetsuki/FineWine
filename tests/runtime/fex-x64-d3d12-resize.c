/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -std=c11 -O2 -Wall -Wextra -Werror -s fex-x64-d3d12-resize.c \
 *   -o fex-x64-d3d12-resize.exe -ld3d12 -ldxgi -ldxguid -luuid -luser32
 * Default: FL12_0. Pass --fl11-1 for the DXMT contract, never auto-fallback.
 * The two samples are from the submitted back buffer, not a screenshot. Match
 * the window/chain records against WSD independently of DXGI's present count.
 */
#if !defined(__x86_64__) || !defined(_WIN64) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for Windows AMD64
#endif

#include "d3d12-probe.h"

#define NAME "fex-x64-d3d12-resize"
#define FORMAT DXGI_FORMAT_R8G8B8A8_UNORM
enum { SMALL_W = 128, SMALL_H = 96, LARGE_W = 256, LARGE_H = 144,
       READBACK_BYTES = LARGE_W * LARGE_H * 4, WAIT_MS = 10000 };

static struct { UINT chains, resizes, frames, samples, drains; } totals;
static const char *stage;
static IDXGIFactory4 *factory;
static ID3D12Device *device;
static ID3D12DescriptorHeap *heap;
static ID3D12Resource *readback;

struct cycle {
    UINT round, buffers, present;
    HWND window;
    ID3D12CommandQueue *queue;
    ID3D12CommandAllocator *allocator;
    ID3D12GraphicsCommandList *list;
    ID3D12Fence *fence;
    HANDLE ready;
    UINT64 serial;
    IDXGISwapChain3 *chain;
    ID3D12Resource *back;
};

static void mark(const struct cycle *c, const char *name)
{
    stage = name;
    fprintf(stderr, NAME ": stage=%s round=%u buffers=%u presents=%u frames=%u drains=%u\n",
            name, c ? c->round : 0, c ? c->buffers : 0, c ? c->present : 0, totals.frames, totals.drains);
}

static BOOL fail(const char *what, HRESULT hr)
{
    fprintf(stderr, NAME ": FAIL stage=%s %s hr=0x%08lx\n", stage, what, (ULONG)hr);
    return FALSE;
}

/* In particular DXGI_STATUS_OCCLUDED is not a successful submission. */
#define TRY(call) do { HRESULT result = (call); if (result != S_OK) return fail(#call, result); } while (0)
#define WIN(call) do { if (!(call)) return fail(#call, HRESULT_FROM_WIN32(GetLastError())); } while (0)
#define RELEASE(obj) do { if (obj) { IUnknown_Release((IUnknown *)(obj)); (obj) = NULL; } } while (0)

static BOOL drain(struct cycle *c)
{
    UINT64 value = ++c->serial;
    TRY(ID3D12CommandQueue_Signal(c->queue, c->fence, value));
    TRY(ID3D12Fence_SetEventOnCompletion(c->fence, value, c->ready));
    ULONGLONG start = GetTickCount64();
    for (;;)
    {
        ULONGLONG elapsed = GetTickCount64() - start;
        DWORD w = elapsed >= WAIT_MS ? WAIT_TIMEOUT : MsgWaitForMultipleObjectsEx(1, &c->ready,
                  WAIT_MS - (DWORD)elapsed, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (w == WAIT_OBJECT_0) break;
        if (w == WAIT_TIMEOUT)
        {
            fprintf(stderr, NAME ": fence=%llu timeout=%u ms\n", value, WAIT_MS);
            return fail("fence wait", HRESULT_FROM_WIN32(ERROR_TIMEOUT));
        }
        if (w != WAIT_OBJECT_0 + 1) return fail("fence wait", HRESULT_FROM_WIN32(GetLastError()));
        pump_messages();
    }
    UINT64 completed = ID3D12Fence_GetCompletedValue(c->fence);
    if (completed != value)
    {
        fprintf(stderr, NAME ": fence=%llu expected=%llu\n", completed, value);
        return fail("fence completion", E_FAIL);
    }
    ++totals.drains;
    pump_messages();
    return TRUE;
}

static void transition(struct cycle *c, D3D12_RESOURCE_STATES before, D3D12_RESOURCE_STATES after)
{
    D3D12_RESOURCE_BARRIER barrier = { .Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
        .Transition = { .pResource = c->back, .StateBefore = before, .StateAfter = after } };
    ID3D12GraphicsCommandList_ResourceBarrier(c->list, 1, &barrier);
}

static UINT rgba(const BYTE *p)
{
    return ((UINT)p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3];
}

static BOOL frame(struct cycle *c, UINT width, UINT height, UINT index)
{
    /* A different opaque colour on every frame, including across queue changes. */
    UINT n = totals.frames + 1;
    BYTE expected[4] = { (BYTE)(37 * n), (BYTE)(73 * n + 17), (BYTE)(109 * n + 41), 255 };
    float colour[4];
    for (UINT i = 0; i < 4; ++i) colour[i] = expected[i] / 255.0f;
    mark(c, "record");
    UINT current = IDXGISwapChain3_GetCurrentBackBufferIndex(c->chain);
    if (current != index)
    {
        fprintf(stderr, NAME ": index=%u expected=%u\n", current, index);
        return fail("buffer rotation", E_FAIL);
    }
    TRY(IDXGISwapChain3_GetBuffer(c->chain, current, &IID_ID3D12Resource, (void **)&c->back));
    D3D12_RESOURCE_DESC desc = ID3D12Resource_GetDesc(c->back);
    if (desc.Width != width || desc.Height != height || desc.Format != FORMAT)
    {
        fprintf(stderr, NAME ": back=%llux%u format=%u expected=%ux%u RGBA8\n", desc.Width, desc.Height,
                desc.Format, width, height);
        return fail("back buffer dimensions/format", E_FAIL);
    }

    D3D12_TEXTURE_COPY_LOCATION src = { .pResource = c->back, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX };
    D3D12_TEXTURE_COPY_LOCATION dst = { .pResource = readback, .Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT };
    UINT64 bytes = 0;
    ID3D12Device_GetCopyableFootprints(device, &desc, 0, 1, 0, &dst.PlacedFootprint, NULL, NULL, &bytes);
    UINT pitch = dst.PlacedFootprint.Footprint.RowPitch;
    if (dst.PlacedFootprint.Offset || pitch < width * 4 || bytes > READBACK_BYTES ||
        (UINT64)(height - 1) * pitch + width * 4 > bytes) return fail("readback footprint", E_FAIL);

    TRY(ID3D12CommandAllocator_Reset(c->allocator));
    TRY(ID3D12GraphicsCommandList_Reset(c->list, c->allocator, NULL));
    D3D12_CPU_DESCRIPTOR_HANDLE rtv = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(heap);
    ID3D12Device_CreateRenderTargetView(device, c->back, NULL, rtv);
    transition(c, D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET);
    ID3D12GraphicsCommandList_ClearRenderTargetView(c->list, rtv, colour, 0, NULL);
    transition(c, D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
    ID3D12GraphicsCommandList_CopyTextureRegion(c->list, &dst, 0, 0, 0, &src, NULL);
    transition(c, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_PRESENT);
    TRY(ID3D12GraphicsCommandList_Close(c->list));
    ID3D12CommandList *lists[] = { (ID3D12CommandList *)c->list };
    ID3D12CommandQueue_ExecuteCommandLists(c->queue, 1, lists);
    mark(c, "present");
    TRY(IDXGISwapChain3_Present(c->chain, 0, 0));
    ++c->present;
    mark(c, "frame-drain");
    if (!drain(c)) return FALSE;
    RELEASE(c->back);

    mark(c, "readback");
    UINT reported = 0;
    TRY(IDXGISwapChain3_GetLastPresentCount(c->chain, &reported));
    if (reported != c->present)
    {
        fprintf(stderr, NAME ": present count=%u expected=%u\n", reported, c->present);
        return fail("lifetime present count", E_FAIL);
    }
    D3D12_RANGE range = { 0, (SIZE_T)bytes }, no_writes = {0};
    BYTE *data = NULL;
    TRY(ID3D12Resource_Map(readback, 0, &range, (void **)&data));
    UINT first = rgba(data), last = rgba(data + (height - 1) * pitch + (width - 1) * 4);
    ID3D12Resource_Unmap(readback, 0, &no_writes);
    printf(NAME ": frame=%u round=%u chain=%u buffers=%u size=%ux%u index=%u present=%u fence=%llu "
           "rgba=%08x p0=%08x p1=%08x\n", n, c->round, totals.chains, c->buffers, width, height,
           current, reported, c->serial, rgba(expected), first, last);
    if (first != rgba(expected) || last != rgba(expected)) return fail("opposite corner pixels", E_FAIL);
    totals.samples += 2;
    ++totals.frames;
    return TRUE;
}

static BOOL chain(struct cycle *c, UINT buffers, UINT width, UINT height, UINT next_w, UINT next_h)
{
    c->buffers = buffers;
    c->present = 0;
    mark(c, "create-chain");
    DXGI_SWAP_CHAIN_DESC1 desc = { .Width = width, .Height = height, .Format = FORMAT, .SampleDesc.Count = 1,
        .BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT, .BufferCount = buffers, .SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD };
    IDXGISwapChain1 *initial = NULL;
    TRY(IDXGIFactory4_CreateSwapChainForHwnd(factory, (IUnknown *)c->queue, c->window, &desc, NULL, NULL, &initial));
    HRESULT hr = IDXGISwapChain1_QueryInterface(initial, &IID_IDXGISwapChain3, (void **)&c->chain);
    IDXGISwapChain1_Release(initial);
    TRY(hr);
    ++totals.chains;
    for (UINT phase = 0; phase < 2; ++phase)
    {
        if (phase)
        {
            width = next_w;
            height = next_h;
            mark(c, "resize-window");
            WIN(SetWindowPos(c->window, NULL, 0, 0, width, height, SWP_NOACTIVATE | SWP_NOZORDER));
            pump_messages();
            mark(c, "resize-buffers");
            TRY(IDXGISwapChain3_ResizeBuffers(c->chain, 0, width, height, DXGI_FORMAT_UNKNOWN, 0));
            ++totals.resizes;
        }
        RECT client;
        DXGI_SWAP_CHAIN_DESC1 got = {0};
        WIN(GetClientRect(c->window, &client));
        TRY(IDXGISwapChain3_GetDesc1(c->chain, &got));
        if (client.right != (LONG)width || client.bottom != (LONG)height || got.Width != width || got.Height != height ||
            got.BufferCount != buffers || got.Format != FORMAT || got.SwapEffect != DXGI_SWAP_EFFECT_FLIP_DISCARD)
        {
            fprintf(stderr, NAME ": client=%ldx%ld chain=%ux%u count=%u format=%u effect=%u expected=%ux%u\n",
                    client.right, client.bottom, got.Width, got.Height, got.BufferCount, got.Format, got.SwapEffect, width, height);
            return fail("window/chain dimensions or description", E_FAIL);
        }
        /* End each phase at index 1. ResizeBuffers must restart at index 0,
         * but GetLastPresentCount must not restart until the next chain. */
        for (UINT i = 0; i < buffers + 1; ++i)
            if (!frame(c, width, height, i % buffers)) return FALSE;
        if (IDXGISwapChain3_GetCurrentBackBufferIndex(c->chain) != 1) return fail("end-of-phase index", E_FAIL);
    }
    mark(c, "release-chain");
    RELEASE(c->chain);
    mark(c, "release-drain");
    return drain(c);
}

static BOOL run_cycle(struct cycle *c, const WNDCLASSW *wc)
{
    D3D12_COMMAND_QUEUE_DESC qd = { .Type = D3D12_COMMAND_LIST_TYPE_DIRECT };
    mark(c, "create-queue");
    TRY(ID3D12Device_CreateCommandQueue(device, &qd, &IID_ID3D12CommandQueue, (void **)&c->queue));
    TRY(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&c->fence));
    WIN((c->ready = CreateEventW(NULL, FALSE, FALSE, NULL)));
    TRY(ID3D12Device_CreateCommandAllocator(device, qd.Type, &IID_ID3D12CommandAllocator, (void **)&c->allocator));
    TRY(ID3D12Device_CreateCommandList(device, 0, qd.Type, c->allocator, NULL, &IID_ID3D12GraphicsCommandList, (void **)&c->list));
    TRY(ID3D12GraphicsCommandList_Close(c->list));
    mark(c, "create-window");
    WCHAR title[48];
    swprintf(title, ARRAYSIZE(title), L"FW-D3D12-resize-%u", c->round);
    c->window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, wc->lpszClassName, title,
            WS_POPUP, 0, 0, SMALL_W, SMALL_H, NULL, NULL, wc->hInstance, NULL);
    WIN(c->window);
    ShowWindow(c->window, SW_SHOWNOACTIVATE);
    pump_messages();
    if (!IsWindowVisible(c->window)) return fail("window not visible", E_FAIL);
    /* Optional host correlation only: On native Windows the property is absent. */
    printf(NAME ": round=%u hwnd=%lu wsd_slot=%lu title=%ls\n", c->round, HandleToULong(c->window),
           HandleToULong(GetPropW(c->window, L"__wine_obelisk_window")), title);
    if (!chain(c, 2, SMALL_W, SMALL_H, LARGE_W, LARGE_H) || !chain(c, 3, LARGE_W, LARGE_H, SMALL_W, SMALL_H))
        return FALSE;
    TRY(ID3D12Device_GetDeviceRemovedReason(device));
    return TRUE;
}

static BOOL run(const WNDCLASSW *wc, D3D_FEATURE_LEVEL minimum)
{
    mark(NULL, "create-factory");
    TRY(CreateDXGIFactory1(&IID_IDXGIFactory4, (void **)&factory));
    mark(NULL, minimum == D3D_FEATURE_LEVEL_12_0 ? "create-device-FL12_0" : "create-device-FL11_1");
    TRY(D3D12CreateDevice(NULL, minimum, &IID_ID3D12Device, (void **)&device));
    mark(NULL, "create-resources");
    D3D12_DESCRIPTOR_HEAP_DESC hd = { .Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
    TRY(ID3D12Device_CreateDescriptorHeap(device, &hd, &IID_ID3D12DescriptorHeap, (void **)&heap));
    D3D12_HEAP_PROPERTIES props = { .Type = D3D12_HEAP_TYPE_READBACK };
    D3D12_RESOURCE_DESC rd = { .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER, .Width = READBACK_BYTES,
        .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1, .SampleDesc.Count = 1, .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR };
    TRY(ID3D12Device_CreateCommittedResource(device, &props, D3D12_HEAP_FLAG_NONE, &rd,
            D3D12_RESOURCE_STATE_COPY_DEST, NULL, &IID_ID3D12Resource, (void **)&readback));
    for (UINT i = 1; i <= 3; ++i)
    {
        struct cycle c = { .round = i };
        BOOL ok = run_cycle(&c, wc);
        mark(&c, "destroy-window");
        RELEASE(c.back);
        RELEASE(c.chain);
        if (c.window && !DestroyWindow(c.window)) ok = fail("DestroyWindow", HRESULT_FROM_WIN32(GetLastError()));
        pump_messages();
        mark(&c, "release-queue");
        RELEASE(c.list);
        RELEASE(c.allocator);
        RELEASE(c.fence);
        RELEASE(c.queue);
        if (c.ready && !CloseHandle(c.ready)) ok = fail("CloseHandle", HRESULT_FROM_WIN32(GetLastError()));
        if (!ok) return FALSE;
    }
    return TRUE;
}

/* Present, ResizeBuffers and COM teardown can also stall before a fence wait. */
static DWORD WINAPI watchdog(void *finished)
{
    if (WaitForSingleObject(finished, 120000) != WAIT_OBJECT_0)
    {
        fputs(NAME ": FAIL watchdog timeout; see last stage\n", stderr);
        TerminateProcess(GetCurrentProcess(), 124);
    }
    return 0;
}

int main(int argc, char **argv)
{
    D3D_FEATURE_LEVEL minimum = D3D_FEATURE_LEVEL_12_0;
    if (argc == 2 && !strcmp(argv[1], "--fl11-1")) minimum = D3D_FEATURE_LEVEL_11_1;
    else if (argc != 1) { fputs("usage: " NAME " [--fl11-1]\n", stderr); return 2; }
    WNDCLASSW wc = { .lpfnWndProc = DefWindowProcW, .hInstance = GetModuleHandleW(NULL), .lpszClassName = L"FWResize12" };
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    HANDLE finished = CreateEventW(NULL, TRUE, FALSE, NULL);
    HANDLE thread = finished ? CreateThread(NULL, 0, watchdog, finished, 0, NULL) : NULL;
    if (!thread)
    {
        fprintf(stderr, NAME ": FAIL setup error=%lu\n", GetLastError());
        if (finished) CloseHandle(finished);
        return 1;
    }
    mark(NULL, "register-window");
    ATOM atom = RegisterClassW(&wc);
    BOOL ok = atom ? run(&wc, minimum) : fail("RegisterClassW", HRESULT_FROM_WIN32(GetLastError()));
    mark(NULL, "release-device");
    RELEASE(readback);
    RELEASE(heap);
    RELEASE(device);
    RELEASE(factory);
    if (atom && !UnregisterClassW(wc.lpszClassName, wc.hInstance)) ok = fail("UnregisterClassW", HRESULT_FROM_WIN32(GetLastError()));
    if (!SetEvent(finished) || WaitForSingleObject(thread, 5000) != WAIT_OBJECT_0)
    {
        fputs(NAME ": FAIL watchdog shutdown\n", stderr);
        return 1;
    }
    CloseHandle(thread);
    CloseHandle(finished);
    ok = ok && totals.chains == 6 && totals.resizes == 6 && totals.frames == 42 && totals.samples == 84 && totals.drains == 48;
    printf(NAME ": %s chains=%u resizes=%u frames=%u samples=%u drains=%u\n", ok ? "PASS" : "FAIL",
           totals.chains, totals.resizes, totals.frames, totals.samples, totals.drains);
    return !ok;
}
