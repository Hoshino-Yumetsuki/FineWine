# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the actual WSD transport after the progress and alert series, without AppKit."""
import os
import re
import shutil
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'scripts/fex-x64'
ADAPTER = runpy.run_path(str(SCRIPTS / 'native-alert-series.py'))
SHARED, = (ROOT / 'patches/runtime').glob('0103-*.patch')
TABS, = (ROOT / 'patches/runtime').glob('0111-*.patch')
BRIDGE = ROOT / 'patches/fex-darwin/wine'


class StaticControlTests(unittest.TestCase):
    def test_shared_selection_is_pe_only_and_ordered(self):
        build = runpy.run_path(str(SCRIPTS / 'shared-wine.py'))
        chosen = [p for p in build['profile']()[1] if build['adapter'](p) == 'native-alert-series.py']
        self.assertEqual(chosen, [SHARED, TABS])
        for patch in chosen:
            diff = ADAPTER['adapt'](patch)
            paths = re.findall(r'^\+\+\+ b/(.*)$', diff, re.M)
            self.assertEqual(tuple(paths), build['record'](patch)['only'])
            self.assertFalse(any(p.endswith('.m') or 'wineobelisk.drv/' in p for p in paths))
            for unwanted in ('MACDRV_UNIX_', 'FINEWINE_LIVE_CONTROLS', 'L"winemac.drv"', 'LoadLibraryW('):
                self.assertNotIn(unwanted, diff)
        with tempfile.TemporaryDirectory() as tmp:
            for patch in chosen:
                other = Path(tmp) / 'runtime' / patch.name
                other.parent.mkdir(exist_ok=True)
                other.write_text(patch.read_text().replace('MACDRV_CONTROL_', 'CHANGED_'))
                with self.assertRaises(ValueError):
                    ADAPTER['adapt'](other)

    def replay(self, root, paths):
        subprocess.run(['git', 'init', '-q', '--template=', root], check=True)
        for patch in (SHARED, TABS):
            subprocess.run(['git', 'apply', '--recount', '--whitespace=error',
                            *('--include=' + name for name in paths), '-'],
                           cwd=root, input=ADAPTER['adapt'](patch), text=True, check=True)

    def test_replay_shared_control_layout_cache_and_tab_states(self):
        # These three files are created by 0103. Exercise real 0111 hunks even
        # on machines without a Wine source export, compiler or window server.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = (ADAPTER['LAYOUT'], ADAPTER['CLIENT'], 'dlls/uxtheme/macdraw.c')
            self.replay(root, paths)
            layout, client, draw = [(root / p).read_text() for p in paths]
        self.assertNotIn('macdrv_alert', layout)
        self.assertEqual(layout.count('struct macdrv_draw_control_params'), 1)
        self.assertIn('unsigned long long bits;', layout)
        self.assertIn('sizeof(struct macdrv_draw_control_params) == 32', client)
        self.assertIn('#include "../wineobelisk.drv/unixlib.h"', client)
        self.assertIn('"FineWine.Controls.PE.v1"', client)
        self.assertIn('maclook_env_off( L"FINEWINE_MAC_CONTROLS" )', client)
        probe = client.index('__wine_unix_call( handle, obeliskdrv_unix_func_control, NULL )')
        self.assertLess(client.index('if (!maclook_controls_wanted()) return FALSE;'), probe)
        self.assertLess(probe, client.index('maclook_handle = handle;'))
        self.assertIn('return maclook_controls_enabled();', draw)
        self.assertNotIn('maclook_driver(', draw + client)
        # The complete 0103 bitmap cache and alpha blending are unchanged except for the slot.
        original = SHARED.read_text().split('+++ b/' + ADAPTER['CLIENT'] + '\n', 1)[1].split('diff --git ', 1)[0]
        original = ''.join(line[1:] for line in original.splitlines(True) if line.startswith('+'))
        cache = 'struct maclook_cached_part\n'
        self.assertEqual(client[client.index(cache):], original[original.index(cache):].replace(
            'MACDRV_UNIX_DRAW_CONTROL', 'obeliskdrv_unix_func_control'))
        for name in ('TAB_ITEM', 'TAB_PANE', 'TAB_BODY', 'FIRST', 'LAST'):
            self.assertIn('#define MACDRV_CONTROL_' + name + ' ', layout)
            self.assertIn('MACDRV_CONTROL_' + name, draw)

    @unittest.skipUnless(os.getenv('FEX_CONTROLS_WINE'), 'set FEX_CONTROLS_WINE to a pre-controls FEX Wine 12 export')
    def test_replay_existing_wine_export(self):
        base = Path(os.environ['FEX_CONTROLS_WINE']).resolve(strict=True)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # The old FEX export already has the 0103 message box adapter.
            paths = set(ADAPTER['FILES']['0103'] + ADAPTER['FILES']['0111']) - {'dlls/user32/msgbox.c'}
            for name in paths:
                if (base / name).is_file():
                    (root / name).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(base / name, root / name)
            self.replay(root, sorted(paths))
            self.assertFalse((root / 'dlls/wineobelisk.drv').exists())
            for source in ('user32/button.c', 'comctl32/progress.c', 'uxtheme/macdraw.c'):
                self.assertIn('../winemac.drv/maclook_client.h', (root / 'dlls' / source).read_text())
            self.assertIn('macdraw.c', (root / 'dlls/uxtheme/Makefile.in').read_text())
            self.assertIn('GetThemeColor(GetWindowTheme', (root / 'dlls/comctl32/tab.c').read_text())
            v6 = (base / 'dlls/comctl32_v6/Makefile.in').read_text()
            self.assertIn('PARENTSRC = ../comctl32', v6)
            self.assertIn('progress.c', v6)
            self.assertFalse((base / 'dlls/comctl32_v6/progress.c').exists())
            system = (root / 'dlls/uxtheme/system.c').read_text()
            forced = system.split('static void try_mac_theme(void)', 1)[1].split('BOOL WINAPI IsThemeActive', 1)[0]
            self.assertIn('!UXTHEME_MacThemeForced()', forced)
            self.assertIn('MSSTYLES_SetActiveTheme(pt, FALSE)', forced)
            self.assertNotIn('UXTHEME_SetActiveTheme(', forced)
            self.assertEqual(system.count('try_mac_theme();'), 2)


class NativeAlertTests(unittest.TestCase):
    def test_reuse_message_resources_and_modal_loop(self):
        result, = [part for part in ADAPTER['adapt'](SHARED).split('diff --git ')
                   if part.startswith('a/dlls/user32/msgbox.c ')]
        self.assertEqual(re.findall(r'^\+\+\+ b/(.*)$', result, re.M), ['dlls/user32/msgbox.c'])
        for token in ['LoadStringW(', 'NtUserEnableWindow( owner, TRUE )', 'NtUserPostQuitMessage( quit_code )',
                      'MB_HELP | MB_USERICON', 'FW_WSD_ALERT_BEGIN', 'OBELISK_PROGRESS_POLL', 'FW_WSD_ALERT_END',
                      'order[args->status - FW_ALERT_ANSWERED] : 0', 'DialogBoxIndirectParamW(']:
            self.assertIn(token, result)
        for token in ['FINEWINE_NATIVE_MESSAGE_BOXES', 'FINEWINE_ALERT_ANSWER', 'debugstr_w(text)', 'maclook_driver(']:
            self.assertNotIn(token, result)
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / 'runtime' / SHARED.name
            bad.parent.mkdir()
            for data in ['', SHARED.read_text() * 2, SHARED.read_text().replace('MACDRV_UNIX_ALERT_POLL', 'MOVED')]:
                bad.write_text(data)
                with self.assertRaises(ValueError):
                    ADAPTER['adapt'](bad)

    def test_dialog_tokens_kinds_and_disconnect(self):
        # 0017 creates progress.h; 0020 also updates the real unixlib ABI. Use
        # only the public prefix of that header, never a mock copy of the state machine.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(['git', 'init', '-q', '--template=', root], check=True)
            for number in ('0017', '0020'):
                diff, = BRIDGE.glob(number + '-*.patch')
                subprocess.run(['git', 'apply', '--include=dlls/wineobelisk.drv/progress.h', diff], cwd=root, check=True)
            # Compile the definitions added by 0017 and 0020 in ABI order.
            structures = []
            for number in ('0017', '0020'):
                diff, = BRIDGE.glob(number + '-*.patch')
                h = diff.read_text().split('+++ b/dlls/wineobelisk.drv/unixlib.h\n', 1)[1].split('diff --git ', 1)[0]
                structs = ''.join(line[1:] for line in h.splitlines(True) if line.startswith('+'))
                structures.append(structs.replace('    obeliskdrv_unix_func_progress,', ''))
            src = HARNESS.replace('/* structs */', '\n'.join(structures))
            subprocess.run(['cc', '-std=c11', '-pthread', '-Wall', '-Werror', '-I', SCRIPTS,
                            '-I', root / 'dlls/wineobelisk.drv', '-x', 'c', '-', '-o', 'check'],
                           input=src, text=True, cwd=root, check=True)
            subprocess.run([root / 'check'], check=True, timeout=5)


HARNESS = r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include "finewine-alert.h"
typedef uint16_t WCHAR;
typedef uint32_t UINT;
typedef uint64_t UINT64;
typedef int BOOL, NTSTATUS;
#define FALSE 0
#define TRUE 1
#define STATUS_SUCCESS 0
#define STATUS_NOT_SUPPORTED 1
#define STATUS_INVALID_PARAMETER 2
#define STATUS_UNSUCCESSFUL 3
#define ARRAY_SIZE(a) (sizeof(a)/sizeof(*(a)))
#define C_ASSERT(c) _Static_assert(c, #c)
#define WSD_MAX_WINDOWS 16
#define WSD_MAX_PAYLOAD 4096
/* structs */
static UINT fw_wsd_caps;
static BOOL wsd_send(UINT type, const void *payload, UINT len, const void *extra, UINT size, int fd);
#include "progress.h"
static unsigned int begin, end;
static void reply(UINT type, UINT64 id, UINT status)
{
    struct fw_progress_event event = {id, status, 0};
    progress_event(type, &event, sizeof(event));
}
static BOOL wsd_send(UINT type, const void *payload, UINT len, const void *extra, UINT size, int fd)
{
    UINT64 id = ((const struct fw_progress *)payload)->token;
    assert(id && len == 8 && fd == -1);
    if (type == FW_WSD_ALERT_END) { ++end; return TRUE; }
    assert(type == FW_WSD_ALERT_BEGIN && extra && size == sizeof(struct macdrv_alert_request));
    ++begin;
    reply(FW_WSD_ALERT_EVENT, id, FW_ALERT_ANSWERED); /* no choice before SHOWN */
    reply(FW_WSD_ALERT_EVENT, id, FW_ALERT_SHOWN);
    return TRUE;
}
static UINT poll_status(UINT64 id)
{
    struct obeliskdrv_progress_params a = {id, OBELISK_PROGRESS_POLL};
    assert(!obeliskdrv_progress(&a));
    return a.status;
}
int main(void)
{
    struct obeliskdrv_alert_submit a = {0}, b = {0};
    a.args.op = FW_WSD_ALERT_BEGIN;
    a.request.size = sizeof(a.request);
    a.request.button_count = 2;
    assert(obeliskdrv_progress(&a) == STATUS_NOT_SUPPORTED && !begin);
    fw_wsd_caps = FW_WSD_CAP_PROGRESS | FW_WSD_CAP_ALERT;
    b = a; b.request.size = 4089;
    assert(obeliskdrv_progress(&b) == STATUS_INVALID_PARAMETER && !begin);
    b = a; b.request.button_count = 5;
    assert(obeliskdrv_progress(&b) == STATUS_INVALID_PARAMETER && !begin);
    b = a;
    assert(!obeliskdrv_progress(&a) && !obeliskdrv_progress(&b));
    assert(a.args.token && b.args.token && a.args.token != b.args.token && begin == 2);
    reply(FW_WSD_PROGRESS_EVENT, a.args.token, FW_PROGRESS_CANCELLED);
    reply(FW_WSD_ALERT_EVENT, a.args.token, FW_ALERT_ANSWERED + 2);
    assert(poll_status(a.args.token) == FW_ALERT_SHOWN);
    a.args.op = FW_WSD_PROGRESS_END;
    assert(obeliskdrv_progress(&a) && !end);
    reply(FW_WSD_ALERT_EVENT, a.args.token, FW_ALERT_ANSWERED + 1);
    reply(FW_WSD_ALERT_EVENT, a.args.token, FW_ALERT_ANSWERED);
    assert(poll_status(a.args.token) == FW_ALERT_ANSWERED + 1);
    assert(poll_status(b.args.token) == FW_ALERT_SHOWN);
    a.args.op = FW_WSD_ALERT_END;
    assert(!obeliskdrv_progress(&a) && end == 1);
    reply(FW_WSD_ALERT_EVENT, a.args.token, FW_ALERT_SHOWN);
    assert(poll_status(a.args.token) == FW_ALERT_FAILED);
    progress_disconnect();
    assert(poll_status(b.args.token) == FW_ALERT_FAILED);
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()
