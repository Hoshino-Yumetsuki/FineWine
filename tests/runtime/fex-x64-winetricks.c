/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Read through the Windows consumers, not RegQueryValue. No desktop window. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

typedef BOOLEAN (WINAPI *dark_mode_fn)(void);

/* Compare a GDI ClearType glyph rendered into a memory bitmap, independently
 * of SPI_GETFONTSMOOTHINGCONTRAST. No measurements of the host display. */
static unsigned ink(void)
{
    enum { width = 180, height = 48 };
    BITMAPINFO info = {0};
    HDC dc = CreateCompatibleDC(NULL);
    HBITMAP bitmap;
    HFONT font;
    DWORD *pixels;
    unsigned sum = 0;

    if (!dc) return 0;
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&pixels, NULL, 0);
    font = CreateFontW(-31, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                       OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, DEFAULT_PITCH, L"Arial");
    if (font && bitmap && SelectObject(dc, bitmap) && SelectObject(dc, font) &&
        PatBlt(dc, 0, 0, width, height, WHITENESS) && TextOutW(dc, 5, 5, L"Agx 123", 7) && GdiFlush())
    {
        for (unsigned i = 0; i < width * height; ++i)
            sum += 765 - GetRValue(pixels[i]) - GetGValue(pixels[i]) - GetBValue(pixels[i]);
    }
    DeleteDC(dc);
    DeleteObject(font);
    DeleteObject(bitmap);
    return sum;
}

int main(void)
{
    HMODULE theme = LoadLibraryW(L"uxtheme.dll");
    dark_mode_fn apps, system_mode;
    UINT gamma = 0;

    if (!theme) return 1;
    apps = (dark_mode_fn)(void *)GetProcAddress(theme, MAKEINTRESOURCEA(132));
    system_mode = (dark_mode_fn)(void *)GetProcAddress(theme, MAKEINTRESOURCEA(138));
    if (!apps || !system_mode || !SystemParametersInfoW(SPI_GETFONTSMOOTHINGCONTRAST, 0, &gamma, 0)) return 1;
    printf("Winetricks: apps-dark=%u system-dark=%u font-gamma=%u\n", apps(), system_mode(), gamma);
    printf("ClearType ink: %u\n", ink());
    FreeLibrary(theme);
    return 0;
}
