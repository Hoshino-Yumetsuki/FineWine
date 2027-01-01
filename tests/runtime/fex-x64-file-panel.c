/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run in a disposable prefix. Choose the only .txt, accept a new name,
 * then cancel a folder selection. The harness also checks WSD presentation. */
#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <commdlg.h>
#include <shlobj.h>
#include <stdio.h>

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "file-panel: failed at %d (%lu)\n", __LINE__, GetLastError()); return 1; } } while (0)
int wmain(void)
{
    static const WCHAR folder[] = L"C:\\FineWinePanelTest";
    static const WCHAR path[] = L"C:\\FineWinePanelTest\\Sample.txt";
    WCHAR name[MAX_PATH] = {0};
    OPENFILENAMEW ofn = {0};
    IFileOpenDialog *pick = NULL;
    HANDLE file;
    HWND owner;
    HRESULT hr;
    setvbuf(stdout, NULL, _IONBF, 0);
    CHECK(SUCCEEDED(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED)));
    CHECK(CreateDirectoryW(folder, NULL));
    file = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    CHECK(file != INVALID_HANDLE_VALUE);
    CloseHandle(file);
    ofn.lStructSize = sizeof(ofn);
    ofn.lpstrFile = name;
    ofn.nMaxFile = MAX_PATH;
    ofn.lpstrInitialDir = folder;
    ofn.lpstrFilter = L"Text (*.txt)\0*.txt\0All files\0*.*\0";
    ofn.lpstrTitle = L"Open Sample.txt";
    ofn.nFilterIndex = 1;
    ofn.Flags = OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR | OFN_HIDEREADONLY;
    CHECK(GetOpenFileNameW(&ofn) && !_wcsicmp(name, path) && ofn.nFilterIndex == 1);
    puts("file-panel: open ok");
    owner = CreateWindowW(L"STATIC", L"FineWine file owner", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                          CW_USEDEFAULT, CW_USEDEFAULT, 860, 480, NULL, NULL, GetModuleHandleW(NULL), NULL);
    CHECK(owner);
    UpdateWindow(owner);
    wcscpy(name, L"NewFile");
    ofn.hwndOwner = owner;
    ofn.lpstrDefExt = L"txt";
    ofn.lpstrTitle = L"Select NewFile.txt";
    ofn.Flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_HIDEREADONLY;
    CHECK(GetSaveFileNameW(&ofn) && !_wcsicmp(name, L"C:\\FineWinePanelTest\\NewFile.txt"));
    CHECK(IsWindowEnabled(owner) && GetFileAttributesW(name) == INVALID_FILE_ATTRIBUTES);
    puts("file-panel: save name ok");
    CHECK(SUCCEEDED(CoCreateInstance(&CLSID_FileOpenDialog, NULL, CLSCTX_INPROC_SERVER,
                                     &IID_IFileOpenDialog, (void **)&pick)));
    CHECK(SUCCEEDED(IFileOpenDialog_SetOptions(pick, FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM)));
    CHECK(SUCCEEDED(IFileOpenDialog_SetTitle(pick, L"Cancel this folder selection")));
    hr = IFileOpenDialog_Show(pick, owner);
    IFileOpenDialog_Release(pick);
    CHECK(hr == HRESULT_FROM_WIN32(ERROR_CANCELLED) && IsWindowEnabled(owner));
    DestroyWindow(owner);
    CoUninitialize();
    puts("fex-x64-file-panel: PASS");
    return 0;
}
