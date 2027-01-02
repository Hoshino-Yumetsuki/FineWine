/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Host test of the Wine guest's shared-memory writer. Check the entire frame,
 * including untouched pixels that have to survive out-of-order reuse. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "windef.h"
#include "minwinbase.h"
#include "wingdi.h"
#include "winuser.h"
#include "wsd_protocol.h"
#include "finewine-surface.h"

/* Measure actual writer traffic without a timing threshold. */
static size_t copied;

static void *count_copy(void *dst, const void *src, size_t size)
{
    copied += size;
    return memcpy(dst, src, size);
}

#undef memcpy
#define memcpy count_copy
#include "pixels.inc"
#undef memcpy

enum { width = 128, height = 49, stride = 128 };
static UINT32 dib[2][height][width], pixels[NB_BUFFERS][height][stride];
static BYTE mask[height][width / 8];
static struct obelisk_buffer buffers[NB_BUFFERS];
static struct obelisk_damage history[2];
static BITMAPINFO color, shape;
static unsigned int frame;

static void paint(unsigned int source, unsigned int slot, RECT crop, RECT dirty, UINT style, BOOL shaped)
{
    struct obelisk_buffer *buf = &buffers[slot];
    UINT32 (*bits)[width] = dib[source];
    ++frame;
    for (int y = dirty.top; y < dirty.bottom; ++y)
        for (int x = dirty.left; x < dirty.right; ++x)
            bits[y][x] = 0x80502104 + frame * 0x00010101 + x + 17 * y;
    buf->width = crop.right - crop.left;
    buf->height = crop.bottom - crop.top;
    buf->stride = sizeof(pixels[slot][0]);
    buf->bits = pixels[slot];
    update_gdi_buffer(&history[source], buf, slot, frame, style, &crop, &dirty, &color,
                      &bits[0][0], shaped, &shape, shaped ? &mask[0][0] : NULL);

    for (int y = crop.top; y < crop.bottom; ++y)
    {
        for (int x = crop.left; x < crop.right; ++x)
        {
            UINT32 actual = pixels[slot][y - crop.top][x - crop.left];
            UINT32 expected = bits[y][x];
            if (style & (FW_WSD_COLOR_KEY | FW_WSD_SRC_ALPHA))
            {
                if (shaped && !(mask[y][x / 8] & (0x80 >> (x % 8)))) expected = 0;
                else if (!(style & FW_WSD_SRC_ALPHA)) expected |= 0xff000000;
                else
                {
                    /* A channel in premultiplied BGRA cannot exceed alpha. */
                    BYTE *bgra = (BYTE *)&expected;
                    for (int c = 0; c < 3; ++c)
                        if (bgra[c] > bgra[3]) bgra[c] = bgra[3];
                }
            }
            if (actual != expected)
            {
                fprintf(stderr, "frame %u slot %u (%d,%d): got %08x expected %08x\n",
                        frame, slot, x, y, actual, expected);
                exit(1);
            }
        }
        if (buf->width < stride && pixels[slot][y - crop.top][buf->width] != 0xcccccccc)
        {
            fprintf(stderr, "frame %u: overwrote stride padding\n", frame);
            exit(1);
        }
    }
}

int main(void)
{
    const RECT all = {0, 0, width, height}, crop = {7, 3, 103, 44}, moved = {20, 5, 116, 46};
    const RECT left = {0, 0, 16, 9}, right = {88, 39, width, height};
    const RECT center = {32, 15, 64, 23}, overlap = {48, 19, 72, 40}, outside = {104, 0, 128, 2};
    color.bmiHeader.biWidth = width;
    color.bmiHeader.biHeight = -height;
    shape.bmiHeader.biSizeImage = sizeof(mask);
    memset(mask, 0xa5, sizeof(mask));
    memset(pixels, 0xcc, sizeof(pixels));
    for (int y = 0; y < height; ++y)
        for (int x = 0; x < width; ++x)
        {
            dib[0][y][x] = 0x80101208 + y * width + x;
            dib[1][y][x] = 0x80200811 + y * width + x;
        }

    paint(0, 0, crop, left, 0, FALSE);
    paint(0, 1, crop, right, 0, FALSE);
    paint(0, 0, crop, center, 0, FALSE);
    paint(0, 1, crop, overlap, 0, FALSE);
    /* Slot 0 remains in flight through four paints, including one outside the crop. */
    paint(0, 1, crop, right, 0, FALSE);
    paint(0, 1, crop, left, 0, FALSE);
    paint(0, 1, crop, outside, 0, FALSE);
    paint(0, 0, crop, outside, 0, FALSE);

    /* Slot 1 missed a column. Returning it with a new row must update
     * both strips without recopying the whole crop around their crossing. */
    paint(0, 0, crop, (RECT){43, 0, 44, height}, 0, FALSE);
    copied = 0;
    paint(0, 1, crop, (RECT){0, 31, width, 32}, 0, FALSE);
    if (copied > 2 * sizeof(UINT32) * (crop.right - crop.left + crop.bottom - crop.top))
    {
        fprintf(stderr, "frame %u: copied %zu bytes for two crossing strips\n", frame, copied);
        return 1;
    }
    paint(0, 0, crop, outside, 0, FALSE);

    paint(0, 1, moved, center, 0, FALSE);
    paint(0, 0, moved, right, 0, FALSE);
    paint(0, 1, crop, overlap, 0, FALSE);
    /* A second surface can use the same HWND and the same two allocations. */
    paint(1, 1, crop, center, 0, FALSE);
    paint(0, 1, crop, left, 0, FALSE);
    buffers[0].serial = 0;
    memset(pixels[0], 0xcc, sizeof(pixels[0]));
    paint(0, 0, crop, right, 0, FALSE);
    paint(0, 1, crop, center, FW_WSD_COLOR_KEY, TRUE);
    paint(0, 0, crop, left, FW_WSD_SRC_ALPHA, TRUE);
    paint(0, 1, crop, right, FW_WSD_SRC_ALPHA, FALSE);
    paint(0, 0, crop, center, 0, FALSE);
    paint(0, 1, crop, overlap, 0, FALSE);
    paint(0, 0, crop, all, 0, FALSE);
    paint(0, 1, all, center, 0, FALSE);
    paint(0, 1, all, all, 0, FALSE);

    /* Cross empty, full and split mask bytes at each possible crop offset.
     * Vary alpha independently of RGB, including transparent non-black input. */
    memset(pixels[0], 0xcc, sizeof(pixels[0]));
    for (int y = 3; y < 11; ++y)
    {
        static const BYTE alpha[] = {0, 1, 63, 127, 128, 129, 254, 255};
        mask[y][0] = 0xa5;
        mask[y][1] = 0;
        mask[y][2] = 0xff;
        mask[y][3] = 0x81;
        for (int x = 0; x < 40; ++x)
            dib[1][y][x] = ((UINT32)alpha[(x + y) % 8] << 24) | 0xff8040 | x;
    }
    for (int x = 0; x < 8; ++x)
    {
        RECT strip = {x, 3, 32 + x, 11};
        paint(1, 0, strip, outside, FW_WSD_SRC_ALPHA, TRUE);
        paint(1, 0, strip, outside, FW_WSD_COLOR_KEY, TRUE);
        paint(1, 0, strip, outside, FW_WSD_SRC_ALPHA, FALSE);
    }
    memset(pixels[0], 0xcc, sizeof(pixels[0]));
    paint(1, 0, (RECT){33, 3, 38, 11}, outside, FW_WSD_SRC_ALPHA, TRUE);
    printf("wineobelisk: %u full-image comparisons passed\n", frame);
    return 0;
}
