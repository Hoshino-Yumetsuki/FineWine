/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -O2 d3d12-detach-host.c -o detach-host.exe \
 *     -ld3d12 -ldxgi -ldxguid -luuid -luser32
 * Build the companion DLL beside the executable. In a disposable prefix,
 * run detach-host.exe with no argument, then with last and held separately.
 * Bound each invocation externally; an unfixed driver can hang on exit.
 *
 * Redirect stdout to a regular file. Run "held" under an external watchdog.
 * Exit 0: the queue had not reached the probe at the last fence sample.
 * No args: probe between presents. "last"/"held": probe before both.
 * Exit 1: setup failed. Exit 2: the queue already reached the probe.
 * Also require the DLL's return marker: ExitProcess sets its code first. */
#define COBJMACROS
#include <windows.h>
#include <d3d12.h>
#include <dxgi1_5.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef void (WINAPI *retain_fn)(IDXGISwapChain1 *, HANDLE, BOOL);

static int fail(const char *step, HRESULT hr)
{
    fprintf(stderr, "detach: %s failed 0x%08lx\n", step, (unsigned long)hr);
    return 1;
}

/* A status such as DXGI_STATUS_OCCLUDED does not count as a present. */
#define CHECK(call) do { HRESULT result = (call); if (result != S_OK) return fail(#call, result); } while (0)

int main(int argc, char **argv)
{
    const BOOL last = argc == 2 && !strcmp(argv[1], "last");
    const BOOL held = argc == 2 && !strcmp(argv[1], "held");
    const char *queued = last ? "detach: last queued two presents\n" :
                         held ? "detach: held queued two presents\n" :
                                "detach: queued two presents\n";
    DWORD length = (DWORD)strlen(queued);
    HANDLE marker = GetStdHandle(STD_OUTPUT_HANDLE);
    WNDCLASSW wc = { .lpfnWndProc = DefWindowProcW, .hInstance = GetModuleHandleW(NULL),
                     .lpszClassName = L"detach-host" };
    D3D12_COMMAND_QUEUE_DESC qd = { .Type = D3D12_COMMAND_LIST_TYPE_DIRECT };
    DXGI_SWAP_CHAIN_DESC1 desc = { .Width = 128, .Height = 128, .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
        .SampleDesc.Count = 1, .BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT, .BufferCount = 3,
        .SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD };
    ID3D12Device *device;
    ID3D12CommandQueue *queue;
    ID3D12Fence *gate, *progress;
    IDXGIFactory2 *factory;
    IDXGISwapChain1 *chain;
    HWND window;
    HANDLE ready;
    HMODULE dll;
    retain_fn retain;
    DWORD written, wait;
    HRESULT hr, opened;
    UINT64 completed;

    if (argc != 1 && !last && !held)
        return fail("expected no argument, last or held", E_INVALIDARG);
    if (!SetEnvironmentVariableA("NPT_PRESENT_QUEUE", "3"))
        return fail("SetEnvironmentVariable", HRESULT_FROM_WIN32(GetLastError()));
    if (!RegisterClassW(&wc)) return fail("RegisterClassW", HRESULT_FROM_WIN32(GetLastError()));
    window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, wc.lpszClassName, L"detach-host",
            WS_POPUP, 0, 0, 128, 128, NULL, NULL, wc.hInstance, NULL);
    if (!window) return fail("CreateWindowExW", HRESULT_FROM_WIN32(GetLastError()));
    ShowWindow(window, SW_SHOWNOACTIVATE);
    UpdateWindow(window);

    CHECK(CreateDXGIFactory1(&IID_IDXGIFactory2, (void **)&factory));
    CHECK(D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&device));
    CHECK(ID3D12Device_CreateCommandQueue(device, &qd, &IID_ID3D12CommandQueue, (void **)&queue));
    CHECK(IDXGIFactory2_CreateSwapChainForHwnd(factory, (IUnknown *)queue, window, &desc, NULL, NULL, &chain));
    CHECK(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&gate));
    CHECK(ID3D12Device_CreateFence(device, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&progress));

    /* Exercise first-present initialization before loading the last DLL.
     * The untouched flip buffers are already in PRESENT state. */
    ready = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!ready) return fail("CreateEventW", HRESULT_FROM_WIN32(GetLastError()));
    CHECK(IDXGISwapChain1_Present(chain, 0, 0));
    CHECK(ID3D12CommandQueue_Signal(queue, progress, 1));
    CHECK(ID3D12Fence_SetEventOnCompletion(progress, 1, ready));
    wait = WaitForSingleObject(ready, 5000);
    if (wait != WAIT_OBJECT_0)
        return fail("warmup", HRESULT_FROM_WIN32(wait == WAIT_TIMEOUT ? ERROR_TIMEOUT : GetLastError()));
    CloseHandle(ready);

    dll = LoadLibraryExW(L"detach-dll.dll", NULL, LOAD_LIBRARY_SEARCH_APPLICATION_DIR);
    if (!dll) return fail("LoadLibraryExW", HRESULT_FROM_WIN32(GetLastError()));
    retain = (retain_fn)(void *)GetProcAddress(dll, "RetainForDetach");
    if (!retain) return fail("GetProcAddress", HRESULT_FROM_WIN32(GetLastError()));

    /* On either control, even the probe precedes the first present.
     * Leave the original no-argument probe between them. */
    CHECK(ID3D12CommandQueue_Wait(queue, gate, 1));
    hr = S_OK;
    if (last || held) hr = ID3D12CommandQueue_Signal(queue, progress, 2);
    if (hr == S_OK) hr = IDXGISwapChain1_Present(chain, 1, DXGI_PRESENT_DO_NOT_WAIT);
    if (hr == S_OK && !last && !held) hr = ID3D12CommandQueue_Signal(queue, progress, 2);
    if (hr == S_OK) hr = IDXGISwapChain1_Present(chain, 1, DXGI_PRESENT_DO_NOT_WAIT);

    /* Do the ownership check and file I/O while the queue is still gated.
     * The chain has its own internal references to the presentation objects. */
    if (hr == S_OK && last)
    {
        ID3D12CommandQueue_Release(queue);
        IDXGIFactory2_Release(factory);
        ID3D12Device_Release(device);
        IDXGISwapChain1_AddRef(chain);
        if (IDXGISwapChain1_Release(chain) != 1) hr = E_UNEXPECTED;
    }
    if (hr == S_OK && held && ID3D12Fence_GetCompletedValue(gate) != 0)
        hr = E_UNEXPECTED;
    if (hr == S_OK && (!WriteFile(marker, queued, length, &written, NULL) || written != length))
        hr = E_FAIL;
    if (hr == S_OK) retain(chain, marker, last); /* Transfer the only app reference. */

    /* Only a successful "held" run models a lost signaler. No other thread
     * or lock is involved. Open the gate on setup failure in all modes. */
    opened = held && hr == S_OK ? S_OK : ID3D12Fence_Signal(gate, 1);
    if (hr != S_OK) return fail("queue presents and write marker", hr);
    if (opened != S_OK) return fail("open gate", opened);

    /* In "last", sample as late as possible without retaining a fence into
     * process detach. Never wait for either present to drain. */
    if (last) ID3D12Fence_Release(gate);
    completed = ID3D12Fence_GetCompletedValue(progress);
    if (last) ID3D12Fence_Release(progress);
    if (completed == UINT64_MAX) return fail("progress", DXGI_ERROR_DEVICE_REMOVED);
    ExitProcess(completed < 2 ? 0 : 2);
}
