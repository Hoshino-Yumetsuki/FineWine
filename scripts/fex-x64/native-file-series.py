# SPDX-License-Identifier: LGPL-2.1-or-later
"""Use Wine 0056's Win32/COM file pickers with the Obelisk driver."""
from pathlib import Path
import re


FILES = {'0056': ('dlls/comdlg32/Makefile.in', 'dlls/comdlg32/comdlg32.spec', 'dlls/comdlg32/filedlg.c',
                  'dlls/comdlg32/itemdlg.c', 'dlls/comdlg32/macpanel.c', 'dlls/comdlg32/macpanel.h',
                  'dlls/shell32/brsfolder.c', 'dlls/winemac.drv/filepanel.h')}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def adapt(path: Path):
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected shared file-panel patch 0056')
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())
    diff = ''
    for file in FILES['0056']:
        hits = [part for part in parts if part.startswith(f'diff --git a/{file} b/{file}\n')]
        if len(hits) != 1 or hits[0].count(f'+++ b/{file}\n') != 1:
            raise ValueError(f'unexpected 0056 diff for {file}')
        diff += hits[0]

    def replace(old, new, count=1):
        nonlocal diff
        if diff.count(old) != count:
            raise ValueError(f'unexpected 0056 source at {old!r}')
        diff = diff.replace(old, new)

    def section(start, end, body):
        if diff.count(start) != 1 or diff.count(end) != 1:
            raise ValueError(f'unexpected 0056 boundary at {start!r}')
        i = diff.index(start)
        replace(diff[i:diff.index(end, i)], body)

    replace('GetModuleHandleW( L"winemac.drv" )', 'GetModuleHandleW( L"wineobelisk.drv" )', 3)
    replace('+#include "macpanel.h"\n+\n+WINE_DEFAULT_DEBUG_CHANNEL(commdlg);',
            '+#include "macpanel.h"\n+#include "../wineobelisk.drv/unixlib.h"\n+\n+WINE_DEFAULT_DEBUG_CHANNEL(commdlg);')
    section('+    WCHAR value[8];', '+    return get_macdrv_handle() != 0;', '')
    replace('+ * one, when FINEWINE_NATIVE_FILE_DIALOGS is 0, or when the driver cannot show a panel (a game',
            '+ * one, or when the driver cannot show a panel (a game')
    section('+/* Whether file dialogs are the Mac\'s', '+extern BOOL WINAPI __wine_mac_file_panel_enabled',
            '+/* Ask only the active Wine driver. A refused request falls back to Wine. */\n')
    # The wire cap is checked before copying any data, including filter pairs.
    # Limit each string and the filter count before computing the aggregate size.
    replace('+    size = sizeof(*request) + panel->filter_count * sizeof(*filters);', '''+    if (panel->filter_count > 128) return NULL;
+    size = sizeof(*request) + panel->filter_count * sizeof(*filters);''')
    replace('+    return (str && str[0]) ? (lstrlenW( str ) + 1) * sizeof(WCHAR) : 0;', '''+    if (!str || !str[0]) return 0;
+    return (1 + min( lstrlenW( str ), 2048 )) * sizeof(WCHAR);''')
    replace('+    if (!(request = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, size ))) return NULL;', '''+    if (size > OBELISK_FILE_BYTES) return NULL;
+    if (!(request = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, size ))) return NULL;''')
    section('+    struct macdrv_file_panel_begin_params begin', '+    struct macdrv_file_panel_request *request;\n+    unixlib_handle_t handle;',
            '+    struct obeliskdrv_file_call call = {0};\n')
    replace('+    char *buffer = NULL;\n', '')
    section('+    begin.request = (ULONG_PTR)request;', '+    /* As a modal dialog does:', '''+    call.op = FW_WSD_FILE_BEGIN;
+    call.size = request->size;
+    memcpy( call.bytes, request, request->size );
+    HeapFree( GetProcessHeap(), 0, request );
+    if (__wine_unix_call( handle, obeliskdrv_unix_func_file, &call ) || !call.token) return E_NOTIMPL;
+
''')
    replace('+    poll.handle = begin.handle;', '+    call.op = OBELISK_FILE_POLL;')
    section('+        if (__wine_unix_call( handle, MACDRV_UNIX_FILE_PANEL_POLL, &poll )) poll.status', '+        if (panel->abort && *panel->abort)', '''+        if (__wine_unix_call( handle, obeliskdrv_unix_func_file, &call )) call.status = FW_FILE_CANCELLED;
+        if (call.status != FW_FILE_SHOWN) break;
''')
    section('+    if (poll.status == MACDRV_FILE_PANEL_CHOSEN && poll.needed &&', '+    if (disabled) EnableWindow(', '''+    call.op = FW_WSD_FILE_END;
+    __wine_unix_call( handle, obeliskdrv_unix_func_file, &call );
+
''')
    replace('poll.status = MACDRV_FILE_PANEL_CANCELLED;', 'call.status = FW_FILE_CANCELLED;', 2)
    replace('+    if (poll.status == MACDRV_FILE_PANEL_CHOSEN && buffer)', '+    if (call.status == FW_FILE_CHOSEN && call.size)')
    replace('+        *paths = dos_paths( buffer, count );', '+        *paths = dos_paths( call.bytes, count );')
    replace('+            *filter = poll.filter;', '+            *filter = call.filter;')
    replace('+    HeapFree( GetProcessHeap(), 0, buffer );\n', '')
    # Do not emit a selected path to the launcher log, even with tracing enabled.
    section('+    TRACE( "-> %#lx, %u paths, first ', '+    return hr;\n+}\ndiff --git a/dlls/comdlg32/macpanel.h', '')
    return diff
