/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 guest for the socket-only WSD in fex-x64-dropdowns.py. Exercise the
 * same combo as native-menus.c, including the path that never tracks a menu. */
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

#ifndef __x86_64__
#error This test requires an AMD64 PE
#endif

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "dropdowns:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

static HWND box;
static unsigned opened, changed, closed;

static LRESULT CALLBACK proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_COMMAND && box && (HWND)lp == box)
    {
        if (HIWORD(wp) == CBN_DROPDOWN) ++opened;
        if (HIWORD(wp) == CBN_SELCHANGE) ++changed;
        if (HIWORD(wp) == CBN_CLOSEUP) ++closed;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

/* As in mac-look.c, opt in only after testing the unredirected USER32 class. */
static HANDLE activate_v6(ULONG_PTR *cookie)
{
    static const char manifest[] =
        "<assembly xmlns='urn:schemas-microsoft-com:asm.v1' manifestVersion='1.0'>"
        "<dependency><dependentAssembly><assemblyIdentity type='win32' name='Microsoft.Windows.Common-Controls' "
        "version='6.0.0.0' processorArchitecture='*' publicKeyToken='6595b64144ccf1df' language='*'/>"
        "</dependentAssembly></dependency></assembly>";
    WCHAR dir[MAX_PATH], path[MAX_PATH];
    ACTCTXW ctx = {.cbSize = sizeof(ctx), .lpSource = path};
    DWORD written, length = GetTempPathW(MAX_PATH, dir);
    HANDLE file, act;

    CHECK(length && length < MAX_PATH && GetTempFileNameW(dir, L"fwd", 0, path));
    file = CreateFileW(path, GENERIC_WRITE, 0, NULL, TRUNCATE_EXISTING, 0, NULL);
    CHECK(file != INVALID_HANDLE_VALUE);
    CHECK(WriteFile(file, manifest, sizeof(manifest) - 1, &written, NULL) && written == sizeof(manifest) - 1);
    CHECK(CloseHandle(file));
    act = CreateActCtxW(&ctx);
    CHECK(act != INVALID_HANDLE_VALUE && DeleteFileW(path) && ActivateActCtx(act, cookie));
    return act;
}

static void exercise(HWND root, HMODULE v6)
{
    static const WCHAR key[] = L"FINEWINE_MAC_DROPDOWNS";
    static const WCHAR *const values[] = {L"1", L"0", NULL};
    COMBOBOXINFO info = {.cbSize = sizeof(info)};
    const char *name = v6 ? "comctl32_v6" : "user32";
    unsigned i;

    box = CreateWindowExW(0, L"COMBOBOX", L"", WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST,
                          20, 20, 200, 200, root, (HMENU)50, GetModuleHandleW(NULL), NULL);
    CHECK(box && GetDpiForWindow(box) == GetDpiForSystem());
    /* The built-in class is registered by USER32 but its proc can be an
     * ntdll thunk. For v6, check the actual proc rather than just the manifest. */
    if (v6)
    {
        HMODULE owner;
        CHECK(GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                 (LPCWSTR)GetClassLongPtrW(box, GCLP_WNDPROC), &owner) && owner == v6);
    }
    else CHECK((HMODULE)GetClassLongPtrW(box, GCLP_HMODULE) == GetModuleHandleW(L"user32.dll"));
    CHECK(SendMessageW(box, CB_GETCOMBOBOXINFO, 0, (LPARAM)&info) && IsWindow(info.hwndList));
    CHECK(SendMessageW(box, CB_ADDSTRING, 0, (LPARAM)L"First") == 0);
    CHECK(SendMessageW(box, CB_ADDSTRING, 0, (LPARAM)L"Second") == 1);
    CHECK(SendMessageW(box, CB_ADDSTRING, 0, (LPARAM)L"Third") == 2);
    for (i = 0; i < ARRAYSIZE(values); ++i)
    {
        WCHAR value[2];
        char tag[48];
        DWORD len;

        CHECK(SetEnvironmentVariableW(key, values[i]));
        len = GetEnvironmentVariableW(key, value, ARRAYSIZE(value));
        CHECK(len == 1 || (!len && GetLastError() == ERROR_ENVVAR_NOT_FOUND));
        snprintf(tag, sizeof(tag), "FWDropdown:%s:%ls", name, len ? value : L"unset");
        CHECK(SetWindowTextA(root, tag));
        CHECK(SendMessageW(box, CB_SETCURSEL, 0, 0) == 0);
        opened = changed = closed = 0;
        SendMessageW(box, CB_SHOWDROPDOWN, TRUE, 0);
        printf("%s dpi=%u dropped=%d visible=%d selected=%d changes=%u\n", tag, GetDpiForWindow(box),
               (int)SendMessageW(box, CB_GETDROPPEDSTATE, 0, 0), !!IsWindowVisible(info.hwndList),
               (int)SendMessageW(box, CB_GETCURSEL, 0, 0), changed);
        fflush(stdout);
        SendMessageW(box, CB_SHOWDROPDOWN, FALSE, 0);
        CHECK(opened == 1 && closed == 1 && !SendMessageW(box, CB_GETDROPPEDSTATE, 0, 0));
        CHECK(!IsWindowVisible(info.hwndList));
    }
    CHECK(DestroyWindow(box));
    box = NULL;
}

int main(int argc, char **argv)
{
    WNDCLASSW wc = {.lpfnWndProc = proc, .hInstance = GetModuleHandleW(NULL), .lpszClassName = L"FWDropdown"};
    ULONG_PTR cookie;
    HMODULE v6;
    HANDLE act;
    HWND root;

    CHECK(argc == 2 && !strcmp(argv[1], "--socket-sink-only"));
    CHECK(SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_SYSTEM_AWARE));
    CHECK(RegisterClassW(&wc));
    root = CreateWindowExW(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, wc.lpszClassName, L"FWDropdown", WS_POPUP,
                           100, 100, 400, 300, NULL, NULL, wc.hInstance, NULL);
    CHECK(root && GetModuleHandleW(L"wineobelisk.drv"));
    ShowWindow(root, SW_SHOWNOACTIVATE);
    exercise(root, NULL);
    act = activate_v6(&cookie);
    v6 = LoadLibraryW(L"comctl32.dll");
    CHECK(v6 && GetProcAddress(v6, "TaskDialogIndirect"));
    exercise(root, v6);
    CHECK(DeactivateActCtx(0, cookie));
    ReleaseActCtx(act);
    CHECK(DestroyWindow(root));
    return 0;
}
