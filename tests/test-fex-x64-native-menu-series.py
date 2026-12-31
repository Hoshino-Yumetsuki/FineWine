# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check the native menu projection. Set WINE_SRC_DIR to replay on the locked Wine source."""

import os
from pathlib import Path
import re
import runpy
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
MENU = runpy.run_path(str(SCRIPTS / 'native-menu-series.py'))
SHARED = runpy.run_path(str(SCRIPTS / 'shared-wine.py'))


class NativeMenuSeries(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        queue = map(Path, SHARED['common']('patch_series'))
        cls.patches = [p for p in queue if MENU['required'](p)]

    def test_only_the_portable_front_end(self):
        self.assertEqual(MENU['SERIES'], ('0107', '0112'))
        self.assertEqual(tuple(p.name[:4] for p in self.patches), MENU['SERIES'])
        for p in self.patches:
            with self.subTest(patch=p.name):
                diff = MENU['adapt'](p)
                files = re.findall(r'^\+\+\+ b/(.+)$', diff, re.M)
                self.assertEqual(tuple(files), MENU['FILES'][p.name[:4]])
                self.assertNotIn('winemac.drv', diff)
                self.assertNotIn('maclook_', diff)
                self.assertNotIn('pImeProcessKey', diff)
                self.assertFalse(MENU['required'](p.parent.parent / 'stage1-macos' / p.name))

    def test_shared_popup_fallback_and_polling(self):
        patch = self.patches[0]
        for diff in (patch.read_text(), MENU['adapt'](patch)):
            popup = diff.split('+static INT_PTR track_native_popup(', 1)[1].split('\n+}', 1)[0]
            fallback, pump = popup.split('+    params.owner = hwnd;', 1)
            before, after = fallback.split('free_native_menu( native );')
            self.assertIn('ret = !native || build.unsupported ? -1 : 0;', before)
            self.assertNotIn('native->', after)
            self.assertIn('return ret;', after)
            # Check the bound before PM_REMOVE so the next message isn't lost.
            self.assertIn('for (i = 0; i < 32 && NtUserPeekMessage( &msg, 0, 0, 0, PM_REMOVE ); i++)', pump)

    def test_reject_changed_or_ambiguous_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / 'runtime'
            folder.mkdir()
            for p, anchor in zip(self.patches, ('WINE_GDI_DRIVER_VERSION 112', 'maclook_dropdowns_wanted()')):
                body = p.read_text()
                for bad in ('', body * 2, body.replace(anchor, 'changed', 1)):
                    with self.subTest(patch=p.name), self.assertRaises(ValueError):
                        (folder / p.name).write_text(bad)
                        MENU['adapt'](folder / p.name)

    @unittest.skipUnless(os.getenv('WINE_SRC_DIR'), 'set WINE_SRC_DIR to replay on pinned Wine')
    def test_resulting_sources(self):
        commit, shared = SHARED['profile']()
        git = SHARED['git']
        with tempfile.TemporaryDirectory() as tmp:
            src = SHARED['export'](Path(os.environ['WINE_SRC_DIR']), commit, Path(tmp))
            for patch in self.patches:
                adapted = Path(tmp) / patch.name
                adapted.write_text(MENU['adapt'](patch))
                git(src, 'apply', '--recount', '--whitespace=error', adapted)
            # The later layered-window selection shares the driver header.
            alpha, = (p for p in shared if p.parent == SHARED['RUNTIME'] and p.name.startswith('0192-'))
            git(src, 'apply', '--include=include/wine/gdi_driver.h', alpha)

            header = (src / 'include/wine/gdi_driver.h').read_text()
            driver = (src / 'dlls/win32u/driver.c').read_text()
            menu = (src / 'dlls/win32u/menu.c').read_text()
            self.assertIn('#define WINE_GDI_DRIVER_VERSION 113', header)
            self.assertIn('WINE_ULW_SRC_ALPHA', header)
            self.assertIn('LRESULT (*pNativeMenu)(UINT,void*);', header)
            self.assertIn('nulldrv_NativeMenu,', driver)
            self.assertIn('SET_USER_FUNC(NativeMenu);', driver)
            for suffix in ('bar', 'open', 'close', 'command', 'free'):
                name = '__wine_native_menu_' + suffix
                self.assertRegex(header, rf'(?m)^W32KAPI .*\b{name}\(')
                self.assertIn(name + '(', menu)
            self.assertIn('!is_native_menu_bar( hwnd, style )', (src / 'dlls/win32u/defwnd.c').read_text())
            for op in ('ENABLED', 'POPUP_BEGIN', 'POPUP_POLL', 'POPUP_END', 'BAR_ENABLED', 'BAR_CHANGED'):
                self.assertIn(f'user_driver->pNativeMenu( NATIVE_MENU_{op},', menu)
            self.assertIn('else if (show_popup( hwnd, handle, 0, flags', menu)
            self.assertIn('if (exclude) params.exclude = *exclude;', menu)
            self.assertIn('RECT exclude;', header)
            for dll, call in (('user32', 'NtUserTrackPopupMenuEx'), ('comctl32_v6', 'TrackPopupMenuEx')):
                combo = (src / 'dlls' / dll / 'combo.c').read_text()
                self.assertNotIn('winemac', combo)
                self.assertIn('GetModuleHandleW( L"wineobelisk.drv" )', combo)
                for var in ('FINEWINE_MAC_MENUS', 'FINEWINE_MAC_DROPDOWNS'):
                    query = f'GetEnvironmentVariableW( L"{var}", value, ARRAY_SIZE(value) )'
                    self.assertIn(query + " == 1 && value[0] == '0'", combo)
                self.assertNotIn('FINEWINE_MAC_MENU_BAR', combo)
                self.assertIn(f'id = {call}( menu, TPM_RETURNCMD | TPM_NONOTIFY', combo)
                self.assertIn('if (mac_dropdown( lphc )) return;', combo)


if __name__ == '__main__':
    unittest.main()
