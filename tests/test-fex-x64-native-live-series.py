# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise 0110's shared clients and the real live-control transport without a display."""
from itertools import product
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / 'scripts/fex-x64'
LIVE = runpy.run_path(str(SCRIPTS / 'native-live-series.py'))
PATCH, = (ROOT / 'patches/runtime').glob('0110-*.patch')


class LiveControlTests(unittest.TestCase):
    def test_paired_selection(self):
        series = runpy.run_path(str(SCRIPTS / 'shared-wine.py'))
        self.assertEqual(series['adapter'](PATCH), 'native-live-series.py')
        self.assertIn(PATCH, series['profile']()[1])
        projected = LIVE['adapt'](PATCH)
        self.assertEqual(tuple(re.findall(r'^\+\+\+ b/(.*)$', projected, re.M)), series['FILES']['0110'])
        self.assertIn('obeliskdrv_unix_func_live', projected)
        self.assertNotIn('maclook_driver(', projected)
        self.assertNotIn('WindowFromDC(', projected)  # user32 implements it as a forwarder
        renderer = LIVE['renderer'](PATCH)
        self.assertIn('- (NSView*) hitTest:', renderer)
        self.assertNotRegex(renderer, r'macdrv_live_view_set|\[super dealloc\]|\b(?:release|retain|autorelease)\]')

    def test_modified_or_redirected_shared_code_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / 'runtime'
            folder.mkdir()
            copy = folder / PATCH.name
            for body in (b'', PATCH.read_bytes() + b' ', PATCH.read_bytes() * 2, None):
                if body is None:
                    copy.unlink()
                    copy.symlink_to(PATCH)
                else:
                    copy.write_bytes(body)
                for operation in ('adapt', 'renderer'):
                    with self.assertRaises(ValueError):
                        LIVE[operation](copy)

    def test_runner_keeps_both_settings_scoped_to_their_consumers(self):
        # Reuse the existing no-process launcher harness. Observe both sides
        # of the live protocol, not just the WSD setting projection.
        fixture = runpy.run_path(str(ROOT / 'tests/test-fex-x64-compatibility-options.py'))['CompatibilityOptions']()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        shell, live = 'FINEWINE_MAC_SHELL', 'FINEWINE_LIVE_CONTROLS'
        with patch.dict(os.environ, {shell: '0', live: '1'}):
            for graphics, dock, appearance, enabled in product((False, True), repeat=4):
                with self.subTest(graphics=graphics, dock=dock, appearance=appearance, live=enabled):
                    host, renderer, engine, guest = fixture.launch(graphics, macDockAndNotifications=dock,
                                                                   drawMacControls=appearance, liveMacControls=enabled)
                    self.assertEqual(host.get(shell), '0' if graphics and not dock else None)
                    self.assertEqual(host.get(live), '1' if graphics and appearance and enabled else None)
                    self.assertEqual([s for s in guest if s.startswith((live + '=', shell + '='))],
                                     [live + '=1'] if graphics and appearance and enabled else [])
                    for env in (renderer, engine):
                        self.assertNotIn(live, env)
                        self.assertNotIn(shell, env)
        project = runpy.run_path(str(SCRIPTS / 'run-fex'))['display_policy']
        for name in ('macDockAndNotifications', 'liveMacControls'):
            for value in (0, 1, '0', [], None):
                with self.assertRaises(ValueError):
                    project({name: value})

    def test_guest_state_machine(self):
        with tempfile.TemporaryDirectory() as temp:
            exe = Path(temp) / 'test'
            subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-O2', '-pthread', '-I', SCRIPTS,
                            '-x', 'c', '-', '-o', exe], input=HARNESS, cwd=temp, text=True, check=True, timeout=20)
            subprocess.run([exe], cwd=temp, check=True, timeout=5)


HARNESS = r'''
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include "finewine-shell.h"

typedef uint32_t UINT, DWORD, HWND;
typedef int BOOL, NTSTATUS;
typedef struct { int x, y; } POINT;
typedef struct { int left, top, right, bottom; } RECT;
enum { TRUE=1, FALSE=0, STATUS_SUCCESS=0, STATUS_INVALID_PARAMETER=1, STATUS_NOT_SUPPORTED=2,
       STATUS_UNSUCCESSFUL=3, GA_PARENT, GWL_STYLE, WS_VSCROLL=1, WS_HSCROLL=2 };
#define ULongToHandle(x) (x)
#define GetCurrentProcessId() 7
#define NtUserGetDesktopWindow() 1
#define RtlSetLastWin32Error(x) ((void)(x))
#define RtlGetLastWin32Error() 0
static int foreign, hidden, scroll, offset, fail_send;
static UINT fw_wsd_caps;
static int NtUserGetWindowThread(HWND h, DWORD *pid) { *pid = foreign ? 8 : 7; return h != 0; }
static HWND NtUserGetAncestor(HWND h, int kind) { return h == 4 ? 3 : 2; }
static int NtUserGetWindowLongW(HWND h, int index) { return h == 3 ? scroll : 0; }
static int NtUserGetClientRect(HWND h, RECT *r, int dpi)
{
    *r = h == 4 ? (RECT){0,0,70,20} : (RECT){0,0,120,80};
    return 1;
}
static int IsRectEmpty(RECT *r) { return r->right <= r->left; }
static int NtUserMapWindowPoints(HWND h, HWND parent, POINT *p, UINT n, UINT dpi)
{
    p[0].x += offset;
    p[1].x += offset;
    return offset;
}
static int NtUserIsChild(HWND parent, HWND child) { return parent == 3 && child == 4; }
static struct obelisk_win { UINT created, menu_cookie, external; RECT client; } window = {1, 0x34f, 0, {2,3,122,83}};
static struct obelisk_win *get_win(HWND h) { return h == 2 ? &window : NULL; }
static UINT win_id(struct obelisk_win *w) { return 2; }
struct fw_child {
    struct { uint64_t cookie; uint32_t root, slot; } target;
    struct { int x,y,width,height; } region;
    int visible;
};
static int describe_child(HWND h, struct fw_child *c)
{
    *c = (struct fw_child){{0x34f,2,2},{offset,6,70,20},!hidden};
    return h == 4;
}
static pthread_mutex_t win_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t queue = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ready = PTHREAD_COND_INITIALIZER;
static struct fw_live packets[32];
static unsigned count;
static BOOL wsd_send(UINT type, const void *data, UINT size, void *extra, UINT len, int fd)
{
    assert(type == FW_WSD_LIVE && !extra && !len && fd == -1 && size == sizeof(*packets));
    assert(!pthread_mutex_trylock(&win_lock));
    pthread_mutex_unlock(&win_lock);
    if (fail_send) return FALSE;
    pthread_mutex_lock(&queue);
    assert(count < 32);
    memcpy(&packets[count++],data,size);
    pthread_cond_signal(&ready);
    pthread_mutex_unlock(&queue);
    return TRUE;
}
#include "obelisk-live.h"
static struct fw_live_data state = {.hwnd=4, .kind=1};
static NTSTATUS result;
static pthread_t painter;
static void *paint(void *unused) { result=obeliskdrv_live(&state); return NULL; }
static uint64_t start(void)
{
    pthread_mutex_lock(&queue);
    unsigned first = count;
    assert(!pthread_create(&painter,NULL,paint,NULL));
    while (count == first) pthread_cond_wait(&ready,&queue);
    pthread_mutex_unlock(&queue);
    assert(packets[first].serial && packets[first].cookie == 0x34f && packets[first].owner == 2);
    return packets[first].serial;
}
static void answer(uint64_t serial, uint64_t accepted)
{
    struct fw_live_receipt receipt = {serial,accepted};
    live_receipt(&receipt,sizeof(receipt));
}
static void finish(int accepted)
{
    assert(!pthread_join(painter,NULL));
    assert((result == STATUS_SUCCESS) == accepted);
}
int main(void)
{
    assert(obeliskdrv_live(&state) == STATUS_NOT_SUPPORTED);
    fw_wsd_caps = FW_WSD_CAP_LIVE;
    assert(obeliskdrv_live(NULL) == STATUS_INVALID_PARAMETER);
    hidden=1; assert(obeliskdrv_live(&state)); hidden=0;
    foreign=1; assert(obeliskdrv_live(&state)); foreign=0;
    scroll=1; assert(obeliskdrv_live(&state)); scroll=0;
    offset=60; assert(obeliskdrv_live(&state)); offset=0;
    window.external=1; assert(obeliskdrv_live(&state)); window.external=0;
    window.menu_cookie++; assert(obeliskdrv_live(&state)); window.menu_cookie--;
    fail_send=1; assert(obeliskdrv_live(&state)); fail_send=0;
    assert(!count);
    uint64_t serial=start();
    answer(serial+1,1); answer(serial,0); finish(0);
    assert(count == 2 && !packets[1].control.kind && !packets[1].serial);
    uint64_t second=start();
    answer(serial,0); answer(second,1); finish(1);
    assert(count == 3 && !obeliskdrv_live(&state) && count == 3);
    offset=11; update_live_controls(3,0);
    assert(count==4 && packets[3].x==13 && packets[3].y==9 && !packets[3].serial);
    hidden=1; update_live_controls(4,0); hidden=0;
    assert(count==5 && !packets[4].control.kind);
    start(); update_live_controls(2,1); finish(0);
    assert(count==7 && !packets[6].control.kind);
    start(); live_disconnect(); finish(0);
    assert(count==8 && obeliskdrv_live(&state));
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()
