/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Check Wine's 2x HALFTONE sampler, not a Windows filtering guarantee.
 * Build with x86_64-w64-mingw32-gcc -O2 fex-x64-halftone.c -lgdi32 -o halftone.exe
 * Run in a test prefix without arguments to check pixels, or with --bench for timing. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define REQUIRE(expr) do { if (!(expr)) { \
    fprintf(stderr, "halftone:%d: %s failed, error=%lu\n", __LINE__, #expr, GetLastError()); \
    ExitProcess(2); } } while (0)

enum { SRC_X = 1, SRC_Y = 2, DST_X = 3, DST_Y = 1 };
static const DWORD guard = 0xa5a5a5a5;

struct dib {
    HDC dc;
    HBITMAP bitmap;
    HGDIOBJ old;
    DWORD *bits;
    int width, height;
    BOOL top_down;
};

static struct dib make_dib(int width, int height, BOOL top_down)
{
    struct dib dib = {.width = width, .height = height, .top_down = top_down};
    BITMAPINFO info = {0};
    void *bits;

    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = top_down ? -height : height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    dib.dc = CreateCompatibleDC(NULL);
    REQUIRE(dib.dc);
    dib.bitmap = CreateDIBSection(dib.dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    REQUIRE(dib.bitmap);
    dib.bits = bits;
    dib.old = SelectObject(dib.dc, dib.bitmap);
    REQUIRE(dib.old);
    return dib;
}

static void destroy_dib(const struct dib *dib)
{
    REQUIRE(SelectObject(dib->dc, dib->old));
    REQUIRE(DeleteObject(dib->bitmap));
    REQUIRE(DeleteDC(dib->dc));
}

static DWORD *row(const struct dib *dib, int y)
{
    return dib->bits + (dib->top_down ? y : dib->height - 1 - y) * dib->width;
}

static DWORD midpoint(DWORD a, DWORD b, int shift)
{
    return ((BYTE)(a >> shift) + (BYTE)(b >> shift) + 1) / 2;
}

/* Even coordinates sample one texel twice. Clamp odd ones at the crop edge. */
static DWORD sample(const struct dib *src, int width, int height, int x, int y)
{
    int left = SRC_X + x / 2, right = SRC_X + min((x + 1) / 2, width - 1);
    const DWORD *top = row(src, SRC_Y + y / 2);
    const DWORD *bottom = row(src, SRC_Y + min((y + 1) / 2, height - 1));
    DWORD pixel = 0;

    for (int shift = 0; shift < 24; shift += 8)
    {
        DWORD a = midpoint(top[left], top[right], shift);
        DWORD b = midpoint(bottom[left], bottom[right], shift);
        pixel |= ((a + b + 1) / 2) << shift;
    }
    return pixel;
}

static void blit(const struct dib *src, const struct dib *dst, int width, int height)
{
    REQUIRE(StretchBlt(dst->dc, DST_X, DST_Y, 2 * width, 2 * height,
                       src->dc, SRC_X, SRC_Y, width, height, SRCCOPY));
    REQUIRE(GdiFlush());
}

static void run_case(int width, int height, BOOL src_top, BOOL dst_top, BOOL bench)
{
    struct dib src = make_dib(SRC_X + width + 2, SRC_Y + height + 1, src_top);
    struct dib dst = make_dib(DST_X + 2 * width + 2, DST_Y + 2 * height + 2, dst_top);
    DWORD seed = 1, checksum = 2166136261u;
    double ms = 0;
    int count = 0;

    REQUIRE(SetStretchBltMode(dst.dc, HALFTONE));
    REQUIRE(SetBrushOrgEx(dst.dc, 0, 0, NULL));
    for (int y = 0; y < src.height; ++y)
    {
        DWORD *p = row(&src, y);
        for (int x = 0; x < src.width; ++x)
        {
            seed = seed * 1664525u + 1013904223u;
            p[x] = seed | 0x80000000u;
        }
    }

    /* Flush the warmup, then poison its output before starting the clock. */
    if (bench) blit(&src, &dst, width, height);
    for (int i = 0; i < dst.width * dst.height; ++i) dst.bits[i] = guard;
    if (bench)
    {
        LARGE_INTEGER freq, start, end;
        REQUIRE(QueryPerformanceFrequency(&freq));
        REQUIRE(QueryPerformanceCounter(&start));
        do
        {
            blit(&src, &dst, width, height);
            ++count;
            REQUIRE(QueryPerformanceCounter(&end));
        } while (count < 32 && end.QuadPart - start.QuadPart < freq.QuadPart / 8);
        ms = 1000.0 * (end.QuadPart - start.QuadPart) / freq.QuadPart;
    }
    else blit(&src, &dst, width, height);

    for (int y = 0; y < dst.height; ++y)
    {
        const DWORD *p = row(&dst, y);
        for (int x = 0; x < dst.width; ++x)
        {
            DWORD expected = guard;
            if (x >= DST_X && x < DST_X + 2 * width && y >= DST_Y && y < DST_Y + 2 * height)
            {
                expected = sample(&src, width, height, x - DST_X, y - DST_Y);
                checksum = (checksum ^ p[x]) * 16777619u;
            }
            if (p[x] != expected)
            {
                fprintf(stderr, "halftone: %dx%d src=%s dst=%s at (%d,%d): expected %08lx got %08lx\n",
                        width, height, src_top ? "top-down" : "bottom-up",
                        dst_top ? "top-down" : "bottom-up", x, y, expected, p[x]);
                ExitProcess(1);
            }
        }
    }
    if (bench)
        printf("halftone: src=%dx%d blits=%d ms=%.3f MPix/s=%.2f checksum=%08lx\n",
               width, height, count, ms, 4.0 * width * height * count / (1000 * ms), checksum);
    destroy_dib(&dst);
    destroy_dib(&src);
}

int main(int argc, char **argv)
{
    static const int widths[] = {1, 3, 4, 5, 8, 9, 17}, heights[] = {1, 2, 5};
    unsigned int cases = 0, pixels = 0;

    if (argc == 2 && !strcmp(argv[1], "--bench"))
    {
        run_case(640, 400, TRUE, TRUE, TRUE);
        return 0;
    }
    if (argc != 1)
    {
        fprintf(stderr, "usage: halftone [--bench]\n");
        return 2;
    }
    for (size_t i = 0; i < ARRAYSIZE(widths); ++i)
        for (size_t j = 0; j < ARRAYSIZE(heights); ++j)
            for (int src = 0; src < 2; ++src)
                for (int dst = 0; dst < 2; ++dst)
                {
                    run_case(widths[i], heights[j], src, dst, FALSE);
                    pixels += 4 * widths[i] * heights[j];
                    ++cases;
                }
    printf("halftone: cases=%u pixels=%u\n", cases, pixels);
    return 0;
}
