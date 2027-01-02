# SPDX-License-Identifier: LGPL-2.1-or-later
"""Adapt 0103/0111 controls and Wine's own 0132–0136 dialogs to Obelisk."""
from hashlib import sha256
from pathlib import Path
import re
import runpy

# Keep the two original PE-only header paths. The driver export runs *after*
# the shared series and requires that dlls/wineobelisk.drv not exist yet.
LAYOUT = 'dlls/winemac.drv/maclook.h'
CLIENT = 'dlls/winemac.drv/maclook_client.h'
# Keep the dialog helpers separate: the static controls don't need the
# progress client, and appwiz/wineboot don't need the GDI control renderer.
DIALOGS = 'dlls/winemac.drv/maclook_alert.h'
ADDONS = 'dlls/appwiz.cpl/addons.c'
FILES = {
    '0103': ('dlls/comctl32/progress.c', 'dlls/user32/button.c', 'dlls/user32/msgbox.c',
             'dlls/uxtheme/Makefile.in', 'dlls/uxtheme/draw.c', 'dlls/uxtheme/macdraw.c',
             'dlls/uxtheme/property.c', 'dlls/uxtheme/scrollbar.c', 'dlls/uxtheme/system.c',
             'dlls/uxtheme/uxthemedll.h', LAYOUT, CLIENT),
    '0111': ('dlls/comctl32/tab.c', 'dlls/uxtheme/macdraw.c', LAYOUT),
    '0132': ('dlls/shell32/shlfileop.c', DIALOGS),
    '0133': (ADDONS, DIALOGS),
    '0134': ('programs/winedbg/crashdlg.c',),
    '0135': ('dlls/shell32/shell32_main.c',),
    '0136': (ADDONS, DIALOGS, 'programs/wineboot/shutdown.c'),
}
# The control IDs, pixel format and field offsets must match the host adapter.
REVIEWED = {
    '0103': '99da5ecb2a3d2ef4384a18e3250076bdb7104b3c2cc0d013ebc67bffffba7d25',
    '0111': '6eec242697c1c5e631188ca174659306740f335cc91c219d36ceb7268bab2537',
    '0132': 'df061c7113cd3f10295786e6372497c8955b0e298f27a05e8118b82ddba22918',
    '0133': 'e2a26c203adf16192734ebdec8701ec627bb8315cbcf50bc9d073a4adb19f2e5',
    '0134': '00744bb4e3cd402e4b7e020b783f8b98efec6b745415748bc2b11a3dde7eb0b6',
    '0135': '83e3ec95f88c969288f19977248865f01c3f3ed3dd993560508c29ad816dce80',
    '0136': '7b3014b3cd44bfdfe8e81fbb36c8f0c4ef5c115a07378d84d0dc288c5d82b991',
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


def _dialog_transport(path):
    # 0109 already belongs to native-picker-series. Share its PE model and
    # message pump, not its larger alert ABI (icons, radios, help, etc.).
    source, = path.parent.glob('0109-*.patch')
    if source.is_symlink() or not source.is_file() or sha256(source.read_bytes()).hexdigest() != \
            '3fb5441940c1f113dccf7742946c4511d4c1a97c3f93df737973a5be38074f9f':
        raise ValueError('review changed Wine 0109 alert client')
    diff = source.read_text().split('+++ b/' + CLIENT + '\n', 1)[1].split('diff --git ', 1)[0]

    def between(first, after):
        start = diff.index(first)
        return diff[start:diff.index(after, start)]

    model = (between('+struct maclook_alert\n', '+    HICON custom_icon;') +
             between('+    UINT button_count;', '+    UINT radio_count;'))
    dispatch = between('+        MsgWaitForMultipleObjectsEx(', '+        if (quit)\n')
    dispatch = dispatch.replace('MsgWaitForMultipleObjectsEx(', 'if (MsgWaitForMultipleObjectsEx(').replace(
        'MWMO_INPUTAVAILABLE );', 'MWMO_INPUTAVAILABLE ) == WAIT_FAILED) break;')
    restore = between('+    if (disabled) EnableWindow', '+}\n')
    return '''+/* SPDX-License-Identifier: LGPL-2.1-or-later */
+#ifndef __WINE_MACLOOK_ALERT_H
+#define __WINE_MACLOOK_ALERT_H
+
+#include "../wineobelisk.drv/progress_client.h"
+
''' + model + '''+};
+
+struct maclook_alert_result { int button; };
+enum { MACLOOK_ALERT_CHARS = ARRAY_SIZE(((struct obeliskdrv_alert_submit *)0)->strings) };
+
+/* Same ordered, terminated UTF-16 fields as 0103. Never truncate a
+ * translated label or a filename to fit the inline Obelisk request. */
+static inline UINT maclook_alert_put( struct obeliskdrv_alert_submit *msg, const WCHAR *s )
+{
+    UINT pos = msg->request.size, i = (pos - sizeof(msg->request)) / sizeof(WCHAR);
+
+    if (!s || !*s) return 0;
+    do
+    {
+        if (i == ARRAY_SIZE(msg->strings)) return 0;
+        msg->strings[i++] = *s;
+    } while (*s++);
+    msg->request.size = sizeof(msg->request) + i * sizeof(WCHAR);
+    return pos;
+}
+
+static inline ULONGLONG maclook_begin_alert( const struct maclook_alert *a )
+{
+    struct obeliskdrv_alert_submit msg = { 0 };
+    struct macdrv_alert_request *r = &msg.request;
+    UINT i;
+
+    if (!a->button_count || a->button_count > ARRAY_SIZE(r->buttons) ||
+        a->cancel_button >= a->button_count || a->icon > MACDRV_ALERT_ICON_QUESTION) return 0;
+    r->size = sizeof(*r);
+    r->owner = HandleToUlong( a->owner );
+    r->icon = a->icon;
+    r->button_count = a->button_count;
+    r->cancel_button = a->cancel_button;
+    if (!(r->title = maclook_alert_put( &msg, a->title ))) return 0;
+    if (!(r->text = maclook_alert_put( &msg, a->text ))) return 0;
+    for (i = 0; i < r->button_count; ++i)
+        if (!(r->buttons[i] = maclook_alert_put( &msg, a->buttons[i] ))) return 0;
+    msg.args.op = FW_WSD_ALERT_BEGIN;
+    return progress_call( &msg.args ) ? msg.args.token : 0;
+}
+
+/* FALSE only while SHOWN. Failure after BEGIN is cancellation, not a
+ * second prompt and never the first (potentially destructive) button. */
+static inline BOOL maclook_alert_answered( ULONGLONG token, UINT count, struct maclook_alert_result *result )
+{
+    struct obeliskdrv_progress_params args = { token, OBELISK_PROGRESS_POLL };
+
+    result->button = -1;
+    if (!progress_call( &args )) return TRUE;
+    if (args.status == FW_ALERT_SHOWN) return FALSE;
+    if (args.status >= FW_ALERT_ANSWERED && args.status - FW_ALERT_ANSWERED < count)
+        result->button = args.status - FW_ALERT_ANSWERED;
+    return TRUE;
+}
+
+static inline void maclook_end_alert( ULONGLONG token )
+{
+    struct obeliskdrv_progress_params args = { token, FW_WSD_ALERT_END };
+    progress_call( &args );
+}
+
+static inline BOOL maclook_run_alert( struct maclook_alert *a, struct maclook_alert_result *result )
+{
+    HWND owner = a->owner;
+    ULONGLONG token;
+    BOOL disabled = FALSE, quit = FALSE;
+    WPARAM quit_code = 0;
+
+    if (owner && !(owner = GetAncestor( owner, GA_ROOT ))) return FALSE;
+    a->owner = owner;
+    if (!(token = maclook_begin_alert( a ))) return FALSE;
+    if (owner && IsWindowEnabled( owner ))
+    {
+        EnableWindow( owner, FALSE );
+        disabled = TRUE;
+    }
+    while (!maclook_alert_answered( token, a->button_count, result ))
+    {
+        MSG msg;
+
''' + dispatch + '''+        if (quit) break;
+    }
+    maclook_end_alert( token );
''' + restore + '''+    return TRUE;
+}
+
'''


def _dialog_header(path, diff):
    number = path.name[:4]
    if number == '0132':
        helpers = diff[diff.index('+/* ---------- the texts'):diff.index(' #endif /*')]
        # Reject possibly truncated short labels. Long explanatory text is
        # read separately by 0133, not through the 64-WCHAR label array.
        helpers = helpers.replace('+    return TRUE;', '''+    for (i = 0; i < count; ++i)
+        if (!texts[i][0] || lstrlenW( texts[i] ) == ARRAY_SIZE(texts[i]) - 1) return FALSE;
+    return TRUE;''')
        return (f'diff --git a/{DIALOGS} b/{DIALOGS}\nnew file mode 100644\n--- /dev/null\n+++ b/{DIALOGS}\n'
                '@@ -0,0 +1,1 @@\n' + _dialog_transport(path) + helpers + '+#endif /* __WINE_MACLOOK_ALERT_H */\n')
    diff = diff.replace(CLIENT, DIALOGS).replace('__WINE_MACDRV_MACLOOK_CLIENT_H', '__WINE_MACLOOK_ALERT_H')
    if number == '0136':
        # Keep the caption sentinel hunks. BEGIN/POLL/END are already above.
        return diff[:diff.index('@@ -354,')] + diff[diff.index('@@ -627,'):]
    return diff.replace('in memory to free()', 'in memory to HeapFree()').replace('''+    len = GetWindowTextLengthW( GetDlgItem( hwnd, id ) ) + 1;
+    if ((text = HeapAlloc( GetProcessHeap(), 0, len * sizeof(WCHAR) ))) GetDlgItemTextW( hwnd, id, text, len );''', '''+    len = GetWindowTextLengthW( GetDlgItem( hwnd, id ) );
+    if (len > 0 && len < MACLOOK_ALERT_CHARS &&
+        (text = HeapAlloc( GetProcessHeap(), 0, (len + 1) * sizeof(WCHAR) )) &&
+        GetDlgItemTextW( hwnd, id, text, len + 1 ) != len)
+    {
+        HeapFree( GetProcessHeap(), 0, text );
+        text = NULL;
+    }''')


def _installer(path, diff):
    # Reuse the very same 0130 panel client as wineboot. No bitmap or GDI
    # import, no automation of an installer or of a third-party dialog.
    progress = runpy.run_path(str(Path(__file__).with_name('native-progress-series.py')))
    client = progress['_client'](path)
    diff = diff.replace('+#include "../winemac.drv/maclook_alert.h"\n',
                        '+#include "../winemac.drv/maclook_alert.h"\n+\n' + client)
    diff = diff.replace('!maclook_progress_wanted() || !maclook_driver(TRUE)', '''!maclook_progress_wanted() ||
+        (addon->dialog_template != MAKEINTRESOURCEW(ID_DWL_MONO_DIALOG) &&
+         addon->dialog_template != MAKEINTRESOURCEW(ID_DWL_GECKO_DIALOG))''')
    # Only this particular dialog may start a download after the explicit
    # Install response. A failed BEGIN opens the ordinary, idle installer.
    diff = diff.replace('+static BOOL native_dialog;\n', '').replace('if (native_dialog)', 'if (lParam)')
    diff = diff.replace('+            else native_dialog = FALSE;\n', '')
    diff = diff.replace('''+        BOOL install = TRUE;
+
+        native_dialog = ask_with_alert(&install);
+        if (install) DialogBoxW(hInst, addon->dialog_template, 0, installer_proc);
+        native_dialog = FALSE;''', '''+        BOOL install = FALSE;
+
+        if (!ask_with_alert(&install) || install)
+            DialogBoxParamW(hInst, addon->dialog_template, 0, installer_proc, install);''')
    diff = diff.replace('''+            LoadStringW(hInst, IDS_DOWNLOADING, text, ARRAY_SIZE(text));
+            GetDlgItemTextW(hwnd, IDCANCEL, cancel, ARRAY_SIZE(cancel));''', '''+            if (!LoadStringW(hInst, IDS_DOWNLOADING, text, ARRAY_SIZE(text)) ||
+                !GetDlgItemTextW(hwnd, IDCANCEL, cancel, ARRAY_SIZE(cancel))) return TRUE;''')
    diff = diff.replace('+static void update_panel(', '''+static void close_panel(HWND hwnd)
+{
+    KillTimer(hwnd, 1);
+    maclook_progress_end(panel);
+    panel = 0;
+}
+
+static void update_panel(''')
    start = diff.index('+    if(panel && ulProgressMax)')
    diff = diff[:start] + '+    if (ulProgressMax) update_panel(NULL, ulProgress, ulProgressMax, TRUE);\n' + \
        diff[diff.index(' \n     return S_OK;', start):]
    diff = diff.replace('maclook_progress_update(panel, &p);', '''if (!maclook_progress_send(panel, &p))
+    {
+        close_panel(install_dialog);
+        ShowWindow(install_dialog, SW_SHOWNORMAL);
+    }''')
    diff = diff.replace('''+                SetTimer(hwnd, 1, 100, NULL);
+                PostMessageW(hwnd, WM_COMMAND, ID_DWL_INSTALL, 0);''', '''+                if (!SetTimer(hwnd, 1, 100, NULL) || !PostMessageW(hwnd, WM_COMMAND, ID_DWL_INSTALL, 0))
+                    close_panel(hwnd);''')
    diff = diff.replace('''+        if (panel && IsWindowEnabled(GetDlgItem(hwnd, IDCANCEL)) && maclook_progress_cancelled(panel))
+            SendMessageW(hwnd, WM_COMMAND, IDCANCEL, 0);''', '''+        if (wParam == 1 && panel)
+        {
+            UINT status = maclook_progress_status(panel);
+            if (status == FW_PROGRESS_FAILED)
+            {
+                close_panel(hwnd);
+                ShowWindow(hwnd, SW_SHOWNORMAL);
+            }
+            else if (status == FW_PROGRESS_CANCELLED && IsWindowEnabled(GetDlgItem(hwnd, IDCANCEL)))
+                SendMessageW(hwnd, WM_COMMAND, IDCANCEL, 0);
+        }''')
    return diff.replace('''+        if (panel)
+        {
+            KillTimer(hwnd, 1);
+            maclook_progress_end(panel);
+            panel = 0;
+        }''', '+        if (panel) close_panel(hwnd);')


def _builtin(path, file, diff):
    number = path.name[:4]
    if file == DIALOGS:
        return _dialog_header(path, diff)
    diff = diff.replace('winemac.drv/maclook_client.h', 'winemac.drv/maclook_alert.h')
    diff = diff.replace('+    alert.radio_default = ~0u;\n', '')
    # The hidden template loads Wine's selected driver; progress_call probes
    # that driver, and only it. No winemac environment or test answers.
    diff = diff.replace('FINEWINE_NATIVE_MESSAGE_BOXES=0 shows', 'On refusal Wine shows')
    diff = diff.replace('+    if (maclook_env_off(L"FINEWINE_NATIVE_MESSAGE_BOXES") || !maclook_driver(TRUE)) return -1;\n', '')
    if file == ADDONS:
        # Read the full SysLink body separately; also project the 0136 context.
        diff = diff.replace('ID_DWL_STATUS, ID_DWL_INSTALL, IDCANCEL', 'ID_DWL_INSTALL, IDCANCEL')
        diff = diff.replace('= texts[2];', '= texts[1];').replace('= texts[3];', '= texts[2];')
        return _installer(path, diff) if number == '0133' else diff
    if number == '0132':
        return (diff.replace('confirm_alert(HWND hWnd, LPWSTR lpszText,',
                             'confirm_alert(HWND hWnd, LPCWSTR caption, LPCWSTR lpszText,')
                .replace('confirm_alert(hWnd, lpszText,', 'confirm_alert(hWnd, lpszCaption, lpszText,')
                .replace('+    alert.title = lpszText;', '+    alert.title = caption;\n+    alert.text = lpszText;'))
    if number == '0134':
        diff = diff.replace('+#include "winternl.h"', '+#include <stdio.h>')
        diff = diff.replace('wsprintfW(title, format, g_ProgramName);',
                            'if (swprintf(title, len, format, g_ProgramName) < 0) title[0] = 0;')
        return diff.replace('''+    len = maclook_run_alert(&alert, &result) ? (result.button == 1 ? ID_DETAILS : IDOK) : -1;''', '''+    len = -1;
+    if (maclook_run_alert(&alert, &result))
+        len = result.button == 1 ? ID_DETAILS : result.button == 0 ? IDOK : IDCANCEL;''')
    if number == '0135':
        # Obelisk has no custom bitmap payload. Preserve Wine's original
        # dialog in that case, including the caller-provided icon.
        diff = diff[:diff.index('+/* FineWine')] + diff[diff.index('+static BOOL about_alert'):]
        diff = diff.replace('+    if (maclook_env_off( L"FINEWINE_NATIVE_MESSAGE_BOXES" ) || !maclook_driver( TRUE )) return FALSE;',
                            '''+    if (hIcon || !szApp || !*szApp ||
+        (szOtherStuff && lstrlenW( szOtherStuff ) >= MACLOOK_ALERT_CHARS)) return FALSE;''')
        diff = diff.replace('+    alert.custom_icon = hIcon;\n', '').replace('szApp ? szApp : L""', 'szApp')
        diff = diff.replace('''+    if (wine_get_build_id)
+        MultiByteToWideChar( CP_UTF8, 0, wine_get_build_id(), -1, version, ARRAY_SIZE(version) );''', '''+    if (!wine_get_build_id || !MultiByteToWideChar( CP_UTF8, 0, wine_get_build_id(), -1, version,
+                                                    ARRAY_SIZE(version) )) return FALSE;''')
        return diff.replace('''+    if (version[0]) swprintf( text + lstrlenW( text ), len - lstrlenW( text ), texts[2], version );''', '''+    if (swprintf( text + lstrlenW( text ), len - lstrlenW( text ), texts[2], version ) < 0)
+    {
+        free( text );
+        return FALSE;
+    }''')
    return _shutdown(diff)


def _shutdown(diff):
    # IDD_ENDTASK is a DIALOG (16-bit control IDs), not DIALOGEX. Its
    # IDC_STATIC (-1) is stored as 0xffff, distinct from MACLOOK_CAPTION.
    diff = diff.replace('+    if (!maclook_driver( TRUE )) return;\n', '')
    diff = diff.replace('MACLOOK_CAPTION, IDC_STATIC, IDOK', 'MACLOOK_CAPTION, IDOK')
    diff = diff.replace('IDD_ENDTASK), IDC_STATIC', 'IDD_ENDTASK), (WORD)IDC_STATIC')
    diff = diff.replace('= texts[2];', '= texts[1];').replace('= texts[3];', '= texts[2];')
    diff = diff.replace('''+    if ((data->alert = maclook_begin_alert( &alert ))) SetTimer( hwnd, 1, 100, NULL );''', '''+    if ((data->alert = maclook_begin_alert( &alert )) && !SetTimer( hwnd, 1, 100, NULL ))
+    {
+        maclook_end_alert( data->alert );
+        data->alert = 0;
+    }''')
    diff = diff.replace('!data->alert || !maclook_alert_answered( data->alert, &result )',
                        'wparam != 1 || !data || !data->alert || !maclook_alert_answered( data->alert, 2, &result )')
    diff = diff.replace('+            maclook_end_alert( data->alert );',
                        '+            KillTimer( hwnd, 1 );\n+            maclook_end_alert( data->alert );')
    # The original deadline is for *opening* the dialog. Reusing it after
    # SHOWN can yield another timeout on the very same tick, which Wine
    # treats as success. Wait for the process or timer, fail closed on error.
    return diff + '''@@ -199,8 +255,14 @@ static LRESULT send_messages_with_timeout_dialog(
         DWORD current_time = GetTickCount();
''' ' \n' '''         ret = MsgWaitForMultipleObjects( 1, &process_handle, FALSE,
-                                         MESSAGE_TIMEOUT - (current_time - start_time),
+                                         dlg_data.alert ? INFINITE : MESSAGE_TIMEOUT - (current_time - start_time),
                                          QS_ALLINPUT );
+        if (dlg_data.alert && ret == WAIT_FAILED)
+        {
+            cb_data->timed_out = TRUE;
+            result = 0;
+            goto cleanup;
+        }
         if (ret == WAIT_OBJECT_0) /* process exited */
         {
             free( cb_data );
'''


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
        original = CLIENT if file == DIALOGS else file
        block, = [part for part in parts if part.startswith(f'diff --git a/{original} b/{original}\n')]
        if number == '0103' and file in transforms:
            block = transforms[file](block)
        elif number in ('0132', '0133', '0134', '0135', '0136'):
            block = _builtin(path, file, block)
        selected.append(block)
    return ''.join(selected)
