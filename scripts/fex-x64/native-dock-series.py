# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project 0108's two progress methods and SetOverlayIcon onto Obelisk.

Keep the original 64-bit calculation and HRESULTs. Obelisk owns the state
for each live HWND and WSD chooses between windows on different connections.
The guest user driver reads HICON pixels synchronously with its existing tray helper.
"""
from hashlib import sha256
from pathlib import Path
import re


FILES = {'0108': ('dlls/explorerframe/taskbarlist.c',)}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def adapt(path: Path):
    """File-scoped diff for shared-wine.py's git apply --recount."""
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected the shared Dock patch 0108')
    name, = FILES['0108']
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())
    hits = [p for p in parts if p.startswith(f'diff --git a/{name} b/{name}\n')]
    if len(hits) != 1 or sha256(hits[0].encode()).hexdigest() != \
            '0aa5e107f618170ccfd280b0eb51342699f589bc63e6a88d576277a6fa762c3c':
        raise ValueError('review changed or ambiguous Wine 0108 taskbar client')
    source = hits[0]
    start = source.index('+/*\n')
    end = source.index(' #define WM_WINE_DELETE_TAB')
    overlay = source.index('@@ -228,')
    client = r'''+#include "../wineobelisk.drv/unixlib.h"
+
+static const char fw_dock_pe_marker[] __attribute__((used)) = "FineWine.Dock.PE.v1";
+
+/* A child may not report progress on behalf of its root. GA_PARENT also
+ * excludes message-only windows. Do not load an unselected user driver. */
+static void update_dock_progress( HWND hwnd, UINT op, UINT data )
+{
+    struct obeliskdrv_dock_call call;
+    unixlib_handle_t handle = 0;
+    HMODULE module;
+    DWORD pid;
+
+    if (!hwnd || !GetWindowThreadProcessId( hwnd, &pid ) || pid != GetCurrentProcessId() ||
+        (GetWindowLongW( hwnd, GWL_STYLE ) & WS_CHILD) || GetAncestor( hwnd, GA_ROOT ) != hwnd ||
+        GetAncestor( hwnd, GA_PARENT ) != GetDesktopWindow()) return;
+    if (op == OBELISK_DOCK_STATE && data != TBPF_NOPROGRESS && data != TBPF_INDETERMINATE &&
+        data != TBPF_NORMAL && data != TBPF_ERROR && data != TBPF_PAUSED) return;
+    if (!(module = GetModuleHandleW( L"wineobelisk.drv" )) ||
+        NtQueryVirtualMemory( GetCurrentProcess(), module, MemoryWineLoadUnixLib,
+                              &handle, sizeof(handle), NULL ) || !handle) return;
+    call.owner = HandleToUlong( hwnd );
+    call.op = op;
+    call.data = data;
+    if (!__wine_unix_call( handle, obeliskdrv_unix_func_dock, &call ))
+        TRACE( "%s owner %#x op %u data %u\n", fw_dock_pe_marker, call.owner, op, data );
+}
+
'''
    result = source[:start] + client + source[end:overlay]
    # Keep HICON on the guest side; only its pixels cross the WSD connection.
    result += source[overlay:source.index('+    struct macdrv_dock_overlay_params', overlay)] + r'''+    static const char marker[] __attribute__((used)) = "FineWine.Shell.PE.v1";
+    struct obeliskdrv_badge_call call = { HandleToUlong( hwnd ), HandleToUlong( hIcon ) };
+    unixlib_handle_t handle = 0;
+    HMODULE module;
+    DWORD pid;
+
+    if (hwnd && GetWindowThreadProcessId( hwnd, &pid ) && pid == GetCurrentProcessId() &&
+        !(GetWindowLongW( hwnd, GWL_STYLE ) & WS_CHILD) && GetAncestor( hwnd, GA_ROOT ) == hwnd &&
+        GetAncestor( hwnd, GA_PARENT ) == GetDesktopWindow() &&
+        (module = GetModuleHandleW( L"wineobelisk.drv" )) &&
+        !NtQueryVirtualMemory( GetCurrentProcess(), module, MemoryWineLoadUnixLib, &handle, sizeof(handle), NULL ) &&
+        handle && !__wine_unix_call( handle, obeliskdrv_unix_func_badge, &call ))
+        TRACE( "%s owner %#x\n", marker, call.owner );

     return S_OK;
 }

'''
    return result.replace('hwnd, FALSE, 0, TRUE, value', 'hwnd, OBELISK_DOCK_VALUE, value').replace(
        'hwnd, TRUE, tbpFlags, FALSE, 0', 'hwnd, OBELISK_DOCK_STATE, tbpFlags')
