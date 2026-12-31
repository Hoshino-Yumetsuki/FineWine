/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen AMD64 GDI+ fallback probe. Link with -lgdiplus.
 * Exit 0: default samples distinguishable; 1: suspect default pixels;
 * 2: API error or no usable family. Other formats are diagnostic controls.
 */
#include <windows.h>
#include <gdiplus.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

#define PREFIX L"Sample 123: "
static const WCHAR sample[]  = PREFIX L"山川河流 春夏秋冬 日月星辰 花草树木";
static const WCHAR control[] = PREFIX L"东西南北 风雨雷电 江湖海洋 天地玄黄";
static const WCHAR *const families[] = {
    L"Arial", L"Segoe UI", L"Microsoft YaHei", L"微软雅黑", L"SimSun", L"宋体", L"Tahoma"
};
enum { LATIN = ARRAYSIZE(PREFIX) - 1, EM = 24, WIDTH = 896, HEIGHT = 64, SHORT_WIDTH = 320 };
_Static_assert(ARRAYSIZE(sample) == ARRAYSIZE(control), "one control per position");

struct canvas {
    GpBitmap *bitmap;
    GpGraphics *graphics;
    GpSolidFill *brush;
};

static void print_name(const WCHAR *name)
{
    char utf8[256];
    fputs(WideCharToMultiByte(CP_UTF8, 0, name, -1, utf8, sizeof(utf8), NULL, NULL) ? utf8 : "?", stdout);
}

#define CHECK(call) do { GpStatus status_ = (call); if (status_ != Ok) { \
    printf(" ERROR %s status=%d\n", #call, status_); goto done; } } while (0)

/* The bitmap is opaque white. Compare RGB only, using the returned signed stride. */
static int draw(struct canvas *c, GpFont *font, GpStringFormat *format, const WCHAR *text,
                int width, DWORD *pixels)
{
    GpRect area = {0, 0, width, HEIGHT};
    RectF layout = {4, 4, width - 8, HEIGHT - 8};
    BitmapData data = {0};
    int ink = 0;
    CHECK(GdipGraphicsClear(c->graphics, 0xffffffff));
    CHECK(GdipDrawString(c->graphics, text, (INT)wcslen(text), font, &layout, format, c->brush));
    CHECK(GdipFlush(c->graphics, FlushIntentionSync));
    CHECK(GdipBitmapLockBits(c->bitmap, &area, ImageLockModeRead, PixelFormat32bppARGB, &data));
    for (int y = 0; y < HEIGHT; ++y)
    {
        const DWORD *row = (const DWORD *)((const BYTE *)data.Scan0 + y * data.Stride);
        for (int x = 0; x < width; ++x)
        {
            DWORD rgb = row[x] & 0x00ffffff;
            pixels[y * width + x] = rgb;
            ink += rgb != 0x00ffffff;
        }
    }
    CHECK(GdipBitmapUnlockBits(c->bitmap, &data));
    return ink;
done:
    return -1;
}

static int compare(struct canvas *c, GpFont *font, GpStringFormat *format)
{
    static DWORD original[WIDTH * HEIGHT], other[WIDTH * HEIGHT];
    static DWORD cells[ARRAYSIZE(sample)][SHORT_WIDTH * HEIGHT], prefix[SHORT_WIDTH * HEIGHT];
    WCHAR changed[ARRAYSIZE(sample)], cell[] = PREFIX L"?";
    UINT count = 0, blank = 0, repeated = 0, unchanged = 0, diff = 0;
    int latin = draw(c, font, format, PREFIX, SHORT_WIDTH, prefix);
    if (latin < 0) return -1;
    int han = draw(c, font, format, sample + LATIN, WIDTH, other);
    if (han < 0) return -1;
    int mixed = draw(c, font, format, sample, WIDTH, original);
    if (mixed < 0) return -1;
    int alt = draw(c, font, format, control, WIDTH, other);
    if (alt < 0) return -1;
    for (UINT i = 0; i < ARRAYSIZE(original); ++i) diff += original[i] != other[i];
    printf(" ink(latin/han/mixed/control)=%d/%d/%d/%d mixed-diff=%u", latin, han, mixed, alt, diff);
    memcpy(changed, sample, sizeof(changed));
    for (UINT i = LATIN; sample[i]; ++i)
    {
        if (sample[i] == L' ') continue;
        ++count;
        /* Change just one character in the full run, keeping all other context. */
        changed[i] = control[i];
        if (draw(c, font, format, changed, WIDTH, other) < 0) return -1;
        changed[i] = sample[i];
        if (!memcmp(original, other, sizeof(original)))
        {
            printf(" U+%04X->U+%04X:unchanged", sample[i], control[i]);
            ++unchanged;
        }

        /* At a fixed origin, a blank matches the prefix; identical nonblank
         * masks for different Han characters suggest, but don't prove, tofu. */
        cell[LATIN] = sample[i];
        if (draw(c, font, format, cell, SHORT_WIDTH, cells[i]) < 0) return -1;
        if (!memcmp(prefix, cells[i], sizeof(prefix)))
        {
            printf(" U+%04X:blank", sample[i]);
            ++blank;
            continue;
        }
        for (UINT j = LATIN; j < i; ++j)
        {
            if (sample[j] == L' ' || sample[j] == sample[i]) continue;
            if (memcmp(cells[i], cells[j], sizeof(prefix))) continue;
            printf(" U+%04X=U+%04X:repeated", sample[i], sample[j]);
            ++repeated;
            break;
        }
    }
    printf(" han=%u distinct-nonblank=%u blank=%u repeated=%u unchanged=%u", count,
           count - blank - repeated, blank, repeated, unchanged);
    if (!mixed) puts(" blank-line");
    else if (!han || blank == count) puts(" blank-han");
    else if (!latin || !alt || !diff || blank || repeated || unchanged) puts(" suspect");
    else { puts(" distinct"); return 0; }
    return 1;
}

static int probe_family(struct canvas *c, const WCHAR *name, GpStringFormat *no_fallback,
                        GpStringFormat *typographic)
{
    GpFontFamily *family = NULL, *selected = NULL;
    GpFont *font = NULL;
    WCHAR actual[LF_FACESIZE];
    LOGFONTW lf;
    int result = 2;
    printf("GDI+ requested="); print_name(name);
    GpStatus status = GdipCreateFontFamilyFromName(name, NULL, &family);
    if (status == FontFamilyNotFound) { puts(" unavailable"); return -1; }
    if (status != Ok) { printf(" ERROR family status=%d\n", status); return 2; }
    CHECK(GdipCreateFont(family, EM, FontStyleRegular, UnitPixel, &font));
    CHECK(GdipGetFamily(font, &selected));
    CHECK(GdipGetFamilyName(selected, actual, LANG_NEUTRAL));
    CHECK(GdipGetLogFontW(font, c->graphics, &lf));
    /* DrawString exposes the primary font, not the fallback face of each run. */
    printf(" selected-primary="); print_name(actual);
    printf(" logfont="); print_name(lf.lfFaceName); putchar('\n');
    printf("  default");
    int normal = compare(c, font, NULL);
    printf("  NoFontFallback");
    int disabled = compare(c, font, no_fallback);
    printf("  GenericTypographic");
    int typo = compare(c, font, typographic);
    if (normal >= 0 && disabled >= 0 && typo >= 0) result = normal;
done:
    if (selected) GdipDeleteFontFamily(selected);
    if (font) GdipDeleteFont(font);
    GdipDeleteFontFamily(family);
    return result;
}

int main(void)
{
    GdiplusStartupInput startup = {.GdiplusVersion = 1};
    ULONG_PTR token = 0;
    struct canvas c = {0};
    GpStringFormat *no_fallback = NULL, *typographic = NULL;
    UINT tested = 0, skipped = 0, suspect = 0, errors = 0;
    int result = 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("sample="); print_name(sample); printf(" control="); print_name(control); putchar('\n');
    CHECK(GdiplusStartup(&token, &startup, NULL));
    CHECK(GdipCreateBitmapFromScan0(WIDTH, HEIGHT, 0, PixelFormat32bppARGB, NULL, &c.bitmap));
    CHECK(GdipGetImageGraphicsContext(c.bitmap, &c.graphics));
    CHECK(GdipCreateSolidFill(0xff000000, &c.brush));
    CHECK(GdipCreateStringFormat(StringFormatFlagsNoFontFallback, LANG_NEUTRAL, &no_fallback));
    CHECK(GdipStringFormatGetGenericTypographic(&typographic));
    for (UINT i = 0; i < ARRAYSIZE(families); ++i)
    {
        int row = probe_family(&c, families[i], no_fallback, typographic);
        if (row < 0) ++skipped;
        else if (row == 2) ++errors;
        else { ++tested; suspect += row; }
    }
    result = errors || !tested ? 2 : suspect ? 1 : 0;
    printf("fex-x64-gdiplus: tested=%u unavailable=%u default-suspect=%u errors=%u exit=%d\n",
           tested, skipped, suspect, errors, result);
done:
    if (typographic) GdipDeleteStringFormat(typographic);
    if (no_fallback) GdipDeleteStringFormat(no_fallback);
    if (c.brush) GdipDeleteBrush(c.brush);
    if (c.graphics) GdipDeleteGraphics(c.graphics);
    if (c.bitmap) GdipDisposeImage(c.bitmap);
    if (token) GdiplusShutdown(token);
    return result;
}
