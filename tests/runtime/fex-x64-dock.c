/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-clang -municode fex-x64-dock.c -o FineWineDock.exe -lole32 -luuid -luser32
 * Compare the expected snapshots below with +obelisk traces and the Dock.
 * COM returns S_OK even without the WSD capability; it cannot prove presentation.
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shobjidl.h>
#include <stdio.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "dock: failed line %d\n", __LINE__); return 1; } } while (0)

static void pump(DWORD ms)
{
    DWORD start = GetTickCount();
    MSG msg;
    while (GetTickCount() - start < ms) {
        MsgWaitForMultipleObjects(0, NULL, FALSE, 20, QS_ALLINPUT);
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}

static void expect(HWND hwnd, unsigned state, unsigned value)
{
    printf("dock: expect owner %#x state %u value %u\n", (unsigned)(UINT_PTR)hwnd, state, value);
    pump(350);
}

int wmain(void)
{
    ITaskbarList3 *list = NULL;
    HINSTANCE instance = GetModuleHandleW(NULL);
    HWND a, b, child;

    setvbuf(stdout, NULL, _IONBF, 0);
    CHECK(SUCCEEDED(CoInitialize(NULL)));
    CHECK(CoCreateInstance(&CLSID_TaskbarList, NULL, CLSCTX_INPROC_SERVER,
                           &IID_ITaskbarList3, (void **)&list) == S_OK);
    CHECK(ITaskbarList3_HrInit(list) == S_OK);
    a = CreateWindowW(L"STATIC", L"Dock progress A", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                      100, 100, 320, 180, NULL, NULL, instance, NULL);
    b = CreateWindowW(L"STATIC", L"Dock progress B", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                      450, 100, 320, 180, NULL, NULL, instance, NULL);
    CHECK(a && b && a != b);
    child = CreateWindowW(L"STATIC", L"Child", WS_CHILD | WS_VISIBLE, 10, 10, 80, 30, a, NULL, instance, NULL);
    CHECK(child && GetAncestor(child, GA_ROOT) == a);
    pump(300);
    CHECK(ITaskbarList3_SetProgressValue(list, a, 1, 4) == S_OK);
    expect(a, 2, 2500);
    CHECK(ITaskbarList3_SetProgressValue(list, child, 99, 100) == S_OK);
    printf("dock: ignore child %#x (no snapshot)\n", (unsigned)(UINT_PTR)child);
    CHECK(ITaskbarList3_SetProgressState(list, b, TBPF_INDETERMINATE) == S_OK);
    expect(b, 1, 0);
    CHECK(ITaskbarList3_SetProgressValue(list, b, 3, 4) == S_OK);
    expect(b, 2, 7500);
    CHECK(ITaskbarList3_SetProgressState(list, a, TBPF_PAUSED) == S_OK);
    expect(a, 8, 2500);
    CHECK(ITaskbarList3_SetProgressValue(list, a, 1, 2) == S_OK);
    expect(a, 8, 5000);
    CHECK(ITaskbarList3_SetProgressState(list, a, TBPF_NOPROGRESS) == S_OK);
    expect(a, 0, 0); /* falls back to B at 75% */
    CHECK(ITaskbarList3_SetProgressState(list, a, TBPF_NORMAL) == S_OK);
    expect(a, 2, 5000);
    CHECK(ITaskbarList3_SetProgressState(list, b, TBPF_ERROR) == S_OK);
    expect(b, 4, 7500);
    CHECK(DestroyWindow(b)); /* falls back to A at 50% without another COM update */
    puts("dock: destroyed B, expect A");
    pump(500);
    CHECK(ITaskbarList3_SetProgressState(list, a, TBPF_NOPROGRESS) == S_OK);
    expect(a, 0, 0);
    CHECK(DestroyWindow(a));
    ITaskbarList3_Release(list);
    CoUninitialize();
    puts("fex-x64-dock: PASS (COM only)");
    return 0;
}
