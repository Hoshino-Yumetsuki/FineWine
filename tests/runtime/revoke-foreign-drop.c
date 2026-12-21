/* RevokeDragDrop on another process's window (runtime patch 0166).
 *
 * Tauri/wry apps revoke the drop target of every child window, WebView2's cross-process
 * Chromium windows included, and expect DRAGDROP_E_INVALIDHWND for those, as on Windows. Wine
 * released the other process's IDropTarget pointer and crashed (Hawakening Launcher).
 *
 * The parent registers a drop target on its window and starts itself with the window's handle;
 * the child revokes it and must get DRAGDROP_E_INVALIDHWND without crashing. The parent's own
 * registration must then still be there, and revoke normally. Prints "revoke-foreign-drop: ok".
 */
#define COBJMACROS
#include <windows.h>
#include <ole2.h>
#include <stdio.h>
#include <stdlib.h>

static LONG refs = 1;

static HRESULT WINAPI dt_QueryInterface(IDropTarget *iface, REFIID riid, void **out)
{
    if (IsEqualIID(riid, &IID_IUnknown) || IsEqualIID(riid, &IID_IDropTarget))
    {
        *out = iface;
        IDropTarget_AddRef(iface);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}
static ULONG WINAPI dt_AddRef(IDropTarget *iface) { return InterlockedIncrement(&refs); }
static ULONG WINAPI dt_Release(IDropTarget *iface) { return InterlockedDecrement(&refs); }
static HRESULT WINAPI dt_DragEnter(IDropTarget *iface, IDataObject *data, DWORD keys, POINTL pt, DWORD *effect) { return S_OK; }
static HRESULT WINAPI dt_DragOver(IDropTarget *iface, DWORD keys, POINTL pt, DWORD *effect) { return S_OK; }
static HRESULT WINAPI dt_DragLeave(IDropTarget *iface) { return S_OK; }
static HRESULT WINAPI dt_Drop(IDropTarget *iface, IDataObject *data, DWORD keys, POINTL pt, DWORD *effect) { return S_OK; }

static IDropTargetVtbl dt_vtbl = { dt_QueryInterface, dt_AddRef, dt_Release, dt_DragEnter, dt_DragOver, dt_DragLeave, dt_Drop };
/* Lives at an address only the parent has mapped, as Chromium's objects do, so that releasing
 * it from the child crashes the way Hawakening Launcher did. */
static IDropTarget *target;

int main(int argc, char **argv)
{
    char exe[MAX_PATH], cmd[MAX_PATH + 64];
    STARTUPINFOA si = { sizeof(si) };
    PROCESS_INFORMATION pi;
    DWORD code = 1;
    HRESULT hr;
    HWND hwnd;

    if (FAILED(OleInitialize(NULL))) { printf("FAIL OleInitialize\n"); return 1; }

    if (argc == 3 && !strcmp(argv[1], "child"))
    {
        hwnd = (HWND)(ULONG_PTR)_strtoui64(argv[2], NULL, 16);
        hr = RevokeDragDrop(hwnd);
        OleUninitialize();
        if (hr != DRAGDROP_E_INVALIDHWND) { printf("FAIL child RevokeDragDrop: %08lx\n", hr); return 2; }
        return 0;
    }

    hwnd = CreateWindowA("static", "revoke-foreign-drop", WS_OVERLAPPEDWINDOW, 0, 0, 100, 100, NULL, NULL, NULL, NULL);
    if (!hwnd) { printf("FAIL CreateWindow\n"); return 1; }
    if (!(target = VirtualAlloc((void *)0x185400000000, 0x10000, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE))
        && !(target = VirtualAlloc(NULL, 0x10000, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE)))
    { printf("FAIL VirtualAlloc\n"); return 1; }
    target->lpVtbl = &dt_vtbl;
    if ((hr = RegisterDragDrop(hwnd, target)) != S_OK) { printf("FAIL RegisterDragDrop: %08lx\n", hr); return 1; }

    GetModuleFileNameA(NULL, exe, sizeof(exe));
    snprintf(cmd, sizeof(cmd), "\"%s\" child %llx", exe, (unsigned long long)(ULONG_PTR)hwnd);
    if (!CreateProcessA(exe, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) { printf("FAIL CreateProcess\n"); return 1; }
    WaitForSingleObject(pi.hProcess, 60000);
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
    if (code) { printf("FAIL child exited with %08lx (a crash is c0000005)\n", code); return 1; }

    if (refs != 2) { printf("FAIL the child changed our drop target's references: %ld\n", refs); return 1; }
    if ((hr = RevokeDragDrop(hwnd)) != S_OK) { printf("FAIL own RevokeDragDrop: %08lx\n", hr); return 1; }
    if (refs != 1) { printf("FAIL own revoke left %ld references\n", refs); return 1; }

    DestroyWindow(hwnd);
    OleUninitialize();
    printf("revoke-foreign-drop: ok\n");
    return 0;
}
