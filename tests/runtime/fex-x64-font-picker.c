/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Interactive AMD64 probe, no forced answers. Expect exactly two WSD
 * 'native font panel shown' events (owned=0,1); the hook stays in Wine.
 * --ansi swaps the accepting and cancelling APIs; --change expects 18 pt.
 * x86_64-w64-mingw32-clang -municode fex-x64-font-picker.c -o FineWineFontPicker.exe -lcomdlg32 -luser32 -lgdi32
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <commdlg.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "font: failed line %d\n", __LINE__); return 1; } } while (0)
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
    LOGFONTW lf = {0}, saved_w;
    LOGFONTA lfa = {0}, saved_a;
    CHOOSEFONTW wide = {0};
    CHOOSEFONTA ansi = {0};
    WNDCLASSW wc = {0};
    BOOL accept_a = FALSE, result;
    int expected = 120, dpi, points;
    DWORD error;
    WORD type;
    HWND owner;
    HDC dc;

    setvbuf(stdout, NULL, _IONBF, 0);
    for (int i = 1; i < argc; ++i) {
        if (!wcscmp(argv[i], L"--ansi")) accept_a = TRUE;
        else if (!wcscmp(argv[i], L"--change")) expected = 180;
        else CHECK(FALSE);
    }
    dc = GetDC(NULL);
    CHECK(dc);
    dpi = GetDeviceCaps(dc, LOGPIXELSY);
    ReleaseDC(NULL, dc);
    CHECK(dpi > 0);
    wide.lStructSize = sizeof(wide);
    ansi.lStructSize = sizeof(ansi);
    wide.lpLogFont = &lf;
    ansi.lpLogFont = &lfa;
    wide.Flags = ansi.Flags = CF_SCREENFONTS | CF_INITTOLOGFONTSTRUCT | CF_LIMITSIZE;
    wide.nSizeMin = ansi.nSizeMin = 8;
    wide.nSizeMax = ansi.nSizeMax = 24;
    wide.iPointSize = ansi.iPointSize = 120;
    lf.lfWeight = lfa.lfWeight = FW_NORMAL;
    printf("ChooseFont%c: confirm a %d pt font.\n", accept_a ? 'A' : 'W', expected / 10);
    if (accept_a) {
        CHECK(ChooseFontA(&ansi) && lfa.lfFaceName[0] && memchr(lfa.lfFaceName, 0, LF_FACESIZE));
        CHECK(lfa.lfHeight == -MulDiv(expected, dpi, 720));
        points = ansi.iPointSize;
        type = ansi.nFontType;
    } else {
        CHECK(ChooseFontW(&wide) && lf.lfFaceName[0] && wmemchr(lf.lfFaceName, 0, LF_FACESIZE));
        CHECK(lf.lfHeight == -MulDiv(expected, dpi, 720));
        points = wide.iPointSize;
        type = wide.nFontType;
    }
    CHECK(points == expected && (type & SCREEN_FONTTYPE) && !CommDlgExtendedError());
    printf("ownerless=1 tenths=%d dpi=%d type=%#x\n", points, dpi, type);

    wc.lpfnWndProc = owner_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"FineWineFontOwner";
    CHECK(RegisterClassW(&wc));
    owner = CreateWindowW(wc.lpszClassName, wc.lpszClassName, WS_OVERLAPPEDWINDOW,
                          CW_USEDEFAULT, CW_USEDEFAULT, 640, 360, NULL, NULL, wc.hInstance, NULL);
    CHECK(owner);
    ShowWindow(owner, SW_SHOWNORMAL);
    UpdateWindow(owner);
    wide.hwndOwner = ansi.hwndOwner = owner;
    wide.nFontType = ansi.nFontType = 0x1234;
    wide.iPointSize = ansi.iPointSize = 150;
    saved_a = lfa;
    saved_w = lf;
    printf("ChooseFont%c: change the selection, then cancel or close the sheet.\n", accept_a ? 'W' : 'A');
    CHECK(PostMessageW(owner, WM_APP + 1, 0, 0));
    result = accept_a ? ChooseFontW(&wide) : ChooseFontA(&ansi);
    error = CommDlgExtendedError();
    printf("owned=%d enabled=%d pumped=%d error=%lu\n", result, IsWindowEnabled(owner), pumped, error);
    CHECK(!result && !error && IsWindowEnabled(owner) && pumped);
    CHECK(!memcmp(&lf, &saved_w, sizeof(lf)) && !memcmp(&lfa, &saved_a, sizeof(lfa)));
    CHECK(wide.nFontType == 0x1234 && ansi.nFontType == 0x1234 && wide.iPointSize == 150 && ansi.iPointSize == 150);

    wide.Flags = CF_SCREENFONTS | CF_ENABLEHOOK;
    wide.lpfnHook = cancel_hook;
    CHECK(!ChooseFontW(&wide) && hooked && IsWindowEnabled(owner));
    CHECK(DestroyWindow(owner));
    puts("fex-x64-font-picker: PASS");
    return 0;
}
