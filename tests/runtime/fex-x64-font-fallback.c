/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen AMD64 companion to cjk.c: compare actual GDI and DirectWrite output.
 * x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror fex-x64-font-fallback.c -o font.exe -lgdi32 -ldwrite -luuid
 */
#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <initguid.h>
#include <dwrite.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

#define PREFIX L"Abc 123: "
static const WCHAR sample[] = PREFIX L"山川河流 春夏秋冬 花草树木 风雨雷电";
static const WCHAR control[] = PREFIX L"日月星辰 东南西北 飞禽走兽 蓝天白云";
static const WCHAR *const families[] = {
    L"Arial", L"Microsoft YaHei", L"SimSun", L"Segoe UI", L"sans-serif", L"宋体", L"微软雅黑",
};
enum { LATIN = ARRAYSIZE(PREFIX) - 1, EM = 24, WIDTH = 896, HEIGHT = 64, CELL = 64 };
_Static_assert(ARRAYSIZE(sample) == ARRAYSIZE(control), "unequal comparison strings");

struct probe {
    HDC dc;
    DWORD *bits;
    IDWriteFactory *factory;
    IDWriteGdiInterop *interop;
    IDWriteBitmapRenderTarget *target;
    IDWriteRenderingParams *params;
    IDWriteTextFormat *format;
    HRESULT draw_hr;
    BOOL trace;
    UINT runs, missing, warnings;
};

static void print_name(const WCHAR *name)
{
    char utf8[256];
    fputs(WideCharToMultiByte(CP_UTF8, 0, name, -1, utf8, sizeof(utf8), NULL, NULL) ? utf8 : "?", stdout);
}

/* Synchronous layout renderer; the renderer has static lifetime. */
static HRESULT WINAPI query(IDWriteTextRenderer *self, REFIID iid, void **out)
{
    if (IsEqualIID(iid, &IID_IUnknown) || IsEqualIID(iid, &IID_IDWritePixelSnapping) ||
        IsEqualIID(iid, &IID_IDWriteTextRenderer))
    {
        *out = self;
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}
static ULONG WINAPI addref(IDWriteTextRenderer *self) { (void)self; return 2; }
static ULONG WINAPI release(IDWriteTextRenderer *self) { (void)self; return 1; }
static HRESULT WINAPI snapping(IDWriteTextRenderer *self, void *context, BOOL *disabled)
{
    (void)self; (void)context;
    *disabled = FALSE;
    return S_OK;
}
static HRESULT WINAPI transform(IDWriteTextRenderer *self, void *context, DWRITE_MATRIX *matrix)
{
    (void)self;
    return IDWriteBitmapRenderTarget_GetCurrentTransform(((struct probe *)context)->target, matrix);
}
static HRESULT WINAPI density(IDWriteTextRenderer *self, void *context, FLOAT *scale)
{
    (void)self;
    *scale = IDWriteBitmapRenderTarget_GetPixelsPerDip(((struct probe *)context)->target);
    return S_OK;
}
static HRESULT WINAPI glyph_run(IDWriteTextRenderer *self, void *context, FLOAT x, FLOAT y,
        DWRITE_MEASURING_MODE mode, const DWRITE_GLYPH_RUN *run,
        const DWRITE_GLYPH_RUN_DESCRIPTION *desc, IUnknown *effect)
{
    struct probe *p = context;
    RECT bounds;
    (void)self; (void)effect;
    if (FAILED(p->draw_hr)) return p->draw_hr;
    ++p->runs;
    if (p->trace)
    {
        LOGFONTW lf;
        printf(" [%u+%u:", desc ? desc->textPosition : 0, desc ? desc->stringLength : 0);
        if (SUCCEEDED(IDWriteGdiInterop_ConvertFontFaceToLOGFONT(p->interop, run->fontFace, &lf)))
            print_name(lf.lfFaceName);
        else putchar('?');
        putchar(']');
        for (UINT i = 0; i < run->glyphCount; ++i) if (!run->glyphIndices[i]) ++p->missing;
    }
    /* Some layout implementations ignore callback failures. Preserve the first error. */
    p->draw_hr = IDWriteBitmapRenderTarget_DrawGlyphRun(p->target, x, y, mode, run, p->params,
                                                        RGB(0, 0, 0), &bounds);
    return p->draw_hr;
}

/* Plain text contains no decorations or inline objects. */
static HRESULT WINAPI underline(IDWriteTextRenderer *s, void *c, FLOAT x, FLOAT y,
        const DWRITE_UNDERLINE *u, IUnknown *e)
{
    (void)s; (void)c; (void)x; (void)y; (void)u; (void)e; return E_NOTIMPL;
}
static HRESULT WINAPI strike(IDWriteTextRenderer *s, void *c, FLOAT x, FLOAT y,
        const DWRITE_STRIKETHROUGH *t, IUnknown *e)
{
    (void)s; (void)c; (void)x; (void)y; (void)t; (void)e; return E_NOTIMPL;
}
static HRESULT WINAPI object(IDWriteTextRenderer *s, void *c, FLOAT x, FLOAT y,
        IDWriteInlineObject *o, BOOL sideways, BOOL rtl, IUnknown *e)
{
    (void)s; (void)c; (void)x; (void)y; (void)o; (void)sideways; (void)rtl; (void)e; return E_NOTIMPL;
}
static IDWriteTextRendererVtbl vtbl = {query, addref, release, snapping, transform, density,
                                       glyph_run, underline, strike, object};
static IDWriteTextRenderer renderer = {&vtbl};

/* Render into a white bitmap, then copy RGB only. Never compare the unused alpha byte. */
static int render(struct probe *p, const WCHAR *text, DWORD *output, BOOL trace)
{
    UINT length = (UINT)wcslen(text), width = length == 1 ? CELL : WIDTH;
    HDC dc = p->format ? IDWriteBitmapRenderTarget_GetMemoryDC(p->target) : p->dc;
    int ink = 0;
    if (!PatBlt(dc, 0, 0, width, HEIGHT, WHITENESS) || !GdiFlush()) return -1;
    if (p->format)
    {
        IDWriteTextLayout *layout = NULL;
        p->runs = p->missing = 0;
        HRESULT hr = IDWriteFactory_CreateTextLayout(p->factory, text, length, p->format,
                                                      width - 8, HEIGHT - 8, &layout);
        if (SUCCEEDED(hr))
        {
            p->trace = trace;
            p->draw_hr = S_OK;
            hr = IDWriteTextLayout_Draw(layout, p, &renderer, 4, 4);
            IDWriteTextLayout_Release(layout);
            if (FAILED(p->draw_hr)) hr = p->draw_hr;
            if (trace) printf(" glyph0=%u", p->missing);
        }
        if (FAILED(hr) || !p->runs) { printf(" layout/draw=0x%08lx runs=%u", (ULONG)hr, p->runs); return -1; }
        if (!BitBlt(p->dc, 0, 0, width, HEIGHT, dc, 0, 0, SRCCOPY)) return -1;
    }
    else if (!TextOutW(dc, 4, 4, text, length)) return -1;
    if (!GdiFlush()) return -1;
    for (UINT y = 0; y < HEIGHT; ++y)
        for (UINT x = 0; x < width; ++x)
        {
            DWORD rgb = p->bits[y * WIDTH + x] & 0xffffff;
            output[y * width + x] = rgb;
            ink += rgb != 0xffffff;
        }
    return ink;
}

static int compare(struct probe *p)
{
    static DWORD a[WIDTH * HEIGHT], b[WIDTH * HEIGHT], missing[CELL * HEIGHT];
    WCHAR changed[ARRAYSIZE(sample)];
    int failed = 0, suspect = 0;
    for (int mixed = 0; mixed <= 1; ++mixed)
    {
        UINT offset = mixed ? 0 : LATIN;
        int first = render(p, sample + offset, a, mixed);
        if (mixed && p->missing) suspect = 1;
        int second = render(p, control + offset, b, FALSE);
        if (first < 0 || second < 0) goto error;
        UINT diff = 0;
        for (UINT i = 0; i < ARRAYSIZE(a); ++i) diff += a[i] != b[i];
        printf(" %s(ink=%d/%d diff=%u)", mixed ? "mixed" : "han", first, second, diff);
        if (!first || !second || !diff) failed = 1;
    }
    /* Check partial loss too. An unassigned character can use a different fallback
     * face or layout context, so single-character matches are diagnostic only. */
    /* Keep the original mixed line in a. Change only one Han character at a time
     * so a healthy Latin prefix or other Chinese runs cannot hide a missing span. */
    memcpy(changed, sample, sizeof(changed));
    int reference = render(p, L"\u0378", missing, FALSE);
    if (reference < 0) { printf(" missing-reference-unavailable"); ++suspect; }
    for (UINT i = LATIN; sample[i]; ++i)
    {
        WCHAR ch[] = {sample[i], 0};
        if (ch[0] == L' ') continue;
        changed[i] = control[i];
        int line = render(p, changed, b, FALSE);
        changed[i] = sample[i];
        int identical = line >= 0 && !memcmp(a, b, sizeof(a));
        int ink = render(p, ch, b, FALSE);
        const char *problem = NULL;
        if (ink < 0 || line < 0) problem = "unavailable";
        else if (!ink) problem = "blank";
        else if (reference > 0 && !memcmp(missing, b, sizeof(missing))) problem = "same-as-missing";
        else if (identical) problem = "unchanged-in-mix";
        if (problem) { printf(" U+%04X:%s", ch[0], problem); ++suspect; }
    }
    if (suspect) ++p->warnings;
    puts(failed ? " FAIL (blank or identical lines)" : suspect ? " suspect" : " distinct");
    return !failed;
error:
    puts(" FAIL (render error)");
    return 0;
}

#define RELEASE(obj) do { if (obj) IUnknown_Release((IUnknown *)(obj)); } while (0)
#define CHECK(call) do { HRESULT hr_ = (call); if (FAILED(hr_)) { \
    fprintf(stderr, "fex-x64-font-fallback: %s failed 0x%08lx\n", #call, (ULONG)hr_); goto done; } } while (0)

int main(void)
{
    struct probe p = {0};
    BITMAPINFO info = {0};
    HBITMAP dib = NULL;
    HGDIOBJ previous = NULL;
    int failures = 0, ok = 0;
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("sample="); print_name(sample); printf(" control="); print_name(control); putchar('\n');
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = WIDTH;
    info.bmiHeader.biHeight = -HEIGHT;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    p.dc = CreateCompatibleDC(NULL);
    if (!p.dc || !(dib = CreateDIBSection(p.dc, &info, DIB_RGB_COLORS, (void **)&p.bits, NULL, 0)) ||
        !p.bits || !(previous = SelectObject(p.dc, dib)) || !SetBkMode(p.dc, TRANSPARENT))
    {
        fprintf(stderr, "GDI bitmap setup failed: %lu\n", GetLastError());
        goto done;
    }
    for (UINT i = 0; i < ARRAYSIZE(families); ++i)
    {
        WCHAR face[LF_FACESIZE] = L"?";
        WORD indices[ARRAYSIZE(sample)];
        HFONT font = CreateFontW(-EM, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0,
                                 NONANTIALIASED_QUALITY, 0, families[i]);
        HGDIOBJ old = font ? SelectObject(p.dc, font) : NULL;
        printf("GDI requested="); print_name(families[i]);
        if (!old) { puts(" FAIL (font setup)"); if (font) DeleteObject(font); ++failures; continue; }
        GetTextFaceW(p.dc, LF_FACESIZE, face);
        printf(" selected="); print_name(face);
        if (GetGlyphIndicesW(p.dc, sample, ARRAYSIZE(sample) - 1, indices, GGI_MARK_NONEXISTING_GLYPHS)
            == ARRAYSIZE(sample) - 1)
        {
            UINT missing = 0;
            for (UINT j = LATIN; sample[j]; ++j) missing += sample[j] != L' ' && indices[j] == 0xffff;
            printf(" primary-missing=%u", missing);
        }
        failures += !compare(&p);
        SelectObject(p.dc, old);
        DeleteObject(font);
    }
    CHECK(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, &IID_IDWriteFactory, (IUnknown **)&p.factory));
    CHECK(IDWriteFactory_GetGdiInterop(p.factory, &p.interop));
    CHECK(IDWriteFactory_CreateRenderingParams(p.factory, &p.params));
    CHECK(IDWriteGdiInterop_CreateBitmapRenderTarget(p.interop, p.dc, WIDTH, HEIGHT, &p.target));
    CHECK(IDWriteBitmapRenderTarget_SetPixelsPerDip(p.target, 1.0f));
    for (UINT i = 0; i < ARRAYSIZE(families); ++i)
    {
        printf("DWrite requested="); print_name(families[i]);
        HRESULT hr = IDWriteFactory_CreateTextFormat(p.factory, families[i], NULL, DWRITE_FONT_WEIGHT_NORMAL,
                         DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, EM, L"zh-CN", &p.format);
        if (FAILED(hr)) { printf(" FAIL (format 0x%08lx)\n", (ULONG)hr); ++failures; continue; }
        failures += !compare(&p);
        IDWriteTextFormat_Release(p.format);
        p.format = NULL;
    }
    ok = !failures;
done:
    RELEASE(p.target);
    RELEASE(p.params);
    RELEASE(p.interop);
    RELEASE(p.factory);
    if (previous) SelectObject(p.dc, previous);
    if (dib) DeleteObject(dib);
    if (p.dc) DeleteDC(p.dc);
    printf("fex-x64-font-fallback: %s (suspect rows=%u)\n", ok ? "ok" : "FAILED", p.warnings);
    return !ok;
}
