# SPDX-License-Identifier: LGPL-2.1-or-later
"""Adapt 0103 alerts and static controls and 0111 tabs to the Obelisk PE interface."""
from hashlib import sha256
from pathlib import Path
import re

# Keep the two original PE-only header paths. The driver export runs *after*
# the shared series and requires that dlls/wineobelisk.drv not exist yet.
LAYOUT = 'dlls/winemac.drv/maclook.h'
CLIENT = 'dlls/winemac.drv/maclook_client.h'
FILES = {
    '0103': ('dlls/comctl32/progress.c', 'dlls/user32/button.c', 'dlls/user32/msgbox.c',
             'dlls/uxtheme/Makefile.in', 'dlls/uxtheme/draw.c', 'dlls/uxtheme/macdraw.c',
             'dlls/uxtheme/property.c', 'dlls/uxtheme/scrollbar.c', 'dlls/uxtheme/system.c',
             'dlls/uxtheme/uxthemedll.h', LAYOUT, CLIENT),
    '0111': ('dlls/comctl32/tab.c', 'dlls/uxtheme/macdraw.c', LAYOUT),
}
# The control IDs, pixel format and field offsets must match the host adapter.
REVIEWED = {
    '0103': '99da5ecb2a3d2ef4384a18e3250076bdb7104b3c2cc0d013ebc67bffffba7d25',
    '0111': '6eec242697c1c5e631188ca174659306740f335cc91c219d36ceb7268bab2537',
}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def _alert(diff):
    def replace(old, new):
        nonlocal diff
        if diff.count(old) != 1:
            raise ValueError(f'unexpected message box source at {old!r}')
        diff = diff.replace(old, new)

    def section(start, end, body):
        if diff.count(start) != 1 or diff.count(end) != 1:
            raise ValueError(f'unexpected message box boundary at {start!r}')
        i = diff.index(start)
        replace(diff[i:diff.index(end, i)], body)

    replace('#include "../winemac.drv/maclook_client.h"', '#include "../wineobelisk.drv/unixlib.h"')
    section('+ * icon of the program\'s own', '+ */\n+\n+/* How often',
            '+ * icon of its own uses the normal Wine dialog, as does an unavailable host.\n')
    section('+    struct macdrv_alert_begin_params begin', '+    int ids[', '''+    struct obeliskdrv_alert_submit submit = {0};
+    struct obeliskdrv_progress_params *args = &submit.args;
+    struct macdrv_alert_request *request = &submit.request;
+    unixlib_handle_t handle = 0;
+    HMODULE module;
''')
    replace('+    if (maclook_env_off( L"FINEWINE_NATIVE_MESSAGE_BOXES" )) return -1;\n', '')
    replace('+    if (!(handle = maclook_driver( TRUE ))) return -1;', '''+    /* A message box may be the first UI in a process. Load only the user's
+     * selected display driver through the desktop, never a second driver. */
+    GetDesktopWindow();
+    if (!(module = GetModuleHandleW( L"wineobelisk.drv" )) ||
+        NtQueryVirtualMemory( GetCurrentProcess(), module, MemoryWineLoadUnixLib,
+                              &handle, sizeof(handle), NULL ) || !handle) return -1;''')
    replace('+    size = sizeof(*request);', '''+    if ((title && lstrlenW( title ) > 2048) || (text && lstrlenW( text ) > 2048)) goto done;
+    size = sizeof(*request);''')
    replace('+        if (!label_lens[i]) labels[i] = NULL;', '+        if (!label_lens[i]) goto done;')
    replace('+    if (!(request = HeapAlloc( GetProcessHeap(), HEAP_ZERO_MEMORY, size ))) goto done;',
            '+    if (size > sizeof(*request) + sizeof(submit.strings)) goto done;')
    section('+    begin.request = ', '+    /* as the dialog would:', '''+    args->op = FW_WSD_ALERT_BEGIN;
+    if (__wine_unix_call( handle, obeliskdrv_unix_func_progress, args ) || !args->token) goto done;
+
''')
    replace('+    poll.handle = begin.handle;', '+    args->op = OBELISK_PROGRESS_POLL;')
    section('+        if (__wine_unix_call( handle, MACDRV_UNIX_ALERT_POLL', '+        NtUserMsgWaitForMultipleObjectsEx', '''+        if (__wine_unix_call( handle, obeliskdrv_unix_func_progress, args ) || args->status != FW_ALERT_SHOWN) break;
+
''')
    section('+    end.handle = begin.handle;', '+    if (disabled)', '''+    /* Only a button event is an answer. Losing the connection or quitting
+     * must never silently select the default (possibly destructive) action. */
+    ret = args->status >= FW_ALERT_ANSWERED && args->status - FW_ALERT_ANSWERED < count ?
+          order[args->status - FW_ALERT_ANSWERED] : 0;
+    args->op = FW_WSD_ALERT_END;
+    __wine_unix_call( handle, obeliskdrv_unix_func_progress, args );
+
''')
    section('+    if (poll.status == MACDRV_ALERT_ANSWERED', '+done:\n', '')
    return diff


def _layout(diff):
    # unixlib.h already includes finewine-alert.h. No second alert layout or
    # fixed winemac Unix-call numbers. 0111 adds the three kinds and edge bits.
    return (diff[:diff.index('+/*\n')] + '+/* SPDX-License-Identifier: LGPL-2.1-or-later */\n'
            + diff[diff.index('+#ifndef __WINE_MACDRV_MACLOOK_H'):diff.index('+/* The numbers of the calls')]
            + diff[diff.index('+#define MACDRV_CONTROL_PUSH_BUTTON'):])


def _client(diff):
    diff = diff.replace("finds winemac.drv's", "finds wineobelisk.drv's")
    diff = diff.replace('+#include "wine/unixlib.h"\n+#include "maclook.h"', '''+#include "../wineobelisk.drv/unixlib.h"
+#include "maclook.h"
+
+C_ASSERT( sizeof(struct macdrv_draw_control_params) == 32 );
+static const char fw_controls_pe_marker[] __attribute__((used)) = "FineWine.Controls.PE.v1";''')
    diff = diff[:diff.index('+static int maclook_state;')] + diff[diff.index('+/* Whether an environment variable'):]
    diff = diff[:diff.index('+/* winemac.so')] + diff[diff.index('+/* Whether controls are drawn'):]
    diff = diff.replace('+    return maclook_controls_wanted() && maclook_driver( FALSE );', '''+    HMODULE module;
+    unixlib_handle_t handle = 0;
+
+    /* The driver can arrive after uxtheme. Never load a second driver, and
+     * never cache a negative result from an early or unavailable display. */
+    if (!maclook_controls_wanted()) return FALSE;
+    if (maclook_handle) return TRUE;
+    if (!(module = GetModuleHandleW( L"wineobelisk.drv" )) ||
+        NtQueryVirtualMemory( GetCurrentProcess(), module, MemoryWineLoadUnixLib,
+                              &handle, sizeof(handle), NULL ) || !handle ||
+        __wine_unix_call( handle, obeliskdrv_unix_func_control, NULL )) return FALSE;
+    maclook_handle = handle;
+    return TRUE;''')
    return diff.replace('MACDRV_UNIX_DRAW_CONTROL', 'obeliskdrv_unix_func_control')


def _macdraw(diff):
    diff = diff[:diff.index('+/* Whether the theme is on')] + diff[diff.index('+BOOL UXTHEME_MacThemeForced'):]
    diff = diff.replace('+    return maclook_controls_wanted();', '+    return maclook_controls_enabled();')
    return diff.replace('''+    if (!maclook_controls_wanted() || !maclook_is_dark()) return TRUE;
+    if (!maclook_driver( FALSE )) return TRUE;''',
                        '+    if (!maclook_controls_enabled() || !maclook_is_dark()) return TRUE;')


def _theme(diff):
    # 0103 forces the theme during DllMain, when Obelisk may not be loaded.
    # Delay until a real theme query, never load a driver, and use Wine's
    # process-local metrics path, not UXTHEME_SetActiveTheme's registry writes.
    return diff[:diff.index('@@ -167,')] + r'''@@ -536,6 +536,33 @@
+static void try_mac_theme(void)
+{
+    static const WCHAR aero[] = L"\\resources\\themes\\aero\\aero.msstyles";
+    static LONG attempted;
+    PTHEME_FILE pt;
+
+    if (bThemeActive || !UXTHEME_MacThemeForced() || InterlockedCompareExchange(&attempted, 1, 0)) return;
+    if (!szCurrentTheme[0])
+    {
+        UINT len = GetWindowsDirectoryW(szCurrentTheme, ARRAY_SIZE(szCurrentTheme));
+        if (!len || len > ARRAY_SIZE(szCurrentTheme) - ARRAY_SIZE(aero)) return;
+        lstrcatW(szCurrentTheme, aero);
+        szCurrentColor[0] = szCurrentSize[0] = 0;
+    }
+    if (FAILED(MSSTYLES_OpenThemeFile(szCurrentTheme, szCurrentColor[0] ? szCurrentColor : NULL,
+                                      szCurrentSize[0] ? szCurrentSize : NULL, &pt))) return;
+    lstrcpynW(szCurrentColor, pt->pszSelectedColor, ARRAY_SIZE(szCurrentColor));
+    lstrcpynW(szCurrentSize, pt->pszSelectedSize, ARRAY_SIZE(szCurrentSize));
+    bThemeActive = SUCCEEDED(MSSTYLES_SetActiveTheme(pt, FALSE));
+    MSSTYLES_CloseThemeFile(pt);
+}
+
 /***********************************************************************
  *      IsThemeActive                                       (UXTHEME.@)
  */
 BOOL WINAPI IsThemeActive(void)
 {
+    try_mac_theme();
     TRACE("\n");
@@ -631,6 +658,7 @@ static HTHEME open_theme_data(HWND hwnd, LPCWSTR pszClassList, DWORD flags, UINT dpi)
     if(flags)
         FIXME("unhandled flags: %lx\n", flags);
''' ' \n' r'''+    try_mac_theme();
     if(bThemeActive)
     {
         pszAppName = UXTHEME_GetWindowProperty(hwnd, atSubAppName, szAppBuff, ARRAY_SIZE(szAppBuff));
''' + diff[diff.index('@@ -639,'):]


def adapt(path: Path):
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected the shared alert/control patch')
    number = path.name[:4]
    source = path.read_bytes()
    if sha256(source).hexdigest() != REVIEWED[number]:
        raise ValueError(f'unreviewed alert/control patch: {path.name}')
    parts = re.split(r'(?m)(?=^diff --git )', source.decode())
    transforms = {'dlls/user32/msgbox.c': _alert, 'dlls/uxtheme/macdraw.c': _macdraw,
                  'dlls/uxtheme/system.c': _theme, LAYOUT: _layout, CLIENT: _client}
    selected = []
    for file in FILES[number]:
        block, = [part for part in parts if part.startswith(f'diff --git a/{file} b/{file}\n')]
        if number == '0103' and file in transforms:
            block = transforms[file](block)
        selected.append(block)
    return ''.join(selected)
