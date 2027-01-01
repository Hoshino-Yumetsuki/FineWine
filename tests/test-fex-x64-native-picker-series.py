#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline 0109 projection, PE pump and real Unix color transport.

Set FEX_PICKER_WINE to a private Wine export through 0021 for actual patch
replay. Optional FEX_PICKER_OBJ (configured Linux tree), FEX_PICKER_LLVM
(llvm-mingw root) and FEX_PICKER_ZIG (zig binary) check individual objects.
Neither Wine nor a Windows program is executed.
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
ADAPTER = SHARED['PICKER']
PATCH, = (ROOT / 'patches/runtime').glob('0109-*.patch')
BRIDGE = ROOT / 'patches/fex-darwin/wine/0022-native-color.patch'


def additions(diff):
    return ''.join(s[1:] for s in diff.splitlines(True) if s.startswith('+') and not s.startswith('+++ '))


def run(work, *args, **kwargs):
    env = dict(PATH=os.environ['PATH'], HOME=str(work), TMPDIR=str(work), LC_ALL='C',
               GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_ALLOW_PROTOCOL='',
               GIT_CEILING_DIRECTORIES=str(work.parent), ZIG_GLOBAL_CACHE_DIR=str(work / 'global'),
               ZIG_LOCAL_CACHE_DIR=str(work / 'local'), CLANG_MODULE_CACHE_PATH=str(work / 'modules'))
    subprocess.run(args, cwd=work, env=env, check=True, timeout=45, **kwargs)


class NativePicker(unittest.TestCase):
    def test_order_and_scope(self):
        queue = [p for p in SHARED['profile']()[1] if p.parent == SHARED['RUNTIME']]
        selected = [p.name[:4] for p in queue if p.name[:4] in ('0056', '0103', '0109', '0137')]
        self.assertEqual(selected, ['0056', '0103', '0109', '0137'])
        for name in ('PANELS', 'ALERT', 'PICKER', 'FONT'):
            for patch, files in SHARED[name]['FILES'].items():
                self.assertEqual(SHARED['FILES'][patch], files)
        self.assertEqual(SHARED['adapter'](PATCH), 'native-picker-series.py')
        self.assertEqual(SHARED['FILES']['0109'], tuple('dlls/comdlg32/' + file for file in
                         ('Makefile.in', 'colordlg.c', 'macpicker.c', 'macpicker.h')))
        ordered = SHARED['BRIDGE']['PATCHES']
        self.assertLess(ordered.index('wine/0021-native-files.patch'), ordered.index('wine/0022-native-color.patch'))
        self.assertTrue({'finewine-picker.h', 'obelisk-picker.h'} <= set(SHARED['BRIDGE']['DRIVER_HEADERS']))
        projection = ADAPTER['adapt'](PATCH)
        self.assertEqual(tuple(re.findall(r'^\+\+\+ b/(.*)$', projection, re.M)), ADAPTER['FILES']['0109'])
        for forbidden in ('FINEWINE_PICKER_ANSWER', 'FINEWINE_NATIVE_PICKERS', 'winemac.drv', 'mac_choose_font',
                          'MACDRV_UNIX_', 'maclook_run_picker', 'TaskDialogIndirect', 'macdrv_alert'):
            self.assertNotIn(forbidden, projection)
        self.assertEqual(additions(BRIDGE.read_text()).count('    obeliskdrv_color,\n'), 2)

    def test_reject_drift(self):
        with tempfile.TemporaryDirectory() as folder:
            other = Path(folder) / 'runtime' / PATCH.name
            other.parent.mkdir()
            text = PATCH.read_text()
            for body in ('', text * 2, text.replace('cc->rgbResult', 'changed'), text.replace('PM_REMOVE', 'changed')):
                other.write_text(body)
                with self.assertRaises(ValueError):
                    ADAPTER['adapt'](other)

    def test_client_and_reader(self):
        unix = additions(BRIDGE.read_text().split('+++ b/dlls/wineobelisk.drv/unixlib.h\n')[1].split('diff --git')[0])
        pe = additions(ADAPTER['adapt'](PATCH).split('+++ b/dlls/comdlg32/macpicker.c\n')[1].split('diff --git')[0])
        code = HARNESS.replace('/* params */', unix[unix.index('enum { OBELISK_COLOR_POLL'):])
        code = code.replace('/* PE */', pe[pe.index('static const char fw_color_pe_marker'):])
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder).resolve()
            run(work, 'cc', '-std=c11', '-Wall', '-Werror', '-O2', '-pthread', '-I', SCRIPTS,
                '-x', 'c', '-', '-o', 'check', text=True, input=code)
            for marker in (b'FineWine.Color.PE.v1\0', b'FineWine.Color.Unix.v1\0'):
                self.assertIn(marker, (work / 'check').read_bytes())
            run(work, work / 'check')

    @unittest.skipUnless(os.environ.get('FEX_PICKER_WINE'), 'set FEX_PICKER_WINE to test an export through 0021')
    def test_replay(self):
        base = Path(os.environ['FEX_PICKER_WINE']).resolve(strict=True)
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder).resolve()
            for name in ('comdlg32', 'wineobelisk.drv'):
                shutil.copytree(base / 'dlls' / name, work / 'dlls' / name)
            for name in ('finewine-picker.h', 'obelisk-picker.h'):
                shutil.copyfile(SCRIPTS / name, work / 'dlls/wineobelisk.drv' / name)
            run(work, 'git', 'apply', '--whitespace=error', '--recount', '-', text=True, input=ADAPTER['adapt'](PATCH))
            run(work, 'git', 'apply', '--whitespace=error', BRIDGE)
            common = work / 'dlls/comdlg32'
            self.assertIn('macpanel.c \\\n\tmacpicker.c', (common / 'Makefile.in').read_text())
            self.assertIn('ret = ChooseColorW(lpcc);', (common / 'colordlg.c').read_text())
            for name in ('macpanel.c', 'fontdlg.c', 'printdlg.c'):
                self.assertEqual((base / 'dlls/comdlg32' / name).read_bytes(), (common / name).read_bytes())
            reader = (work / 'dlls/wineobelisk.drv/obelisk.c').read_text()
            self.assertEqual(reader.count('    obeliskdrv_file,\n    obeliskdrv_color,'), 2)
            for kind in ('FILE', 'ALERT', 'PROGRESS', 'COLOR'):
                self.assertIn('FW_WSD_' + kind + '_EVENT', reader)
            if os.environ.get('FEX_PICKER_OBJ'):
                self.compile_objects(base, work)

    def compile_objects(self, base, work):
        obj = Path(os.environ['FEX_PICKER_OBJ']).resolve(strict=True)
        llvm = Path(os.environ['FEX_PICKER_LLVM']).resolve(strict=True) / 'bin'
        cc = llvm / 'x86_64-w64-mingw32-clang'
        flags = ['-I' + str(obj / 'include'), '-I' + str(base / 'include'), '-D__WINESRC__', '-Wall', '-Werror',
                 '-Wdeclaration-after-statement', '-O2', '-ffunction-sections']
        for name in ('macpicker', 'colordlg'):
            run(work, cc, '-c', f'dlls/comdlg32/{name}.c', '-o', name + '.o', *flags, '-Idlls/comdlg32',
                '-I' + str(base / 'include/msvcrt'), '-D_UCRT', '-D_COMDLG32_', '-D__WINE_PE_BUILD',
                '-Wno-microsoft-enum-forward-reference', '--no-default-config')
        self.assertIn(b'FineWine.Color.PE.v1\0', (work / 'macpicker.o').read_bytes())
        run(work, cc, '-municode', '-Wall', '-Wextra', '-Werror', ROOT / 'tests/runtime/fex-x64-color.c',
            '-o', 'FineWineColor.exe', '-lcomdlg32', '-luser32')
        if os.environ.get('FEX_PICKER_ZIG'):
            run(work, Path(os.environ['FEX_PICKER_ZIG']).resolve(strict=True), 'cc', '-target', 'x86_64-linux-gnu.2.36',
                '-c', 'dlls/wineobelisk.drv/obelisk.c', '-o', 'obelisk.o', *flags, '-DWINE_UNIX_LIB', '-fPIC',
                '-fvisibility=hidden', '-fdata-sections')
            # Scratch link just for section retention; this is not an installed Wine driver.
            run(work, llvm / 'ld.lld', '-shared', '--gc-sections', '--strip-all', 'obelisk.o', '-o', 'check.so')
            self.assertIn(b'FineWine.Color.Unix.v1\0', (work / 'check.so').read_bytes())


HARNESS = r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdint.h>
#include <time.h>
#include <pthread.h>
#include <string.h>
#include "finewine-picker.h"
#undef FW_COLOR_TIMEOUT_MS
#define FW_COLOR_TIMEOUT_MS 20u
#define TRUE 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define STATUS_UNSUCCESSFUL 1
#define STATUS_INVALID_PARAMETER 2
#define STATUS_NOT_SUPPORTED 3
#define STATUS_DEVICE_BUSY 4
#define STATUS_CONNECTION_DISCONNECTED 5
#define STATUS_CANCELLED 6
#define STATUS_IO_TIMEOUT 7
#define C_ASSERT(c) _Static_assert(c,#c)
typedef uint64_t UINT64, unixlib_handle_t;
typedef uint32_t UINT, WPARAM;
typedef int BOOL, NTSTATUS;
typedef void *HWND, *HMODULE;
/* params */
static UINT fw_wsd_caps, begins, ends;
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd);
#include "obelisk-picker.h"

enum mode { PENDING, FAIL, EARLY, BAD_SHOWN, NO_ACK, SEND_ERROR, CHOOSE, CANCEL, QUIT, DISPATCH, DROP };
static enum mode mode;
static struct fw_color_request last;
static void reply(UINT64 token, UINT status, UINT color)
{
    struct fw_color_event ev = {token, status, color};
    unsigned char data[sizeof(ev) + 1];
    memcpy(data+1, &ev, sizeof(ev));
    color_event(data+1, sizeof(ev));
}
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd)
{
    assert(!extra && !size && fd == -1);
    if (type == FW_WSD_COLOR_END) {
        assert(len == 8 && !memcmp(data, &last.token, len));
        ++ends;
        return TRUE;
    }
    assert(type == FW_WSD_COLOR_BEGIN && len == 16);
    memcpy(&last, data, len);
    assert(last.token && last.color <= 0xffffff);
    ++begins;
    if (mode == SEND_ERROR) return FALSE;
    if (mode == NO_ACK) return TRUE;
    if (mode == EARLY) reply(last.token, FW_COLOR_CHOSEN, 2);
    else if (mode == FAIL) reply(last.token, FW_COLOR_FAILED, 0);
    else if (mode == BAD_SHOWN) reply(last.token, FW_COLOR_SHOWN, 42);
    else {
        reply(last.token, FW_COLOR_SHOWN, 0);
        if (mode == CHOOSE) reply(last.token, FW_COLOR_CHOSEN, 0x996633);
        if (mode == CANCEL) reply(last.token, FW_COLOR_CANCELLED, 0);
        if (mode == DROP) color_disconnect(); /* SHOWN + EOF before BEGIN resumes */
    }
    return TRUE;
}

/* Execute the adapter output, stubbing only the imported Win32 APIs. */
#define CC_RGBINIT 1
#define CC_FULLOPEN 2
#define CC_ANYCOLOR 256
#define WM_QUIT 18
#define GA_ROOT 2
#define TRACE(...) ((void)0)
#define GetDesktopWindow() ((void)0)
#define MESSAGE(...) ((void)0)
typedef void *HDC;
static BOOL loaded = TRUE, have_driver = TRUE;
static unsigned acquired, released;
static HDC GetDC(HWND unused) { acquired++; loaded = have_driver; return (HDC)1; }
static void ReleaseDC(HWND unused, HDC dc) { assert(dc == (HDC)1); released++; }
#define GetModuleHandleW(s) (loaded ? (void *)1 : NULL)
#define NtQueryVirtualMemory(proc,mod,info,out,size,written) ((*(out) = 1), 0)
#define HandleToUlong(h) ((UINT)(uintptr_t)(h))
#define __wine_unix_call(handle,id,args) obeliskdrv_color(args)
#define GetAncestor(hwnd,kind) ((void *)0x23456)
#define IsWindow(hwnd) ((hwnd) == (void *)0x23456)
#define IsWindowEnabled(hwnd) enabled
#define EnableWindow(hwnd,value) do { assert(IsWindow(hwnd)); enabled = value; changes++; } while (0)
#define MsgWaitForMultipleObjectsEx(a,b,c,d,e) ((void)0)
#define TranslateMessage(msg) ((void)0)
#define DispatchMessageW(msg) do { assert(!enabled); ++dispatched; reply(last.token, FW_COLOR_CHOSEN, 123); } while (0)
#define PostQuitMessage(v) (quit_posted = (v))
#define COMDLG32_SetCommDlgExtendedError(v) (error_code = (v))
#define PeekMessageW(m,a,b,c,d) next_message(m)
typedef struct { UINT message, wParam; } MSG;
typedef struct { UINT lStructSize; HWND hwndOwner; UINT *lpCustColors; UINT Flags, rgbResult; } CHOOSECOLORW;
static unsigned changes, dispatched, quit_posted, error_code = 1;
static BOOL enabled = TRUE;
static BOOL next_message(MSG *m)
{
    if (mode == QUIT) { m->message = WM_QUIT; m->wParam = 37; return TRUE; }
    if (mode == DISPATCH && !dispatched) { m->message = 1; return TRUE; }
    return FALSE;
}
/* PE */

int main(void)
{
    struct obeliskdrv_color_call a = {.op=FW_WSD_COLOR_BEGIN}, b = a;
    UINT palette[16] = {0};
    CHOOSECOLORW cc = {sizeof(cc), (HWND)1, palette, 3, 0x443322};
    BOOL ret = FALSE;
    assert(!mac_choose_color(&cc, &ret) && !begins);
    fw_wsd_caps = FW_WSD_CAP_COLOR;
    for (unsigned f = 4; f <= 512; f <<= 1) {
        if (f == CC_ANYCOLOR) continue;
        cc.Flags = f;
        assert(!mac_choose_color(&cc, &ret));
    }
    cc.Flags = 3;
    palette[15] = 1;
    assert(!mac_choose_color(&cc, &ret));
    palette[15] = 0;
    assert(!begins);
    for (mode = FAIL; mode <= SEND_ERROR; mode++) {
        assert(!mac_choose_color(&cc, &ret) && !changes && cc.rgbResult == 0x443322);
        assert(ends == begins - (mode == SEND_ERROR));
    }
    mode = CHOOSE;
    assert(mac_choose_color(&cc, &ret) && ret && cc.rgbResult == 0x996633 && enabled && changes == 2);
    assert(last.owner == 0x23456 && last.color == 0x443322 && !error_code);
    mode = CANCEL;
    enabled = FALSE;
    assert(mac_choose_color(&cc, &ret) && !ret && cc.rgbResult == 0x996633 && !enabled && changes == 2);
    enabled = TRUE;
    mode = QUIT;
    assert(mac_choose_color(&cc, &ret) && !ret && enabled && quit_posted == 37 && changes == 4);
    mode = DISPATCH;
    assert(mac_choose_color(&cc, &ret) && ret && cc.rgbResult == 123 && enabled && dispatched == 1);
    mode = CANCEL;
    cc.hwndOwner = NULL; cc.Flags = 0;
    loaded = have_driver = FALSE;
    assert(!mac_choose_color(&cc, &ret) && acquired == 1 && released == 1);
    have_driver = TRUE;
    assert(mac_choose_color(&cc, &ret) && !ret && !last.owner && !last.color && cc.rgbResult == 123);

    assert(acquired == 2 && released == 2);
    mode = PENDING;
    assert(!obeliskdrv_color(&a) && a.token);
    assert(obeliskdrv_color(&b) && !b.token);
    a.op = OBELISK_COLOR_POLL;
    reply(a.token + 1, FW_COLOR_CHOSEN, 4);
    assert(!obeliskdrv_color(&a) && a.status == FW_COLOR_SHOWN);
    reply(a.token, FW_COLOR_CHOSEN, 0x1000000);
    reply(a.token, FW_COLOR_CHOSEN, 0);
    assert(!obeliskdrv_color(&a) && a.status == FW_COLOR_CANCELLED && !a.color);
    a.op = FW_WSD_COLOR_END;
    assert(!obeliskdrv_color(&a) && !obeliskdrv_color(&a));
    assert(!obeliskdrv_color(&b) && b.token != a.token);
    reply(a.token, FW_COLOR_CHOSEN, 123);
    b.op = OBELISK_COLOR_POLL;
    assert(!obeliskdrv_color(&b) && b.status == FW_COLOR_SHOWN);
    color_event(&b.token, sizeof(b.token)); /* truncated event for this token */
    assert(!obeliskdrv_color(&b) && b.status == FW_COLOR_CANCELLED);
    b.op = FW_WSD_COLOR_END;
    assert(!obeliskdrv_color(&b));
    mode = DROP;
    assert(mac_choose_color(&cc, &ret) && !ret && cc.rgbResult == 123);
    assert(!mac_choose_color(&cc, &ret));
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()
