# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the actual WSD transport after the progress and alert series, without AppKit."""
import re
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'scripts/fex-x64'
ADAPTER = runpy.run_path(str(SCRIPTS / 'native-alert-series.py'))
SHARED, = (ROOT / 'patches/runtime').glob('0103-*.patch')
BRIDGE = ROOT / 'patches/fex-darwin/wine'


class NativeAlertTests(unittest.TestCase):
    def test_reuse_message_resources_and_modal_loop(self):
        result = ADAPTER['adapt'](SHARED)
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
