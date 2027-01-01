# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline progress tests: exercise the projected PE client and Unix bridge without Wine or WSD."""

import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'scripts/fex-x64'
PROGRESS = runpy.run_path(str(SCRIPTS / 'native-progress-series.py'))
BRIDGE = ROOT / 'patches/fex-darwin/wine/0017-native-progress.patch'
PATCHES = sorted(p for p in (ROOT / 'patches/runtime').glob('*.patch') if PROGRESS['required'](p))


def additions(diff):
    return '\n'.join(s[1:] for s in diff.splitlines() if s.startswith('+') and not s.startswith('+++ ')) + '\n'


class ProgressSeries(unittest.TestCase):
    def test_shared_clients(self):
        self.assertEqual(tuple(p.name[:4] for p in PATCHES), ('0130', '0131', '0148'))
        boot, browse, wait = (PROGRESS['adapt'](p) for p in PATCHES)
        for p, diff in zip(PATCHES, (boot, browse, wait)):
            self.assertEqual(tuple(re.findall(r'^\+\+\+ b/(.+)$', diff, re.M)), PROGRESS['FILES'][p.name[:4]])
            self.assertNotIn('winemac.drv', diff)
        self.assertIn('GetDlgItemTextW( hwnd, IDC_WAITTEXT, text, ARRAY_SIZE(text) )', boot)
        self.assertNotIn('The Wine configuration', boot)
        self.assertIn('MACDRV_PROGRESS_INDETERMINATE | MACDRV_PROGRESS_FINEWINE_ICON', boot)
        self.assertIn('L"FINEWINE_WINEBOOT_WAIT"', wait)
        self.assertIn('(!wanted || panel) ? 0 : show_wait_window()', wait)
        self.assertIn('maclook_progress_status( panel ) == FW_PROGRESS_FAILED', wait)
        self.assertIn('GetDlgItemTextW(This->hwnd, IDCANCEL, cancel, cancel_size)', browse)
        self.assertIn('SendMessageW(hwnd, WM_COMMAND, IDCANCEL, 0)', browse)
        self.assertIn('ShowWindow(hwnd, SW_SHOWNORMAL)', browse)
        self.assertEqual(additions(BRIDGE.read_text()).count('    obeliskdrv_progress,\n'), 2)

    def test_ambiguous_or_changed_projection_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / 'runtime'
            folder.mkdir()
            for p in PATCHES:
                (folder / p.name).write_text(p.read_text())
            for p, anchor in zip(PATCHES, ('request->owner =', 'maclook_progress_cancelled(', 'if (process)')):
                test = folder / p.name
                for broken in ('', p.read_text() * 2, p.read_text().replace(anchor, 'unknown')):
                    test.write_text(broken)
                    with self.subTest(patch=p.name), self.assertRaises(ValueError):
                        PROGRESS['adapt'](test)
                test.write_text(p.read_text())

    def test_wire_and_lifetime(self):
        # Compile the actual added C, mocking only Win32 entry points and the
        # existing socket writer. No checked-out Wine or generated tree needed.
        changes = dict((d.split(' b/', 1)[0], additions(d))
                       for d in BRIDGE.read_text().split('diff --git a/')[1:])
        prefix = 'dlls/wineobelisk.drv/'
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name in ('progress.h', 'progress_client.h'):
                (folder / name).write_text(changes[prefix + name])
            params = changes[prefix + 'unixlib.h']
            (folder / 'unixlib.h').write_text(params.replace('    obeliskdrv_unix_func_progress,',
                                                            'enum { obeliskdrv_unix_func_progress };'))
            client = additions(PROGRESS['adapt'](PATCHES[1]).split('@@ -', 2)[1])
            client = client[client.index('struct maclook_progress\n'):]
            (folder / 'client.h').write_text(client)
            (folder / 'test.c').write_text(HARNESS)
            subprocess.run(['cc', '-std=c11', '-pthread', '-fshort-wchar', '-Wall', '-Werror', '-I', SCRIPTS,
                            'test.c', '-o', 'test'], cwd=folder, check=True)
            subprocess.run([folder / 'test'], cwd=folder, check=True, timeout=8)

    @unittest.skipUnless(os.getenv('FEX_WINE_MERGED_DIR'), 'set FEX_WINE_MERGED_DIR for isolated patch replay')
    def test_merged_source(self):
        base = Path(os.environ['FEX_WINE_MERGED_DIR']).resolve(strict=True)
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name in ('programs/wineboot/wineboot.c', 'dlls/browseui/progressdlg.c',
                         'dlls/wineobelisk.drv/obelisk.c', 'dlls/wineobelisk.drv/unixlib.h',
                         'dlls/wineobelisk.drv/wsd_protocol.h'):
                (folder / name).parent.mkdir(exist_ok=True, parents=True)
                shutil.copyfile(base / name, folder / name)
            env = dict(PATH='/usr/bin:/bin', HOME=tmp, GIT_CEILING_DIRECTORIES=str(folder.parent))
            for p in PATCHES:
                subprocess.run(['git', 'apply', '--recount', '--whitespace=error', '-'], cwd=folder,
                               env=env, input=PROGRESS['adapt'](p), text=True, check=True)
            # Older merged fixtures stop before the focused-paste bridge. 0016
            # now preserves 0008's reader cleanup. Reapply the real dependency,
            # never splice a matching line into the fixture or skip a failed hunk.
            before = (folder / 'dlls/wineobelisk.drv/obelisk.c').read_text()
            required = () if 'static BOOL import_paste(' in before else ('0008',)
            for number in (*required, '0015', '0016', '0017'):
                bridge, = BRIDGE.parent.glob(number + '-*.patch')
                subprocess.run(['git', 'apply', '--whitespace=error', bridge], cwd=folder, env=env, check=True)
            boot = (folder / 'programs/wineboot/wineboot.c').read_text()
            self.assertIn('ULONGLONG panel = wanted ? show_wait_panel() : 0;', boot)
            self.assertIn('maclook_progress_end( panel );', boot)
            driver = (folder / 'dlls/wineobelisk.drv/obelisk.c').read_text()
            self.assertIn('if (hdr.type == FW_WSD_PROGRESS_EVENT) progress_event( payload, hdr.len );', driver)
            self.assertEqual(driver.count('static uint32_t fw_wsd_caps;'), 1)
            self.assertLess(driver.index('progress_disconnect();'),
                            driver.index('if (active_popup) active_popup->status = NATIVE_MENU_CANCELLED;',
                                         driver.index('static NTSTATUS obeliskdrv_read_events(')))


HARNESS = r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <wchar.h>
#include "finewine-progress.h"

typedef wchar_t WCHAR;
typedef uint32_t UINT;
typedef uint64_t UINT64, ULONGLONG, unixlib_handle_t;
typedef int BOOL, NTSTATUS, HWND, HICON, HMODULE;
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define STATUS_NOT_SUPPORTED 1
#define STATUS_INVALID_PARAMETER 2
#define STATUS_UNSUCCESSFUL 3
#define ARRAY_SIZE(a) (sizeof(a) / sizeof(*(a)))
#define C_ASSERT(c) _Static_assert(c, #c)
#define HandleToUlong(h) (h)
#define WSD_MAX_WINDOWS 16
#define WSD_MAX_PAYLOAD 4096
#define GetCurrentProcess() 1
#define MemoryWineLoadUnixLib 42
static int available = 1, off;
static uint32_t fw_wsd_caps;
static BOOL wsd_send(UINT type, const void *payload, UINT len, const void *extra, UINT size, int fd);
static int get_env(const wchar_t *key, WCHAR *value)
{
    assert(!memcmp(key, L"FINEWINE_NATIVE_PROGRESS", sizeof(L"FINEWINE_NATIVE_PROGRESS")));
    *value = '0';
    return off;
}
#define GetEnvironmentVariableW(key, value, count) get_env(key, value)
#define GetModuleHandleW(name) (available && !memcmp(name, L"wineobelisk.drv", sizeof(L"wineobelisk.drv")))
#define NtQueryVirtualMemory(proc, module, cls, handle, len, ret) (*(handle) = 1, 0)
static NTSTATUS obeliskdrv_progress(void *arg);
#define __wine_unix_call(handle, op, arg) obeliskdrv_progress(arg)
#include "progress_client.h"
#include "progress.h"
#include "client.h"

static UINT mode, begins, updates, ends;
static UINT64 last;
static pthread_t reader;
static const WCHAR title[] = { 0x66f4, 0x65b0, 0xd83c, 0xdf77, 0 };
static void reply(UINT64 token, UINT status)
{
    struct fw_progress_event e = { token, status, 0 };
    progress_event(&e, sizeof(e));
}
static void *acknowledge(void *arg)
{
    struct timespec pause = {0, 10000000};
    nanosleep(&pause, NULL);
    reply((uintptr_t)arg, FW_PROGRESS_SHOWN);
    return NULL;
}
static BOOL wsd_send(UINT type, const void *payload, UINT len, const void *extra, UINT size, int fd)
{
    const struct macdrv_progress_request *req = extra;
    struct fw_progress_event e = {0};
    last = ((const struct fw_progress *)payload)->token;
    assert(last && len == 8 && fd == -1);
    if (type == FW_WSD_PROGRESS_END) { assert(!extra && !size); ends++; return TRUE; }
    assert(req->size == size && size <= 4088 && req->title == sizeof(*req));
    assert(!memcmp((const char *)req + req->title, title, sizeof(title)));
    assert(!req->icon_bits && !req->icon_width && !req->icon_height);
    if (type == FW_WSD_PROGRESS_UPDATE) { updates++; return TRUE; }
    assert(type == FW_WSD_PROGRESS_BEGIN);
    begins++;
    if (mode == 10) return FALSE;
    if (mode == 11) {
        e.token = last; e.status = FW_PROGRESS_SHOWN;
        progress_event(&e, sizeof(e)-1);
        e.reserved = 1;
        progress_event(&e, sizeof(e));
        reply(last + 1, FW_PROGRESS_SHOWN);
        reply(last, FW_PROGRESS_CANCELLED);
    } else if (mode == 12) {
        assert(!pthread_create(&reader, NULL, acknowledge, (void *)(uintptr_t)last));
    } else reply(last, mode);
    return TRUE;
}
int main(void)
{
    struct maclook_progress p = { .title = title, .flags = MACDRV_PROGRESS_INDETERMINATE };
    WCHAR huge[2048] = {0};
    UINT64 a, b, stale;
    struct timespec start, stop;
    assert(maclook_progress_wanted());
    off = 1; assert(!maclook_progress_wanted()); off = 2; assert(maclook_progress_wanted());
    fw_wsd_caps = 1;
    assert(!maclook_progress_begin(&p) && !begins);
    fw_wsd_caps |= FW_WSD_CAP_PROGRESS;
    available = 0; assert(!maclook_progress_begin(&p) && !begins); available = 1;
    memset(huge, 1, sizeof(huge) - sizeof(WCHAR));
    p.detail = huge; assert(!maclook_progress_begin(&p) && !begins); p.detail = NULL;
    mode = 10; assert(!maclook_progress_begin(&p));
    mode = FW_PROGRESS_FAILED; assert(!maclook_progress_begin(&p) && ends == 1);
    clock_gettime(CLOCK_MONOTONIC, &start);
    mode = 11; assert(!maclook_progress_begin(&p) && ends == 2);
    clock_gettime(CLOCK_MONOTONIC, &stop);
    assert((stop.tv_sec-start.tv_sec)*1000 + (stop.tv_nsec-start.tv_nsec)/1000000 >= FW_PROGRESS_TIMEOUT_MS-10);
    stale = last;
    mode = 12;
    a = maclook_progress_begin(&p);
    assert(!pthread_join(reader, NULL));
    mode = FW_PROGRESS_SHOWN;
    b = maclook_progress_begin(&p);
    assert(a && b && a != b && stale != a);
    reply(stale, FW_PROGRESS_SHOWN);
    assert(maclook_progress_status(stale) == FW_PROGRESS_FAILED);
    maclook_progress_update(a, &p); assert(updates == 1 && last == a);
    reply(a, FW_PROGRESS_CANCELLED); reply(a, FW_PROGRESS_SHOWN);
    assert(maclook_progress_status(a) == FW_PROGRESS_CANCELLED);
    assert(maclook_progress_status(b) == FW_PROGRESS_SHOWN);
    maclook_progress_end(a); maclook_progress_end(a);
    assert(ends == 3 && last == a);
    reply(b, FW_PROGRESS_FAILED); assert(maclook_progress_status(b) == FW_PROGRESS_FAILED);
    maclook_progress_end(b); assert(ends == 4);
    a = maclook_progress_begin(&p); assert(a);
    progress_disconnect();
    assert(maclook_progress_status(a) == FW_PROGRESS_FAILED && !maclook_progress_begin(&p));
    return 0;
}
'''


if __name__ == '__main__':
    unittest.main()
