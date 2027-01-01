/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Only used against the socket-only WSD in fex-x64-native-shell.py.
 * No notification, visible Cocoa window or permission request. */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commctrl.h>
#include <shobjidl.h>
#include <stdio.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "shell: failure %d: %s\n", __LINE__, #expr); return 1; } } while (0)

static void pump(void)
{
    MSG msg;
    DWORD start = GetTickCount();
    while (GetTickCount() - start < 100) {
        MsgWaitForMultipleObjects(0, NULL, FALSE, 10, QS_ALLINPUT);
        while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}

int main(int argc, char **argv)
{
    INITCOMMONCONTROLSEX cc = {sizeof(cc), ICC_BAR_CLASSES | ICC_PROGRESS_CLASS};
    HWND root, button, check, radio, progress, slider;
    HICON image = LoadIconW(NULL, MAKEINTRESOURCEW(32512));
    ITaskbarList3 *list = NULL;
    CHECK(argc == 2 && SetEnvironmentVariableW(L"FINEWINE_LIVE_CONTROLS", argv[1][0] == '1' ? L"1" : L"0"));
    CHECK(InitCommonControlsEx(&cc) && image);
    CHECK(SUCCEEDED(CoInitialize(NULL)));
    CHECK(CoCreateInstance(&CLSID_TaskbarList, NULL, CLSCTX_INPROC_SERVER, &IID_ITaskbarList3, (void **)&list) == S_OK);
    CHECK(ITaskbarList3_HrInit(list) == S_OK);
    root = CreateWindowExW(WS_EX_NOACTIVATE, L"STATIC", L"Shell109", WS_POPUP,
                           20, 20, 460, 340, NULL, NULL, GetModuleHandleW(NULL), NULL);
    CHECK(root);
#define CHILD(cls, text, flags, y) CreateWindowExW(0, cls, text, WS_CHILD | WS_VISIBLE | (flags), \
                                                   10, y, 185, 26, root, NULL, GetModuleHandleW(NULL), NULL)
    button = CHILD(L"BUTTON", L"&Open && \x4e2d", BS_DEFPUSHBUTTON, 10);
    check = CHILD(L"BUTTON", L"check", BS_AUTOCHECKBOX, 50);
    radio = CHILD(L"BUTTON", L"radio", BS_RADIOBUTTON, 90);
    progress = CHILD(PROGRESS_CLASSW, L"", 0, 130);
    slider = CHILD(TRACKBAR_CLASSW, L"", TBS_NOTICKS, 170);
    CHECK(button && check && radio && progress && slider);
    ShowWindow(root, SW_SHOWNOACTIVATE);
    CHECK(RedrawWindow(root, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN));
    pump();
    SendMessageW(check, BM_SETCHECK, BST_CHECKED, 0);
    SendMessageW(progress, PBM_SETPOS, 41, 0);
    SendMessageW(slider, TBM_SETPOS, TRUE, 67);
    SetWindowTextW(button, L"Changed");
    CHECK(RedrawWindow(root, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW | RDW_ALLCHILDREN));
    pump();
    CHECK(ITaskbarList3_SetProgressValue(list, root, 1, 4) == S_OK);
    CHECK(ITaskbarList3_SetOverlayIcon(list, button, image, L"child") == S_OK);
    CHECK(ITaskbarList3_SetOverlayIcon(list, root, image, L"root") == S_OK);
    CHECK(ITaskbarList3_SetOverlayIcon(list, root, NULL, NULL) == S_OK);
    CHECK(ITaskbarList3_SetProgressState(list, root, TBPF_NOPROGRESS) == S_OK);
    CHECK(MoveWindow(button, 35, 12, 185, 26, FALSE));
    ShowWindow(check, SW_HIDE);
    pump();
    CHECK(DestroyWindow(root));
    ITaskbarList3_Release(list);
    CoUninitialize();
    puts("native-shell guest PASS");
    return 0;
}
