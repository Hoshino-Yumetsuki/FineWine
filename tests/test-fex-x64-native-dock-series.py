#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline 0108 client and transport tests. No Wine, WSD or GUI is launched.

Set FEX_DOCK_WINE to a clean Wine 12 export and FEX_DOCK_VOILE to the
Voile Wine checkout for isolated replay of the real driver patch series.
"""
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
SHARED = runpy.run_path(str(SCRIPTS / 'shared-wine.py'))
DOCK = SHARED['DOCK']
DISPLAY = SHARED['BRIDGE']
PATCH, = (ROOT / 'patches/runtime').glob('0108-*.patch')
BRIDGE = ROOT / 'patches/fex-darwin/wine/0023-native-dock.patch'
CLIENT = 'dlls/explorerframe/taskbarlist.c'
DRIVER = 'dlls/wineobelisk.drv'


def replay(work, wine, voile):
    git, pin = DISPLAY['git'], DISPLAY['VOILE']
    git(work, 'init', '-q', '--template=')
    git(voile, 'archive', '--format=tar', '--output=' + str(work / 'driver.tar'), pin.commit, DRIVER)
    subprocess.run(['/usr/bin/tar', '-xf', 'driver.tar'], cwd=work, check=True)
    for name in DISPLAY['DRIVER_HEADERS']:
        shutil.copyfile(SCRIPTS / name, work / DRIVER / name)
    panel, = (ROOT / 'patches/runtime').glob('0056-*.patch')
    git(work, 'apply', '--include=dlls/winemac.drv/filepanel.h', panel)
    (work / 'dlls/winemac.drv/filepanel.h').rename(work / DRIVER / 'filepanel.h')
    for name in DISPLAY['PATCHES']:
        git(work, 'apply', '--include=' + DRIVER + '/*', '--whitespace=error', ROOT / 'patches/fex-darwin' / name)
        if name == 'wine/' + BRIDGE.name:
            break
    (work / CLIENT).parent.mkdir()
    shutil.copyfile(wine / CLIENT, work / CLIENT)
    (work / '0108.patch').write_text(DOCK['adapt'](PATCH))
    git(work, 'apply', '--recount', '--whitespace=error', work / '0108.patch')


class NativeDock(unittest.TestCase):
    def test_projection_and_abi(self):
        self.assertIn(PATCH, SHARED['profile']()[1])
        self.assertEqual(SHARED['adapter'](PATCH), 'native-dock-series.py')
        self.assertEqual(SHARED['FILES']['0108'], (CLIENT,))
        projection = DOCK['adapt'](PATCH)
        self.assertEqual(re.findall(r'^\+\+\+ b/(.*)$', projection, re.M), [CLIENT])
        for forbidden in ('winemac', 'LoadLibrary', 'FINEWINE_', 'GetEnvironmentVariable', 'dock_windows',
                          'Shell_NotifyIcon', 'systray', 'icon_pixels', 'gdi32'):
            self.assertNotIn(forbidden, projection)
        self.assertIn('FineWine.Shell.PE.v1', projection)
        self.assertIn('obeliskdrv_unix_func_badge', projection)
        series = DISPLAY['PATCHES']
        self.assertLess(series.index('wine/0022-native-color.patch'), series.index('wine/' + BRIDGE.name))
        self.assertTrue({'finewine-dock.h', 'obelisk-dock.h'} <= set(DISPLAY['DRIVER_HEADERS']))
        patch = BRIDGE.read_text()
        self.assertEqual(re.findall(r'^\+\+\+ b/(.*)$', patch, re.M), [DRIVER + '/unixlib.h', DRIVER + '/obelisk.c'])
        self.assertEqual(patch.count('     obeliskdrv_color,\n+    obeliskdrv_dock,'), 2)

    def test_reject_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'runtime' / PATCH.name
            path.parent.mkdir()
            text = PATCH.read_text()
            for broken in ('', text * 2, text.replace('10000.0', '100.0'), text.replace('tbpFlags', 'other')):
                path.write_text(broken)
                with self.assertRaises(ValueError):
                    DOCK['adapt'](path)
            path.unlink()
            path.symlink_to(PATCH)
            with self.assertRaises(ValueError):
                DOCK['adapt'](path)

    def test_pe_to_wire(self):
        # Rebuild the new side of each hunk, supplying just the two method
        # signature prefixes outside the diff and mocks for external calls.
        hunks = re.split(r'^@@ .*\n', DOCK['adapt'](PATCH), flags=re.M)[1:]
        client, value, state, badge = (''.join(s[1:] for s in h.splitlines(True) if s.startswith((' ', '+')))
                                for h in hunks)
        client = client[client.index('static const char fw_dock_pe_marker'):client.index('#define WM_WINE_DELETE_TAB')]
        client += 'static int set_value(void *iface, HWND hwnd,\n' + value + 'static int set_state(void *iface,\n' + state
        client += 'static int overlay(void *iface, HWND hwnd,\n' + badge
        unix = BRIDGE.read_text().split('+++ b/' + DRIVER + '/unixlib.h\n')[1].split('diff --git')[0]
        params = ''.join(s[1:] for s in unix.splitlines(True) if s.startswith('+'))
        code = HARNESS.replace('/* params */', params[params.index('enum { OBELISK_DOCK_STATE'):])
        code = code.replace('/* client */', client)
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-O2', '-pthread', '-I', SCRIPTS,
                            '-x', 'c', '-', '-o', 'check'], input=code, text=True, cwd=work, check=True)
            binary = (work / 'check').read_bytes()
            for marker in (b'FineWine.Dock.PE.v1\0', b'FineWine.Dock.Unix.v1\0'):
                self.assertIn(marker, binary)
            subprocess.run([work / 'check'], cwd=work, check=True, timeout=5)

    @unittest.skipUnless(os.getenv('FEX_DOCK_WINE') and os.getenv('FEX_DOCK_VOILE'), 'set Wine and Voile paths for replay')
    def test_replay(self):
        wine = Path(os.environ['FEX_DOCK_WINE']).resolve(strict=True)
        voile = Path(os.environ['FEX_DOCK_VOILE']).resolve(strict=True)
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp).resolve()
            replay(work, wine, voile)
            pe = (work / CLIENT).read_text()
            self.assertEqual(pe.count('update_dock_progress( hwnd,'), 2)
            self.assertIn('obeliskdrv_unix_func_badge', pe)
            self.assertEqual(pe.split('taskbar_list_SetThumbnailTooltip(')[1],
                             (wine / CLIENT).read_text().split('taskbar_list_SetThumbnailTooltip(')[1])
            driver = (work / DRIVER / 'obelisk.c').read_text()
            self.assertEqual(driver.count('    obeliskdrv_color,\n    obeliskdrv_dock,'), 2)
            self.assertIn('    obeliskdrv_unix_func_color,\n    obeliskdrv_unix_func_dock,',
                          (work / DRIVER / 'unixlib.h').read_text())


HARNESS = r'''
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <string.h>
#include "finewine-dock.h"
#define C_ASSERT(c) _Static_assert(c, #c)
#define TRACE(...) ((void)0)
#define S_OK 0
typedef uint32_t UINT, DWORD, TBPFLAG;
typedef uint64_t ULONGLONG, unixlib_handle_t;
typedef uintptr_t HWND, HMODULE, HICON;
typedef const void *LPCWSTR;
struct obeliskdrv_badge_call { UINT owner, icon; };
typedef int NTSTATUS;
enum { STATUS_SUCCESS, STATUS_UNSUCCESSFUL, STATUS_NOT_SUPPORTED, STATUS_INVALID_HANDLE, STATUS_INVALID_PARAMETER };
enum { TBPF_NOPROGRESS=0, TBPF_INDETERMINATE=1, TBPF_NORMAL=2, TBPF_ERROR=4, TBPF_PAUSED=8 };
enum { GA_ROOT, GA_PARENT, obeliskdrv_unix_func_dock, obeliskdrv_unix_func_badge, MemoryWineLoadUnixLib };
/* params */
C_ASSERT(FW_WSD_CAP_DOCK == 0x20 && FW_WSD_DOCK_PROGRESS == 0x46570060);
C_ASSERT(sizeof(struct fw_dock_progress) == 12 && sizeof(struct obeliskdrv_dock_call) == 12);
#define A 0x101234u
#define B 0x205678u
#define REUSED 0x301234u
#define CHILD 0x105432u
#define DESKTOP_CHILD 0x105434u
#define MESSAGE 0x104321u
#define FOREIGN 0x109876u
#define GetCurrentProcessId() 42
#define GetDesktopWindow() 1
#define HandleToUlong(h) ((UINT)(h))
#define ULongToHandle(h) ((HWND)(h))
static DWORD GetWindowThreadProcessId(HWND h, DWORD *pid)
{
    *pid = h == FOREIGN ? 7 : 42;
    return h != 0 && h != 0xdead;
}
#define NtUserGetWindowThread GetWindowThreadProcessId
#define WS_CHILD 0x40000000u
#define GetWindowLongW(h,idx) ((h) == DESKTOP_CHILD ? WS_CHILD : 0)
#define NtUserGetWindowLongW GetWindowLongW
static HWND GetAncestor(HWND h, UINT kind)
{
    if (h == CHILD) return A;
    if (kind == GA_ROOT) return h == (A & 0xffff) ? A : h;
    return h == MESSAGE ? 3 : GetDesktopWindow();
}
static int is_toplevel(HWND h) { return h != 1 && GetAncestor(h, GA_PARENT) == 1; }
static UINT fw_wsd_caps, sent, calls, failed, last[3];
static pthread_mutex_t win_lock = PTHREAD_MUTEX_INITIALIZER;
struct obelisk_win { HWND hwnd; UINT created, menu_cookie, dock_state, dock_value; };
static struct obelisk_win windows[] = {{A,1,9}, {B,1,10}, {CHILD,1,1}, {DESKTOP_CHILD,1,1}, {MESSAGE,1,1}, {FOREIGN,1,1}};
static struct obelisk_win *get_win(HWND h)
{
    for (unsigned i = 0; i < sizeof(windows)/sizeof(*windows); ++i)
        if (windows[i].hwnd == h) return &windows[i];
    return NULL;
}
static int wsd_send(UINT type, const void *payload, UINT size, const void *extra, UINT len, int fd)
{
    assert(type == FW_WSD_DOCK_PROGRESS && size == sizeof(last) && !extra && !len && fd == -1);
    assert(pthread_mutex_trylock(&win_lock) == EBUSY);
    if (failed) return 0;
    memcpy(last, payload, size);
    ++sent;
    return 1;
}
#include "obelisk-dock.h"
static UINT driver_loaded = 1, query_failure, badges;
#define GetModuleHandleW(name) driver_loaded
#define GetCurrentProcess() 0
#define NtQueryVirtualMemory(p,m,q,h,n,r) (*(h) = 17, query_failure)
static NTSTATUS __wine_unix_call(unixlib_handle_t lib, UINT op, void *arg)
{
    if (op == obeliskdrv_unix_func_badge) {
        struct obeliskdrv_badge_call *call = arg;
        assert(lib == 17 && call->owner == A && call->icon == (badges ? 0 : 23));
        ++badges;
        return STATUS_SUCCESS;
    }
    assert(lib == 17 && op == obeliskdrv_unix_func_dock);
    ++calls;
    return obeliskdrv_dock(arg);
}
/* client */
#define VALUE(h,n,d) assert(set_value(NULL,h,n,d) == S_OK)
#define STATE(h,s) assert(set_state(NULL,h,s) == S_OK)
#define DIRECT(h,op,v) obeliskdrv_dock(&(struct obeliskdrv_dock_call){h,op,v})
static void expect(UINT owner, UINT state, UINT value)
{
    assert(sent == 1 && last[0] == owner && last[1] == state && last[2] == value);
    sent = 0;
}
int main(void)
{
    HWND bad[] = {0, 0xdead, A & 0xffff, CHILD, DESKTOP_CHILD, MESSAGE, FOREIGN};
    for (unsigned i = 0; i < sizeof(bad)/sizeof(*bad); ++i) VALUE(bad[i], 1, 2);
    for (unsigned i = 0; i < sizeof(bad)/sizeof(*bad); ++i) assert(overlay(NULL, bad[i], 23, NULL) == S_OK);
    assert(!badges && overlay(NULL, A, 23, NULL) == S_OK && overlay(NULL, A, 0, NULL) == S_OK && badges == 2);
    STATE(A, 3);
    driver_loaded = 0; VALUE(A, 1, 2); driver_loaded = 1;
    query_failure = 1; STATE(A, 2); query_failure = 0;
    assert(!calls && !sent);
    fw_wsd_caps = 0x1f;
    STATE(A, 8);
    assert(calls == 1 && DIRECT(A, OBELISK_DOCK_STATE, 8) == STATUS_NOT_SUPPORTED);
    fw_wsd_caps = FW_WSD_CAP_DOCK;
    for (unsigned i = 0; i < sizeof(bad)/sizeof(*bad); ++i)
        assert(DIRECT(bad[i], OBELISK_DOCK_STATE, 2) == STATUS_INVALID_HANDLE);
    assert(obeliskdrv_dock(NULL) == STATUS_INVALID_PARAMETER);
    assert(DIRECT(A, 99, 0) == STATUS_INVALID_PARAMETER);
    assert(DIRECT(A, OBELISK_DOCK_STATE, 3) == STATUS_INVALID_PARAMETER);
    assert(DIRECT(A, OBELISK_DOCK_VALUE, 10001) == STATUS_INVALID_PARAMETER);
    windows[0].created = 0; VALUE(A, 1, 2); windows[0].created = 1;
    windows[0].menu_cookie = 0; STATE(A, 8); windows[0].menu_cookie = 9;
    assert(!sent && !windows[0].dock_state && !windows[0].dock_value);
    VALUE(A, 1, 3); expect(A, 2, 3333);
    STATE(B, 1); expect(B, 1, 0);
    VALUE(B, UINT64_MAX / 2, UINT64_MAX); expect(B, 2, 5000);
    STATE(A, 8); expect(A, 8, 3333);
    VALUE(A, 99, 0); expect(A, 8, 0);
    STATE(A, 4); expect(A, 4, 0);
    VALUE(A, UINT64_MAX, 1); expect(A, 4, 10000);
    STATE(A, 0); expect(A, 0, 0);
    STATE(A, 2); expect(A, 2, 10000);
    STATE(B, 1); expect(B, 1, 5000);
    VALUE(B, 1, 1); expect(B, 2, 10000);
    VALUE(B, 1, 1); expect(B, 2, 10000); /* identical update still changes recency */
    windows[0] = (struct obelisk_win){REUSED,1,13}; /* destroyed slot, same low word */
    VALUE(A, 1, 2);
    assert(!sent);
    STATE(REUSED, 8); expect(REUSED, 8, 0);
    failed = 1;
    assert(DIRECT(REUSED, OBELISK_DOCK_STATE, 0) == STATUS_UNSUCCESSFUL);
    VALUE(B, 1, 5);
    assert(!sent && !pthread_mutex_trylock(&win_lock));
    pthread_mutex_unlock(&win_lock);
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()
