# SPDX-License-Identifier: LGPL-2.1-or-later
"""Use 0103's MessageBox model, resources and modal loop on the WSD transport."""
from pathlib import Path
import re

FILES = {'0103': ('dlls/user32/msgbox.c',)}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def adapt(path: Path):
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected the shared message box patch')
    file, = FILES[path.name[:4]]
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())
    matches = [part for part in parts if part.startswith(f'diff --git a/{file} b/{file}\n')]
    if len(matches) != 1:
        raise ValueError('missing or ambiguous user32 message box patch')
    diff, = matches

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
