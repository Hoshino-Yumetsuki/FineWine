/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 interactive acceptance test. Exit success only for two actual button
 * decisions. WSD diagnostics must separately confirm both native presentations.
 * x86_64-w64-mingw32-gcc -municode fex-x64-alert.c -o FineWineAlerts.exe -luser32
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

int wmain(void)
{
    const WCHAR *title = L"FineWine \x00b7 Win32";
    HWND owner;
    int result;
    setvbuf(stdout, NULL, _IONBF, 0);
    result = MessageBoxW(NULL, L"Choose No.  123 \x4e2d\x6587", title, MB_YESNOCANCEL | MB_DEFBUTTON2 | MB_ICONQUESTION);
    printf("ownerless=%d\n", result);
    if (result != IDNO) return 1;
    owner = CreateWindowW(L"STATIC", L"FineWine owner", WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
                          640, 360, NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (!owner) return 2;
    ShowWindow(owner, SW_SHOWNORMAL);
    UpdateWindow(owner);
    result = MessageBoxW(owner, L"Choose Cancel.", title, MB_RETRYCANCEL | MB_ICONWARNING);
    printf("owned=%d enabled=%d\n", result, IsWindowEnabled(owner));
    if (!IsWindowEnabled(owner) || !DestroyWindow(owner)) return 3;
    if (result != IDCANCEL) return 4;
    puts("fex-x64-alert: PASS");
    return 0;
}
