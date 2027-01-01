/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Interactive AMD64 acceptance probe. No answer overrides. Independently
 * check for exactly two WSD 'native color panel shown' events (owned=0,1).
 * x86_64-w64-mingw32-clang -municode fex-x64-color.c -o FineWineColor.exe -lcomdlg32 -luser32
 * Optional --change: start at red; manually set sRGB #336699 before OK.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commdlg.h>
#include <stdio.h>
#include <wchar.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "color: failed line %d\n", __LINE__); return 1; } } while (0)
static BOOL pumped, hooked;

static LRESULT CALLBACK owner_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam)
{
    if (msg == WM_APP + 1) {
        pumped = !IsWindowEnabled(hwnd);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

static UINT_PTR CALLBACK cancel_hook(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam)
{
    (void)wparam;
    (void)lparam;
    if (msg == WM_INITDIALOG) hooked = PostMessageW(hwnd, WM_COMMAND, IDCANCEL, 0);
    return 0;
}

int wmain(int argc, WCHAR **argv)
{
    const COLORREF sample = RGB(0x33, 0x66, 0x99), original = RGB(0x11, 0x22, 0x33);
    COLORREF palette[16] = {0};
    CHOOSECOLORW wide = {0};
    CHOOSECOLORA ansi = {0};
    WNDCLASSW wc = {0};
    HWND owner;
    BOOL result;
    DWORD error;
    setvbuf(stdout, NULL, _IONBF, 0);
    CHECK(argc == 1 || (argc == 2 && !wcscmp(argv[1], L"--change")));
    wide.lStructSize = sizeof(wide);
    wide.lpCustColors = palette;
    wide.rgbResult = argc == 2 ? RGB(255, 0, 0) : sample;
    wide.Flags = CC_RGBINIT | CC_FULLOPEN;
    puts(argc == 2 ? "Set sRGB #336699, then choose OK." : "Keep sRGB #336699 and choose OK.");
    CHECK(ChooseColorW(&wide) && wide.rgbResult == sample);
    puts("ownerless=1 rgb=OK");
    wc.lpfnWndProc = owner_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"FineWineColorOwner";
    CHECK(RegisterClassW(&wc));
    owner = CreateWindowW(wc.lpszClassName, L"FineWine: Cancel this color selection", WS_OVERLAPPEDWINDOW,
                          CW_USEDEFAULT, CW_USEDEFAULT, 640, 360, NULL, NULL, wc.hInstance, NULL);
    CHECK(owner);
    ShowWindow(owner, SW_SHOWNORMAL);
    UpdateWindow(owner);
    ansi.lStructSize = sizeof(ansi);
    ansi.hwndOwner = owner;
    ansi.lpCustColors = palette;
    ansi.rgbResult = original;
    ansi.Flags = CC_RGBINIT;
    puts("Change a color, then Cancel or close the sheet.");
    CHECK(PostMessageW(owner, WM_APP + 1, 0, 0));
    result = ChooseColorA(&ansi);
    error = CommDlgExtendedError();
    printf("owned=%d enabled=%d pumped=%d error=%lu\n", result, IsWindowEnabled(owner), pumped, error);
    CHECK(!result && !error && ansi.rgbResult == original && IsWindowEnabled(owner) && pumped);
    wide.hwndOwner = owner;
    wide.Flags = CC_ENABLEHOOK | CC_RGBINIT;
    wide.lpfnHook = cancel_hook;
    CHECK(!ChooseColorW(&wide) && hooked && IsWindowEnabled(owner));
    CHECK(DestroyWindow(owner));
    for (unsigned i = 0; i < 16; ++i) CHECK(!palette[i]);
    puts("fex-x64-color: PASS");
    return 0;
}
