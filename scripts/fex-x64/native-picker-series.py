# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project 0109's ChooseColor and ChooseFont clients onto Obelisk.

0056 has already added macpanel.c. Leave 0109's alert ABI, user32, comctl32
and winemac code out of the guest, except for the shared modal message pump.
"""
from hashlib import sha256
from pathlib import Path
import re

FILES = {'0109': ('dlls/comdlg32/Makefile.in', 'dlls/comdlg32/colordlg.c', 'dlls/comdlg32/fontdlg.c',
                  'dlls/comdlg32/macpicker.c', 'dlls/comdlg32/macpicker.h')}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def excerpt(text, first, after):
    start = text.index(first)
    return text[start:text.index(after, start)]


def adapt(path: Path):
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected the shared picker patch 0109')
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())

    def section(name):
        hits = [p for p in parts if p.startswith(f'diff --git a/{name} b/{name}\n')]
        if len(hits) != 1 or hits[0].count(f'+++ b/{name}\n') != 1:
            raise ValueError(f'missing or ambiguous 0109 section: {name}')
        return hits[0]

    make, color, font, picker, header = map(section, FILES['0109'])
    wait = excerpt(section('dlls/winemac.drv/maclook_client.h'), '+    BOOL disabled = FALSE, quit = FALSE;',
                   '+struct maclook_alert\n')
    # Pin all projected inputs before replacing the in-process calls. The
    # shared-wine adapter uses git apply --recount for the resulting hunks.
    if sha256((make + color + font + picker + header + wait).encode()).hexdigest() != \
            'bd2258dcc813bfd17128e22c972e44bb09de992b2786e7a8353be4e8d8419f0d':
        raise ValueError('review changed Wine 0109 picker client or message loop')
    preamble = picker[:picker.index('+ * FineWine:')] + '''+ * FineWine: the RGB and screen-font subsets of 0109. Wine handles
+ * unsupported options and any refusal before presentation.
''' + excerpt(picker, '+ *\n+ * This library is free software;', '+#include "../winemac.drv/maclook_client.h"')
    return make + color + font + preamble + modal_client(wait) + color_client(picker) + font_client(picker) + header


def modal_client(wait):
    locals_ = wait[:wait.index('+    if (owner &&')].replace('+    unsigned int helps = 0;\n', '')
    dispatch = excerpt(wait, '+        MsgWaitForMultipleObjectsEx(', '+        if (quit)\n')
    return '''+#include "cdlg.h"
+#include "../wineobelisk.drv/unixlib.h"
+
+WINE_DEFAULT_DEBUG_CHANNEL(commdlg);
+static const char fw_color_pe_marker[] __attribute__((used)) = "FineWine.Color.PE.v1";
+static const char fw_font_pe_marker[] __attribute__((used)) = "FineWine.Font.PE.v1";
+
+/* The two pointer-free calls share this initial sequence and result states,
+ * but have distinct Unix slots, capabilities, opcodes and token spaces. */
+union picker_call
+{
+    struct obeliskdrv_font_call font;
+    struct obeliskdrv_color_call rgb;
+    struct { UINT64 token; UINT op, status, owner; } common;
+};
+C_ASSERT( FW_FONT_SHOWN == FW_COLOR_SHOWN && FW_FONT_CANCELLED == FW_COLOR_CANCELLED &&
+          FW_FONT_CHOSEN == FW_COLOR_CHOSEN );
+
+/* TRUE if presented, including cancellation. Only fall back before SHOWN. */
+static BOOL run_picker( HWND hwnd, union picker_call *call, BOOL *ok )
+{
+    BOOL font = call->common.op == FW_WSD_FONT_BEGIN;
+    UINT func = font ? obeliskdrv_unix_func_font : obeliskdrv_unix_func_color;
+    const char *kind = font ? "font" : "color";
+    unixlib_handle_t handle = 0;
+    HMODULE module;
+    NTSTATUS status;
+    HWND owner = NULL;
''' + locals_ + '''+    if (hwnd && !(owner = GetAncestor( hwnd, GA_ROOT ))) return FALSE;
+    /* A cached desktop HWND is not proof of a loaded display driver.
+     * Resolve the selected driver via GDI. Never load a second driver or
+     * retry a sent BEGIN. */
+    GetDesktopWindow();
+    if (!(module = GetModuleHandleW( L"wineobelisk.drv" )))
+    {
+        HDC dc = GetDC( NULL );
+        if (dc) ReleaseDC( NULL, dc );
+        if (!(module = GetModuleHandleW( L"wineobelisk.drv" )))
+        {
+            MESSAGE( "FineWine %s: fallback stage=driver\\n", kind );
+            return FALSE;
+        }
+    }
+    status = NtQueryVirtualMemory( GetCurrentProcess(), module, MemoryWineLoadUnixLib,
+                                   &handle, sizeof(handle), NULL );
+    if (status || !handle)
+    {
+        MESSAGE( "FineWine %s: fallback stage=unixlib status=%08lx\\n", kind, (unsigned long)(UINT)status );
+        return FALSE;
+    }
+    call->common.owner = HandleToUlong( owner );
+    status = __wine_unix_call( handle, func, call );
+    if (status || !call->common.token)
+    {
+        MESSAGE( "FineWine %s: fallback stage=begin status=%08lx\\n", kind, (unsigned long)(UINT)status );
+        return FALSE;
+    }
+    TRACE( "%s\\n", font ? fw_font_pe_marker : fw_color_pe_marker );
+    if (owner && IsWindowEnabled( owner ))
+    {
+        EnableWindow( owner, FALSE );
+        disabled = TRUE;
+    }
+    call->common.op = font ? OBELISK_FONT_POLL : OBELISK_COLOR_POLL;
+    for (;;)
+    {
+        MSG msg;
+
+        if (__wine_unix_call( handle, func, call )) call->common.status = FW_COLOR_CANCELLED;
+        if (call->common.status != FW_COLOR_SHOWN || (owner && !IsWindow( owner ))) break;
+
''' + dispatch + '''+        if (quit) break;
+    }
+
+    *ok = !quit && call->common.status == FW_COLOR_CHOSEN && (!owner || IsWindow( owner ));
+    call->common.op = font ? FW_WSD_FONT_END : FW_WSD_COLOR_END;
+    __wine_unix_call( handle, func, call );
+    if (disabled && IsWindow( owner )) EnableWindow( owner, TRUE );
+    if (quit) PostQuitMessage( quit_code );
+    COMDLG32_SetCommDlgExtendedError( 0 );
+    return TRUE;
+}
+
'''


def color_client(picker):
    initial = excerpt(picker, '+    request.color = ', '+    if (!maclook_run_picker(')
    result = excerpt(picker, '+    if (ok) cc->rgbResult', '+    TRACE( "-> %d, %06lx')
    return '''+BOOL mac_choose_color( CHOOSECOLORW *cc, BOOL *ret )
+{
+    union picker_call call = {0};
+    UINT i;
+    BOOL ok;
+
+    if (cc->lStructSize != sizeof(*cc) || !cc->lpCustColors ||
+        (cc->Flags & ~(CC_RGBINIT | CC_FULLOPEN | CC_ANYCOLOR))) return FALSE;
+    /* A uniform empty (black or white) array is not a supplied palette.
+     * Never replace the application's palette with the Mac's own swatches. */
+    if (cc->lpCustColors[0] && cc->lpCustColors[0] != 0xffffff) return FALSE;
+    for (i = 1; i < 16; ++i) if (cc->lpCustColors[i] != cc->lpCustColors[0]) return FALSE;
+    call.rgb.op = FW_WSD_COLOR_BEGIN;
''' + initial.replace('request.color', 'call.rgb.color') + '''+    if (!run_picker( cc->hwndOwner, &call, &ok )) return FALSE;
+    if (call.rgb.color > 0xffffff) ok = FALSE;
''' + result.replace('poll.color', 'call.rgb.color') + '''+    *ret = ok;
+    return TRUE;
+}
+
'''


def font_client(picker):
    # Keep 0109's defaults, DPI/point convention, LOGFONT and font-type
    # mappings. Neither CF_EFFECTS nor CF_USESTYLE is a wire feature.
    defaults = excerpt(picker, '+    request.font_size = 120;', '+    if (cf->Flags & CF_INITTOLOGFONTSTRUCT)')
    traits = excerpt(picker, '+        request.font_weight = lf->lfWeight', '+    if (cf->Flags & CF_LIMITSIZE)')
    result = excerpt(picker, '+        lf->lfWeight = poll.font_weight;', '+    if ((cf->Flags & CF_USESTYLE)')
    result = result.replace('+        lf->lfUnderline = underline;\n+        lf->lfStrikeOut = strikeout;\n', '')
    ansi = excerpt(picker, '+    memcpy( &cfw, cf, sizeof(cfw) );', '+    memcpy( &lfw, cf->lpLogFont')
    copyback = excerpt(picker, '+    cf->iPointSize = cfw.iPointSize;', '+    if (cfw.lpszStyle) WideCharToMultiByte')
    return '''+static const DWORD font_flags = CF_SCREENFONTS | CF_INITTOLOGFONTSTRUCT | CF_LIMITSIZE;
+C_ASSERT( LF_FACESIZE == ARRAY_SIZE(((struct fw_font_value *)0)->face) );
+C_ASSERT( sizeof(CHOOSEFONTA) == sizeof(CHOOSEFONTW) );
+C_ASSERT( FIELD_OFFSET( LOGFONTA, lfFaceName ) == FIELD_OFFSET( LOGFONTW, lfFaceName ) );
+
+BOOL mac_choose_font( CHOOSEFONTW *cf, BOOL *ret )
+{
+    union picker_call call = {0};
+    struct fw_font_value *value = &call.font.font;
+    LOGFONTW *lf;
+    HDC hdc;
+    int dpi;
+
+    if (!cf || cf->lStructSize != sizeof(*cf) || (cf->Flags & ~font_flags) || !(lf = cf->lpLogFont)) return FALSE;
+    if (cf->Flags & CF_LIMITSIZE)
+    {
+        if (cf->nSizeMin <= 0 || cf->nSizeMax < cf->nSizeMin || cf->nSizeMax > INT32_MAX / 10) return FALSE;
+        call.font.min_size = cf->nSizeMin;
+        call.font.max_size = cf->nSizeMax;
+    }
+    if (!(hdc = GetDC( 0 ))) return FALSE;
+    dpi = GetDeviceCaps( hdc, LOGPIXELSY );
+    ReleaseDC( 0, hdc );
+    if (dpi <= 0) return FALSE;
+
''' + defaults.replace('request.font_', 'value->') + '''+    if (cf->Flags & CF_INITTOLOGFONTSTRUCT)
+    {
+        UINT i;
+
+        if (lf->lfHeight == INT32_MIN || lf->lfWidth || lf->lfEscapement || lf->lfOrientation ||
+            lf->lfUnderline || lf->lfStrikeOut || (lf->lfCharSet != ANSI_CHARSET && lf->lfCharSet != DEFAULT_CHARSET))
+            return FALSE;
+        for (i = 0; i < LF_FACESIZE && lf->lfFaceName[i]; ++i) value->face[i] = lf->lfFaceName[i];
+        if (i == LF_FACESIZE) return FALSE;
+        if (lf->lfHeight)
+        {
+            int size = MulDiv( lf->lfHeight < 0 ? -lf->lfHeight : lf->lfHeight, 720, dpi );
+            if (size <= 0) return FALSE;
+            /* 0109 estimates character height at 80% of positive cell height. */
+            value->size = lf->lfHeight < 0 ? size : (UINT64)size * 8 / 10;
+        }
+        else if (cf->iPointSize) value->size = cf->iPointSize;
''' + traits.replace('request.font_', 'value->') + '''+    if (!obelisk_font_valid( value, 0, 0, FALSE )) return FALSE;
+    if (call.font.max_size)
+    {
+        if (value->size < call.font.min_size * 10) value->size = call.font.min_size * 10;
+        if (value->size > call.font.max_size * 10) value->size = call.font.max_size * 10;
+    }
+    call.font.op = FW_WSD_FONT_BEGIN;
+    if (!run_picker( cf->hwndOwner, &call, ret )) return FALSE;
+    if (!*ret) return TRUE;
+
+    {
+        int height;
+        if (!obelisk_font_valid( value, call.font.min_size, call.font.max_size, TRUE ) ||
+            (height = MulDiv( value->size, dpi, 720 )) <= 0)
+        {
+            *ret = FALSE;
+            return TRUE;
+        }
+        memset( lf, 0, sizeof(*lf) );
+        lf->lfHeight = -height;
''' + result.replace('poll.font_', 'value->') + '''+    return TRUE;
+}
+
+/* Use a private W call. Never expose a partial, truncated or best-fit ACP
+ * result; a failed conversion after SHOWN is a cancellation, not a retry. */
+BOOL mac_choose_font_a( CHOOSEFONTA *cf, BOOL *ret )
+{
+    CHOOSEFONTW cfw;
+    LOGFONTW lfw = {0};
+    LOGFONTA result = {0};
+    WCHAR check[LF_FACESIZE];
+    int count;
+
+    if (!cf || cf->lStructSize != sizeof(*cf) || (cf->Flags & ~font_flags) || !cf->lpLogFont) return FALSE;
''' + ansi + '''+    if (cf->Flags & CF_INITTOLOGFONTSTRUCT)
+    {
+        memcpy( &lfw, cf->lpLogFont, FIELD_OFFSET( LOGFONTW, lfFaceName ));
+        if (!memchr( cf->lpLogFont->lfFaceName, 0, LF_FACESIZE ) ||
+            !MultiByteToWideChar( CP_ACP, MB_ERR_INVALID_CHARS, cf->lpLogFont->lfFaceName, -1,
+                                  lfw.lfFaceName, LF_FACESIZE )) return FALSE;
+    }
+    if (!mac_choose_font( &cfw, ret )) return FALSE;
+    if (!*ret) return TRUE;
+
+    if (!WideCharToMultiByte( CP_ACP, 0, lfw.lfFaceName, -1, result.lfFaceName, LF_FACESIZE, NULL, NULL ) ||
+        !(count = MultiByteToWideChar( CP_ACP, 0, result.lfFaceName, -1, check, LF_FACESIZE )) ||
+        memcmp( check, lfw.lfFaceName, count * sizeof(WCHAR) ))
+    {
+        *ret = FALSE;
+        return TRUE;
+    }
+    memcpy( &result, &lfw, FIELD_OFFSET( LOGFONTA, lfFaceName ));
+    *cf->lpLogFont = result;
''' + copyback + '''+    return TRUE;
+}
'''
