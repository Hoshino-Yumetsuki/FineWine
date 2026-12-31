# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project the shared progress dialogs onto the Obelisk Unix call in Wine patch 0017."""

from pathlib import Path
import re


FILES = {
    '0130': ('programs/wineboot/wineboot.c',),
    '0131': ('dlls/browseui/progressdlg.c',),
    '0148': ('programs/wineboot/wineboot.c',),
}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def _diff(path, file):
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())
    matches = [d for d in parts if d.startswith(f'diff --git a/{file} b/{file}\n')]
    if len(matches) != 1 or matches[0].count(f'--- a/{file}\n+++ b/{file}\n') != 1:
        raise ValueError(f'{path.name}: expected one diff for {file}')
    return matches[0]


def _client(path):
    # Share 0130's PE model, flags, fields and opt-out between both clients.
    # The fixed-size inline packet replaces the pointer and custom bitmap in
    # maclook. Neither wineboot nor IProgressDialog supplies an icon bitmap.
    source, = path.parent.glob('0130-*.patch')
    if source.is_symlink() or not source.is_file():
        raise ValueError('expected the regular 0130 progress patch')
    block = _diff(source, 'dlls/winemac.drv/maclook_client.h')

    def between(start, stop):
        if block.count(start) != 1 or block.count(stop) != 1:
            raise ValueError(f'{source.name}: unexpected progress client at {start}')
        i = block.index(start)
        return block[i:block.index(stop, i)]

    model = between('+struct maclook_progress\n', '+static inline struct macdrv_progress_request *maclook_progress_request')
    wanted = between('+static inline BOOL maclook_progress_wanted', '+/* The panel\'s number')
    fields = between('+    request->owner =', '+    if (icon)\n')
    strings = between('+    request->title =', '+    HeapFree( GetProcessHeap(), 0, icon );\n+    return request;')
    if strings.count('maclook_put( (char *)request,') != 4:
        raise ValueError('unexpected progress strings')
    strings = strings.replace('maclook_put( (char *)request,', 'maclook_put( &msg,')
    client = model + wanted + '''+static inline ULONGLONG maclook_progress_send( ULONGLONG panel, const struct maclook_progress *p )
+{
+    struct obeliskdrv_progress_submit msg = { 0 };
+    struct macdrv_progress_request *request = &msg.request;
+    UINT pos;
+
+    msg.args.token = panel;
+    msg.args.op = panel ? FW_WSD_PROGRESS_UPDATE : FW_WSD_PROGRESS_BEGIN;
''' + fields + strings + '''+    request->size = pos;
+    return pos && progress_call( &msg.args ) ? msg.args.token : 0;
+}
+
+static inline ULONGLONG maclook_progress_begin( const struct maclook_progress *p )
+{
+    return maclook_progress_send( 0, p );
+}
'''
    if path.name.startswith('0131-'):
        client += '''+
+static inline void maclook_progress_update( ULONGLONG panel, const struct maclook_progress *p )
+{
+    if (!maclook_progress_send( panel, p )) maclook_progress_end( panel );
+}
'''
    return client


def adapt(path: Path):
    """Return a file-scoped diff for git apply --recount, in native series order."""
    if not required(path):
        raise ValueError(f'not a progress patch: {path.name}')
    number = path.name[:4]
    file, = FILES[number]
    diff = _diff(path, file)

    def replace(old, new):
        nonlocal diff
        if diff.count(old) != 1:
            raise ValueError(f'{path.name}: expected one {old!r}')
        diff = diff.replace(old, new)

    if number in ('0130', '0131'):
        prefix = '../../dlls/' if number == '0130' else '../'
        replace(f'+#include "{prefix}winemac.drv/maclook_client.h"\n',
                f'+#include "{prefix}wineobelisk.drv/progress_client.h"\n+\n' + _client(path))
    if number == '0130':
        replace('+    progress.title = text;', '+    if (!text[0]) return 0;\n+    progress.title = text;')
    elif number == '0131':
        replace('dlls/winemac.drv/maclook_client.h', 'wineobelisk.drv/progress_client.h')
        replace('''+                if ((This->panel = maclook_progress_begin(&p)))
+                    SetTimer(hwnd, 1, 100, NULL);''', '''+                if ((This->panel = maclook_progress_begin(&p)) && !SetTimer(hwnd, 1, 100, NULL))
+                {
+                    maclook_progress_end(This->panel);
+                    This->panel = 0;
+                }''')
        replace('''+            if (This && This->panel && !This->isCancelled && maclook_progress_cancelled(This->panel))
+                SendMessageW(hwnd, WM_COMMAND, IDCANCEL, 0);''', '''+            if (wParam == 1 && This && This->panel)
+            {
+                UINT status = maclook_progress_status(This->panel);
+                if (status == FW_PROGRESS_FAILED)
+                {
+                    KillTimer(hwnd, 1);
+                    maclook_progress_end(This->panel);
+                    This->panel = 0;
+                    ShowWindow(hwnd, SW_SHOWNORMAL);
+                }
+                else if (status == FW_PROGRESS_CANCELLED && !This->isCancelled)
+                    SendMessageW(hwnd, WM_COMMAND, IDCANCEL, 0);
+            }''')
    else:
        # After SHOWN, also recover the classic wait dialog on host loss.
        replace('                 if (process)\n', '''                 if (process)
                 {
                     MSG msg;
-                    DWORD res = MsgWaitForMultipleObjects( 1, &process, FALSE, INFINITE, QS_ALLINPUT );
+                    DWORD res = MsgWaitForMultipleObjects( 1, &process, FALSE, panel ? 250 : INFINITE, QS_ALLINPUT );
+                    if (panel && res != WAIT_OBJECT_0 && maclook_progress_status( panel ) == FW_PROGRESS_FAILED)
+                    {
+                        maclook_progress_end( panel );
+                        panel = 0;
+                        hwnd = show_wait_window();
+                    }
                     if (res != WAIT_OBJECT_0)
                     {
                         while (PeekMessageW( &msg, 0, 0, 0, PM_REMOVE )) DispatchMessageW( &msg );
''')
    if 'winemac.drv' in diff:
        raise ValueError(f'unexpected winemac dependency in {file}')
    return diff
