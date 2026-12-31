/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Read back the entire displayed image, not just the rectangle we painted.
 * A stale patch on the other buffer can first appear on a later frame. */
#include "config.h"
#include "macdrv.h"
#include <assert.h>
#include <stdio.h>
#include "pixels.inc"

enum { width = 88, height = 41, mask_stride = (width + 31) / 32 * 4 };
static DWORD bits[height][width];
static BYTE mask[height][mask_stride];
static struct macdrv_window_surface surface;
static BITMAPINFO color_info, mask_info;
static unsigned frame;

static void paint(RECT r, DWORD color, BOOL alpha, BOOL shaped, BOOL changed)
{
    IOSurfaceRef image = surface.back_buffer;
    unsigned char *base;
    size_t stride;

    ++frame;
    for (int y = r.top; y < r.bottom; ++y)
        for (int x = r.left; x < r.right; ++x) bits[y][x] = color;
    surface.header.alpha_mask = alpha ? 0xff000000 : 0;
    surface.header.color_key = shaped ? 0 : CLR_INVALID;
    update_io_surface(&surface, &r, &color_info, bits, changed, &mask_info, shaped ? mask : NULL);
    assert(surface.front_buffer == image);
    assert(!IOSurfaceLock(image, kIOSurfaceLockReadOnly, NULL));
    base = IOSurfaceGetBaseAddress(image);
    stride = IOSurfaceGetBytesPerRow(image);
    for (int y = 0; y < height; ++y)
    {
        DWORD *row = (DWORD *)(base + y * stride);
        for (int x = 0; x < width; ++x)
        {
            DWORD expected = bits[y][x];
            if (!alpha) expected |= 0xff000000;
            if (shaped && !(mask[y][x / 8] & (0x80 >> (x % 8)))) expected = 0;
            if (row[x] != expected)
            {
                fprintf(stderr, "frame %u (%d,%d): %08x, expected %08x\n", frame, x, y, row[x], expected);
                exit(1);
            }
        }
    }
    assert(!IOSurfaceUnlock(image, kIOSurfaceLockReadOnly, NULL));
}

int main(void)
{
    const RECT all = {0, 0, width, height};
    const RECT first = {0, 0, 8, 1}, last = {width - 8, height - 1, width, height};
    const RECT inner = {8, 12, 24, 17}, overlap = {16, 15, 40, 29};
    color_info.bmiHeader.biHeight = -height;
    color_info.bmiHeader.biSizeImage = sizeof(bits);
    mask_info.bmiHeader.biHeight = height;
    mask_info.bmiHeader.biSizeImage = sizeof(mask);
    memset(mask, 0xa5, sizeof(mask));
    surface.front_buffer = create_io_surface(width, height);
    surface.back_buffer = create_io_surface(width, height);
    assert(surface.front_buffer && surface.back_buffer);
    assert(!vImageBuffer_Init(&surface.shape_mask, height, width, 32, kvImageNoFlags));

    paint(first, 0x00990011, FALSE, FALSE, FALSE);
    paint(last, 0x00112233, FALSE, FALSE, FALSE);
    paint(inner, 0x00ee3311, FALSE, FALSE, FALSE);
    paint(overlap, 0x0000cc77, FALSE, FALSE, FALSE);
    paint(last, 0x00ffffff, FALSE, FALSE, FALSE);
    paint(first, 0x00ff3311, FALSE, FALSE, FALSE);
    paint(all, 0x80040810, TRUE, TRUE, TRUE);
    paint(inner, 0x80402010, TRUE, TRUE, FALSE);
    paint(last, 0x00007700, FALSE, TRUE, FALSE);
    paint(overlap, 0x00335577, FALSE, FALSE, TRUE);
    paint(first, 0x00ccdd33, FALSE, FALSE, FALSE);
    paint(inner, 0x0077ccff, FALSE, FALSE, FALSE);
    paint(overlap, 0x00444455, FALSE, FALSE, FALSE);
    paint(all, 0x004466aa, FALSE, FALSE, FALSE);
    paint(last, 0x00eeff00, FALSE, FALSE, FALSE);
    paint(first, 0x001122ff, FALSE, FALSE, FALSE);
    paint(all, 0x80102030, TRUE, FALSE, FALSE);
    paint(first, 0x80010203, TRUE, FALSE, FALSE);
    paint(last, 0x00442211, FALSE, FALSE, FALSE);
    paint(inner, 0x00cc55bb, FALSE, FALSE, FALSE);
    paint(first, 0x00ff3300, FALSE, FALSE, FALSE);

    free(surface.shape_mask.data);
    CFRelease(surface.front_buffer);
    CFRelease(surface.back_buffer);
    printf("winemac: %u alternating IOSurface frames matched\n", frame);
    return 0;
}
