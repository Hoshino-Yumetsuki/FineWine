/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen AMD64 RichEdit fallback probe. Link with -lgdi32 -luser32.
 * Compare glyphs in their original runs, not in separate one-character controls.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <richedit.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

#define PREFIX L"山川河流 "
static const WCHAR sample[] = PREFIX L"春夏秋冬 日月星辰";
static const char *const faces[] = {"Arial", "Segoe UI", "Microsoft YaHei", "SimSun"};
static const struct {
    const char *dll;
    const WCHAR *class_name;
} engines[] = {{"msftedit.dll", MSFTEDIT_CLASS}, {"riched20.dll", RICHEDIT_CLASSW}};

enum { WIDTH = 1280, HEIGHT = 128, TINT_START = ARRAYSIZE(PREFIX) - 1, LENGTH = ARRAYSIZE(sample) - 1 };
enum style { WHITE, TINTED, TRANSPARENT_REQUEST };
static const char *const styles[] = {"white", "white+blue", "transparent+blue"};
static const DWORD backdrop = 0xffe8b0; /* DIB RGB, not COLORREF */

static DWORD CALLBACK read_rtf(DWORD_PTR cookie, BYTE *dst, LONG size, LONG *read)
{
    const char **src = (const char **)cookie;
    size_t left = strlen(*src);
    *read = left < (size_t)size ? (LONG)left : size;
    memcpy(dst, *src, *read);
    *src += *read;
    return 0;
}

static BOOL set_rtf(HWND edit, const char *face, BOOL tint)
{
    char rtf[512];
    const char *src = rtf;
    EDITSTREAM stream = {(DWORD_PTR)&src, 0, read_rtf};
    int len = snprintf(rtf, sizeof(rtf), "{\\rtf1\\ansi\\deff0\\uc1{\\fonttbl{\\f0\\fnil\\fcharset1 %s;}}"
                       "{\\colortbl;\\red0\\green0\\blue0;\\red0\\green96\\blue208;}\\f0\\fs36\\cf1 ", face);
    if (len < 0 || (size_t)len >= sizeof(rtf)) return FALSE;
    for (int i = 0; i < LENGTH; ++i)
    {
        /* Signed UTF-16 escapes and one fallback byte, independent of the process ACP. */
        int n = snprintf(rtf + len, sizeof(rtf) - len, "%s\\u%d?", tint && i == TINT_START ? "\\cf2" : "",
                         (int)(SHORT)sample[i]);
        if (n < 0 || (size_t)n >= sizeof(rtf) - len) return FALSE;
        len += n;
    }
    if ((size_t)len + 2 > sizeof(rtf)) return FALSE;
    strcpy(rtf + len, "}");
    SendMessageW(edit, EM_STREAMIN, SF_RTF, (LPARAM)&stream);
    if (stream.dwError) printf(" stream-error=%lu", stream.dwError);
    return !stream.dwError;
}

static BOOL set_plain(HWND edit, const char *face, BOOL tint)
{
    CHARFORMATW fmt = {0};
    fmt.cbSize = sizeof(fmt);
    fmt.dwMask = CFM_FACE | CFM_SIZE | CFM_CHARSET | CFM_COLOR;
    fmt.yHeight = 18 * 20;
    fmt.bCharSet = DEFAULT_CHARSET;
    if (!MultiByteToWideChar(CP_UTF8, 0, face, -1, fmt.szFaceName, LF_FACESIZE) ||
        !SendMessageW(edit, EM_SETCHARFORMAT, SCF_DEFAULT, (LPARAM)&fmt) ||
        !SendMessageW(edit, WM_SETTEXT, 0, (LPARAM)sample)) return FALSE;
    if (!tint) return TRUE;
    SendMessageW(edit, EM_SETSEL, TINT_START, LENGTH);
    fmt.dwMask = CFM_COLOR;
    fmt.crTextColor = RGB(0, 96, 208);
    return SendMessageW(edit, EM_SETCHARFORMAT, SCF_SELECTION, (LPARAM)&fmt) != 0;
}

/* Both backgrounds have red=255, both inks red=0. Threshold just that channel
 * so a change of colour or undefined DIB alpha cannot disguise identical boxes.
 * Crop empty margins to remove differences in advances and baseline position. */
static BOOL ink(DWORD pixel) { return (pixel & 0xff0000) < 0xc00000; }

static DWORD glyph_hash(const DWORD *bits, int start, int end)
{
    int left = end, right = start, top = HEIGHT, bottom = 0;
    for (int y = 0; y < HEIGHT; ++y)
        for (int x = start; x < end; ++x)
            if (ink(bits[y * WIDTH + x]))
            {
                if (x < left) left = x;
                if (x > right) right = x;
                if (y < top) top = y;
                if (y > bottom) bottom = y;
            }
    if (top == HEIGHT) return 0;
    DWORD hash = 2166136261u ^ (DWORD)(right - left + 1);
    for (int y = top; y <= bottom; ++y)
        for (int x = left; x <= right; ++x)
            hash = (hash ^ (DWORD)ink(bits[y * WIDTH + x])) * 16777619u;
    return hash ? hash : 1;
}

static BOOL measure(HWND edit, HDC dc, DWORD *bits, enum style mode)
{
    WCHAR text[LENGTH + 2];
    int x[ARRAYSIZE(sample)];
    DWORD seen[LENGTH];
    int distinct = 0, blank = 0, count = 0, white = 0, preserved = 0, blue = 0;
    if (GetWindowTextW(edit, text, ARRAYSIZE(text)) != LENGTH || wcscmp(text, sample))
    {
        puts(" FAIL text-roundtrip");
        return FALSE;
    }
    SendMessageW(edit, EM_SETSEL, 0, 0);
    for (int i = 0; i < WIDTH * HEIGHT; ++i) bits[i] = backdrop;
    int saved = SaveDC(dc);
    if (!saved) { puts(" FAIL SaveDC"); return FALSE; }
    SendMessageW(edit, WM_PRINTCLIENT, (WPARAM)dc, PRF_CLIENT);
    if (!RestoreDC(dc, saved) || !GdiFlush()) { puts(" FAIL DIB"); return FALSE; }

    /* Use the control's actual layout, including changes of face and run width. */
    for (int i = 0; i <= LENGTH; ++i)
    {
        POINTL pt = {-1, -1};
        SendMessageW(edit, EM_POSFROMCHAR, (WPARAM)&pt, i);
        x[i] = pt.x;
        if (x[i] < 0 || x[i] > WIDTH || (i && x[i] <= x[i - 1]))
        {
            printf(" FAIL layout at %d x=%d\n", i, x[i]);
            return FALSE;
        }
    }
    for (int y = 0; y < HEIGHT; ++y)
        for (int j = x[0]; j < x[LENGTH]; ++j)
        {
            DWORD rgb = bits[y * WIDTH + j] & 0xffffff;
            white += rgb == 0xffffff;
            preserved += rgb == backdrop;
            blue += j >= x[TINT_START] && (rgb & 255) > (rgb >> 16) + 64;
        }
    printf(" white=%d preserved=%d blue=%d masks=", white, preserved, blue);
    for (int i = 0; i < LENGTH; ++i)
    {
        if (sample[i] == L' ') continue;
        DWORD hash = glyph_hash(bits, x[i], x[i + 1]);
        printf("%s%08lx", count++ ? "," : "", hash);
        if (!hash) { ++blank; continue; }
        int j = 0;
        while (j < distinct && seen[j] != hash) ++j;
        if (j == distinct) seen[distinct++] = hash;
    }
    printf(" distinct=%d/%d blank=%d %s\n", distinct, count, blank,
           blank ? "BLANK" : distinct == 1 ? "ALL-SAME (possible tofu)" :
           distinct < count ? "REPEATED" : "distinct");
    if ((mode == TRANSPARENT_REQUEST && (!preserved || white)) ||
        (mode != TRANSPARENT_REQUEST && (!white || preserved)) ||
        (mode != WHITE && !blue) || (mode == WHITE && blue))
    {
        puts(" FAIL background or foreground colour");
        return FALSE;
    }
    return distinct == count && !blank;
}

int main(void)
{
    BITMAPINFO info = {0};
    DWORD *bits = NULL;
    HDC dc = CreateCompatibleDC(NULL);
    HBITMAP dib = NULL;
    HGDIOBJ old = NULL;
    int failures = 0;
    setvbuf(stdout, NULL, _IONBF, 0);
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = WIDTH;
    info.bmiHeader.biHeight = -HEIGHT;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    if (!dc || !(dib = CreateDIBSection(dc, &info, DIB_RGB_COLORS, (void **)&bits, NULL, 0)) ||
        !bits || !(old = SelectObject(dc, dib)) || !SetBkMode(dc, TRANSPARENT))
    {
        fprintf(stderr, "RichEdit DIB setup failed: %lu\n", GetLastError());
        ++failures;
        goto done;
    }
    printf("fex-x64-richtext: mask order (00000000=blank):");
    for (int i = 0; i < LENGTH; ++i) if (sample[i] != L' ') printf(" U+%04X", (unsigned)sample[i]);
    putchar('\n');
    for (UINT e = 0; e < ARRAYSIZE(engines); ++e)
    {
        HMODULE dll = LoadLibraryA(engines[e].dll);
        if (!dll) { printf("%s FAIL load: %lu\n", engines[e].dll, GetLastError()); ++failures; continue; }
        for (UINT f = 0; f < ARRAYSIZE(faces); ++f)
            for (int rtf = 0; rtf <= 1; ++rtf)
                for (UINT s = 0; s < ARRAYSIZE(styles); ++s)
                {
                    printf("%s face=%s %s %s", engines[e].dll, faces[f], rtf ? "EM_STREAMIN" : "WM_SETTEXT", styles[s]);
                    HWND edit = CreateWindowExW(s == TRANSPARENT_REQUEST ? WS_EX_TRANSPARENT : 0,
                            engines[e].class_name, L"", WS_POPUP | ES_MULTILINE, 0, 0, WIDTH, HEIGHT,
                            NULL, NULL, GetModuleHandleW(NULL), NULL);
                    if (!edit) { printf(" FAIL create: %lu\n", GetLastError()); ++failures; continue; }
                    SendMessageW(edit, EM_SETBKGNDCOLOR, 0, RGB(255, 255, 255));
                    BOOL ok = rtf ? set_rtf(edit, faces[f], s != WHITE) : set_plain(edit, faces[f], s != WHITE);
                    if (!ok) puts(" FAIL set-text/format");
                    if (!ok || !measure(edit, dc, bits, s)) ++failures;
                    if (ok && s == TINTED)
                    {
                        LONG ex = GetWindowLongW(edit, GWL_EXSTYLE);
                        SetWindowLongW(edit, GWL_EXSTYLE, ex | WS_EX_TRANSPARENT);
                        printf("%s face=%s switch transparent", engines[e].dll, faces[f]);
                        if (!measure(edit, dc, bits, TRANSPARENT_REQUEST)) ++failures;
                        SetWindowLongW(edit, GWL_EXSTYLE, ex);
                        printf("%s face=%s restore opaque", engines[e].dll, faces[f]);
                        if (!measure(edit, dc, bits, TINTED)) ++failures;
                    }
                    DestroyWindow(edit);
                }
        FreeLibrary(dll);
    }
done:
    if (old) SelectObject(dc, old);
    if (dib) DeleteObject(dib);
    if (dc) DeleteDC(dc);
    printf("fex-x64-richtext: failures=%d\n", failures);
    return failures != 0;
}
