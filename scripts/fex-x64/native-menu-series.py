# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project Wine's native menu front end onto the FEX Obelisk driver ABI."""

from pathlib import Path
import re


FILES = {
    '0107': ('dlls/win32u/defwnd.c', 'dlls/win32u/driver.c', 'dlls/win32u/menu.c',
             'dlls/win32u/win32u_private.h', 'include/wine/gdi_driver.h'),
    '0112': ('dlls/comctl32_v6/combo.c', 'dlls/user32/combo.c', 'dlls/win32u/menu.c',
             'include/wine/gdi_driver.h'),
}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def _combo(diff, file):
    # Drop just the Mac client includes. Neither PE DLL needs a Unix library
    # handle: TrackPopupMenuEx goes through win32u's installed driver table.
    header, includes, body = diff.split('@@ -', 2)
    expected = ['+#include "../winemac.drv/maclook_client.h"']
    if file == 'dlls/comctl32_v6/combo.c':
        expected.insert(0, '+#include "winternl.h"')
    if [s for s in includes.splitlines() if s.startswith(('+', '-'))] != expected:
        raise ValueError(f'unexpected native menu includes in {file}')

    # Like the native client, don't load a driver, and only an exact "0"
    # disables a setting. The menu-bar switch does not affect drop-downs.
    guard = '+\n+    if (!maclook_dropdowns_wanted()) return FALSE;'
    if body.count(guard) != 1:
        raise ValueError(f'expected one drop-down guard in {file}')
    return header + '@@ -' + body.replace(guard, '''+    WCHAR value[2];
+
+    if (!GetModuleHandleW( L"wineobelisk.drv" )) return FALSE;
+    if ((GetEnvironmentVariableW( L"FINEWINE_MAC_MENUS", value, ARRAY_SIZE(value) ) == 1 && value[0] == '0') ||
+        (GetEnvironmentVariableW( L"FINEWINE_MAC_DROPDOWNS", value, ARRAY_SIZE(value) ) == 1 && value[0] == '0'))
+        return FALSE;''')


def adapt(path: Path):
    """Return only reviewed file diffs, for git apply --recount."""
    if not required(path):
        raise ValueError(f'not a native menu patch: {path.name}')
    number = path.name[:4]
    diffs = re.split(r'(?m)(?=^diff --git )', path.read_text())
    selected = []
    for file in FILES[number]:
        matches = [d for d in diffs if d.startswith(f'diff --git a/{file} b/{file}\n')]
        if len(matches) != 1 or matches[0].count(f'--- a/{file}\n+++ b/{file}\n') != 1:
            raise ValueError(f'{path.name}: expected one diff for {file}')
        diff = matches[0]
        if file.endswith('/combo.c'):
            diff = _combo(diff, file)
        elif number == '0107' and file == 'dlls/win32u/menu.c':
            # The native patch points readers at the excluded Cocoa backend.
            diff = diff.replace(' (on a Mac, an NSMenu; see\n+ * dlls/winemac.drv/cocoa_nativemenu.m).',
                                ' via pNativeMenu.')
        elif number == '0107' and file == 'include/wine/gdi_driver.h':
            # 0061's pImeProcessKey slot is absent here. Keep 0107's new
            # version and build both win32u and Obelisk against this header.
            old = '-#define WINE_GDI_DRIVER_VERSION 112\n+#define WINE_GDI_DRIVER_VERSION 113\n'
            if diff.count(old) != 1:
                raise ValueError('unexpected native menu driver ABI')
            diff = diff.replace(old, old.replace('112', '111'))
        if 'winemac.drv' in diff or 'maclook_' in diff:
            raise ValueError(f'unexpected Mac driver dependency in {file}')
        selected.append(diff)
    return ''.join(selected)
