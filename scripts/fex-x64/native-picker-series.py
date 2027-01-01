# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project only 0109's ChooseColor entry, RGB conversion and modal message pump.

0056 has already added macpanel.c. Do not apply 0109's font dialogs, alert
ABI changes, user32, comctl32 or winemac code to the Obelisk guest.
"""
from hashlib import sha256
from pathlib import Path
import re

FILES = {'0109': ('dlls/comdlg32/Makefile.in', 'dlls/comdlg32/colordlg.c',
                  'dlls/comdlg32/macpicker.c', 'dlls/comdlg32/macpicker.h')}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def adapt(path: Path):
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected the shared picker patch 0109')
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())

    def section(name):
        hits = [p for p in parts if p.startswith(f'diff --git a/{name} b/{name}\n')]
        if len(hits) != 1 or hits[0].count(f'+++ b/{name}\n') != 1:
            raise ValueError(f'missing or ambiguous 0109 section: {name}')
        return hits[0]

    make, color, picker, header = map(section, FILES['0109'])
    client = section('dlls/winemac.drv/maclook_client.h')
    start = client.index('+    BOOL disabled = FALSE, quit = FALSE;')
    wait = client[start:client.index('+struct maclook_alert\n', start)]
    # Check the exact upstream inputs before trimming the font half and
    # replacing the in-process Unix calls. git apply --recount updates hunks.
    if sha256((make + color + picker + header + wait).encode()).hexdigest() != \
            '2a8579c625340faabd775ae18da56b35ab53602e4d6c52f71c213c42d8d6062a':
        raise ValueError('review changed Wine 0109 color client or message loop')
    header = header.replace('colour and font panels for ChooseColor and ChooseFont', 'colour panel for ChooseColor')
    header = header[:header.index('+extern BOOL mac_choose_font(')] + header[header.index('+\n+#endif'):]
    picker = picker[:picker.index('+ * FineWine:')] + '''+ * FineWine: the RGB subset of 0109. Wine handles custom palettes,
+ * hooks, templates, Help, unsupported flags and a refused presentation.
'''+ picker[picker.index('+ *\n+ * This library is free software;'):]
    picker = picker[:picker.index('+#include "../winemac.drv/maclook_client.h"')] + '''+#include "cdlg.h"
+#include "../wineobelisk.drv/unixlib.h"
+
+WINE_DEFAULT_DEBUG_CHANNEL(commdlg);
+static const char fw_color_pe_marker[] __attribute__((used)) = "FineWine.Color.PE.v1";
+
+/* TRUE if presented, including a user cancellation. */
+BOOL mac_choose_color( CHOOSECOLORW *cc, BOOL *ret )
+{
+    struct obeliskdrv_color_call request = {0};
+    unixlib_handle_t handle = 0;
+    HMODULE module;
+    NTSTATUS status;
+    HWND owner = NULL;
+    UINT i;
+    BOOL ok;
''' + wait[:wait.index('+    if (owner &&')].replace('+    unsigned int helps = 0;\n', '') + '''+    if (cc->lStructSize != sizeof(*cc) || !cc->lpCustColors ||
+        (cc->Flags & ~(CC_RGBINIT | CC_FULLOPEN | CC_ANYCOLOR))) return FALSE;
+    /* A uniform empty (black or white) array is not a supplied palette.
+     * Never replace the application's palette with the Mac's own swatches. */
+    if (cc->lpCustColors[0] && cc->lpCustColors[0] != 0xffffff) return FALSE;
+    for (i = 1; i < 16; ++i) if (cc->lpCustColors[i] != cc->lpCustColors[0]) return FALSE;
+    if (cc->hwndOwner && !(owner = GetAncestor( cc->hwndOwner, GA_ROOT ))) return FALSE;
+    /* A cached desktop HWND is not proof of a loaded display driver.
+     * Ask GDI to resolve Wine's selected driver if the PE module is still
+     * absent. Never LoadLibrary a second driver or retry a sent BEGIN. */
+    GetDesktopWindow();
+    if (!(module = GetModuleHandleW( L"wineobelisk.drv" )))
+    {
+        HDC dc = GetDC( NULL );
+        if (dc) ReleaseDC( NULL, dc );
+        if (!(module = GetModuleHandleW( L"wineobelisk.drv" )))
+        {
+            MESSAGE( "FineWine color: fallback stage=driver\\n" );
+            return FALSE;
+        }
+    }
+    status = NtQueryVirtualMemory( GetCurrentProcess(), module, MemoryWineLoadUnixLib,
+                                   &handle, sizeof(handle), NULL );
+    if (status || !handle)
+    {
+        MESSAGE( "FineWine color: fallback stage=unixlib status=%08lx\\n", (unsigned long)(UINT)status );
+        return FALSE;
+    }
+
+    request.op = FW_WSD_COLOR_BEGIN;
+    request.owner = HandleToUlong( owner );
''' + picker[picker.index('+    request.color = '):picker.index('+    if (!maclook_run_picker(')] + '''+    status = __wine_unix_call( handle, obeliskdrv_unix_func_color, &request );
+    if (status || !request.token)
+    {
+        MESSAGE( "FineWine color: fallback stage=begin status=%08lx\\n", (unsigned long)(UINT)status );
+        return FALSE;
+    }
+    TRACE( "%s\\n", fw_color_pe_marker );
+    if (owner && IsWindowEnabled( owner ))
+    {
+        EnableWindow( owner, FALSE );
+        disabled = TRUE;
+    }
+    request.op = OBELISK_COLOR_POLL;
+    for (;;)
+    {
+        MSG msg;
+
+        if (__wine_unix_call( handle, obeliskdrv_unix_func_color, &request )) request.status = FW_COLOR_CANCELLED;
+        if (request.status != FW_COLOR_SHOWN || (owner && !IsWindow( owner ))) break;
+
''' + wait[wait.index('+        MsgWaitForMultipleObjectsEx('):wait.index('+        if (quit)\n')] + '''+        if (quit) break;
+    }
+
+    ok = !quit && request.status == FW_COLOR_CHOSEN && request.color <= 0xffffff && (!owner || IsWindow( owner ));
+    request.op = FW_WSD_COLOR_END;
+    __wine_unix_call( handle, obeliskdrv_unix_func_color, &request );
+    if (disabled && IsWindow( owner )) EnableWindow( owner, TRUE );
+    if (quit) PostQuitMessage( quit_code );
+    COMDLG32_SetCommDlgExtendedError( 0 );
''' + picker[picker.index('+    if (ok) cc->rgbResult'):picker.index('+    TRACE( "-> %d, %06lx')].replace('poll.color', 'request.color') + '''+    *ret = ok;
+    return TRUE;
+}
'''
    return make + color + picker + header
