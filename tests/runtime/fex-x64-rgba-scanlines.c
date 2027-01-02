/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* x86_64-w64-mingw32-gcc -O2 fex-x64-rgba-scanlines.c -lgdi32 -o scanlines.exe */
#include <windows.h>
#include <stdio.h>
#include <string.h>

enum { width = 21, height = 7, src_width = width + 4, src_height = height + 2 };

static int check_pixels(HDC dc, DWORD *dst, int bottom_up, int alternate)
{
    struct { BITMAPINFOHEADER header; DWORD masks[3]; } src = {0};
    DWORD storage[src_width * src_height + 1];
    BYTE *bits = (BYTE *)storage + 1; /* Deliberately unaligned. */
    int x, y, lines;

    src.header.biSize = sizeof(src.header);
    src.header.biWidth = src_width;
    src.header.biHeight = bottom_up ? src_height : -src_height;
    src.header.biPlanes = 1;
    src.header.biBitCount = 32;
    src.header.biCompression = BI_BITFIELDS;
    src.masks[0] = 0x000000ff;
    src.masks[1] = alternate ? 0x00ff0000 : 0x0000ff00;
    src.masks[2] = alternate ? 0x0000ff00 : 0x00ff0000;

    for (y = 0; y < src_height; y++)
    {
        int row = bottom_up ? src_height - 1 - y : y;
        for (x = 0; x < src_width; x++)
        {
            BYTE *p = bits + (row * src_width + x) * 4;
            p[0] = 7 * x;
            p[alternate ? 2 : 1] = 23 * y;
            p[alternate ? 1 : 2] = 255 - x - y;
            p[3] = 0xa5;
        }
    }

    memset(dst, 0xcc, width * height * sizeof(*dst));
    lines = StretchDIBits(dc, 0, 0, width, height, 2, 1, width, height, bits,
                          (const BITMAPINFO *)&src, DIB_RGB_COLORS, SRCCOPY);
    GdiFlush();
    if (!lines || lines == (int)GDI_ERROR)
    {
        fprintf(stderr, "StretchDIBits failed: bottom_up=%d alternate=%d\n", bottom_up, alternate);
        return 1;
    }

    for (y = 0; y < height; y++)
        for (x = 0; x < width; x++)
        {
            int sx = x + 2, sy = y + 1;
            DWORD expected = 0xcccccccc, actual = dst[y * width + x];
            if (x && x < width - 1 && y && y < height - 1)
                expected = (7 * sx << 16) | (23 * sy << 8) | (255 - sx - sy);
            if (actual != expected)
            {
                fprintf(stderr, "bottom_up=%d alternate=%d (%d,%d): got %08lx expected %08lx\n",
                        bottom_up, alternate, x, y, (unsigned long)actual, (unsigned long)expected);
                return 1;
            }
        }
    return 0;
}

int main(void)
{
    BITMAPINFO info = {.bmiHeader = {.biSize = sizeof(BITMAPINFOHEADER), .biWidth = width,
                       .biHeight = -height, .biPlanes = 1, .biBitCount = 32, .biCompression = BI_RGB}};
    HDC dc = CreateCompatibleDC(NULL);
    HBITMAP bitmap;
    HGDIOBJ old;
    void *bits;
    int bottom_up, alternate, failed = 1;

    if (!dc) return 1;
    bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (bitmap)
    {
        old = SelectObject(dc, bitmap);
        if (old && IntersectClipRect(dc, 1, 1, width - 1, height - 1) == SIMPLEREGION)
        {
            failed = 0;
            for (bottom_up = 0; bottom_up <= 1; bottom_up++)
                for (alternate = 0; alternate <= 1; alternate++)
                    failed |= check_pixels(dc, bits, bottom_up, alternate);
        }
        if (old) SelectObject(dc, old);
        DeleteObject(bitmap);
    }
    DeleteDC(dc);
    if (!failed) puts("swizzle: clipped colors and border matched in both layouts and orientations");
    return failed;
}
