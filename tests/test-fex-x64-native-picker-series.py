#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline 0109 projection, PE pump and real Unix color/font transports.

Set FEX_PICKER_WINE to a private Wine export through 0021 or 0029 (before
0030) for replay. Optional FEX_PICKER_OBJ (configured Linux headers), FEX_PICKER_LLVM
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
FONT_BRIDGE = BRIDGE.with_name('0030-native-font-picker.patch')


def additions(diff):
    return ''.join(s[1:] for s in diff.splitlines(True) if s.startswith('+') and not s.startswith('+++ '))


def section(diff, name):
    return diff.split(f'+++ b/dlls/{name}\n', 1)[1].split('diff --git', 1)[0]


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
                         ('Makefile.in', 'colordlg.c', 'fontdlg.c', 'macpicker.c', 'macpicker.h')))
        ordered = SHARED['BRIDGE']['PATCHES']
        self.assertLess(ordered.index('wine/0021-native-files.patch'), ordered.index('wine/0022-native-color.patch'))
        self.assertLess(ordered.index('wine/0029-frame-units.patch'), ordered.index('wine/' + FONT_BRIDGE.name))
        self.assertTrue({'finewine-picker.h', 'obelisk-picker.h', 'obelisk-font-picker.h'} <=
                        set(SHARED['BRIDGE']['DRIVER_HEADERS']))
        projection = ADAPTER['adapt'](PATCH)
        self.assertEqual(tuple(re.findall(r'^\+\+\+ b/(.*)$', projection, re.M)), ADAPTER['FILES']['0109'])
        for file in ('colordlg.c', 'fontdlg.c', 'macpicker.h'):
            self.assertEqual(section(projection, 'comdlg32/' + file), section(PATCH.read_text(), 'comdlg32/' + file))
        self.assertEqual(projection.count('MsgWaitForMultipleObjectsEx('), 1)
        for forbidden in ('FINEWINE_PICKER_ANSWER', 'FINEWINE_NATIVE_PICKERS', 'winemac.drv', 'L"Regular"', 'L"Bold',
                          'MACDRV_UNIX_', 'maclook_run_picker', 'TaskDialogIndirect', 'macdrv_alert'):
            self.assertNotIn(forbidden, projection)
        self.assertEqual(additions(BRIDGE.read_text()).count('    obeliskdrv_color,\n'), 2)
        font = FONT_BRIDGE.read_text()
        self.assertEqual(re.findall(r'^\+\+\+ b/(.*)$', font, re.M),
                         ['dlls/wineobelisk.drv/unixlib.h', 'dlls/wineobelisk.drv/obelisk.c'])
        self.assertEqual(additions(font).count('    obeliskdrv_font,\n'), 2)
        self.assertIn('FW_WSD_FONT_EVENT) font_event( payload, hdr.len )', additions(font))
        self.assertIn('font_disconnect();', additions(font))
        self.assertNotIn('wsd_read(', (SCRIPTS / 'obelisk-font-picker.h').read_text())

    def test_reject_drift(self):
        with tempfile.TemporaryDirectory() as folder:
            other = Path(folder) / 'runtime' / PATCH.name
            other.parent.mkdir()
            text = PATCH.read_text()
            for body in ('', text * 2, *(text.replace(token, 'changed') for token in
                          ('cc->rgbResult', 'PM_REMOVE', 'ChooseFontA(LPCHOOSEFONTA', 'lf->lfWeight'))):
                other.write_text(body)
                with self.assertRaises(ValueError):
                    ADAPTER['adapt'](other)

    def test_client_and_reader(self):
        params = ''
        for bridge, kind in ((BRIDGE, 'COLOR'), (FONT_BRIDGE, 'FONT')):
            unix = additions(section(bridge.read_text(), 'wineobelisk.drv/unixlib.h'))
            params += unix[unix.index('enum { OBELISK_' + kind + '_POLL'):]
        pe = additions(section(ADAPTER['adapt'](PATCH), 'comdlg32/macpicker.c'))
        code = HARNESS.replace('/* params */', params)
        code = code.replace('/* PE */', pe[pe.index('static const char fw_color_pe_marker'):])
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder).resolve()
            run(work, 'cc', '-std=c11', '-Wall', '-Werror', '-O2', '-pthread', '-I', SCRIPTS,
                '-x', 'c', '-', '-o', 'check', text=True, input=code)
            for kind in ('Color', 'Font'):
                for side in ('PE', 'Unix'):
                    self.assertIn(f'FineWine.{kind}.{side}.v1\0'.encode(), (work / 'check').read_bytes())
            for scenario in ('color', 'font', 'ansi', 'protocol', 'reader', 'disconnect'):
                with self.subTest(scenario=scenario):
                    run(work, work / 'check', scenario)

    @unittest.skipUnless(os.environ.get('FEX_PICKER_WINE'), 'set FEX_PICKER_WINE for private source replay')
    def test_replay(self):
        base = Path(os.environ['FEX_PICKER_WINE']).resolve(strict=True)
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder).resolve()
            for name in ('comdlg32', 'wineobelisk.drv'):
                shutil.copytree(base / 'dlls' / name, work / 'dlls' / name)
            common = work / 'dlls/comdlg32'
            driver = work / 'dlls/wineobelisk.drv'
            projection = ADAPTER['adapt'](PATCH)
            if (common / 'macpicker.c').exists():
                # A color-only release export already has these two unchanged 0109 hunks.
                run(work, 'git', 'apply', '--recount', '-R', '--include=dlls/comdlg32/Makefile.in',
                    '--include=dlls/comdlg32/colordlg.c', '-', text=True, input=projection)
                (common / 'macpicker.c').unlink()
                (common / 'macpicker.h').unlink()
            for name in SHARED['BRIDGE']['DRIVER_HEADERS']:
                shutil.copyfile(SCRIPTS / name, driver / name)
            if 'FW_WSD_COLOR_EVENT' not in (driver / 'obelisk.c').read_text():
                series = SHARED['BRIDGE']['PATCHES']
                for patch in series[series.index('wine/' + BRIDGE.name):series.index('wine/' + FONT_BRIDGE.name)]:
                    run(work, 'git', 'apply', '--whitespace=error', '--include=dlls/wineobelisk.drv/*',
                        ROOT / 'patches/fex-darwin' / patch)
            run(work, 'git', 'apply', '--whitespace=error', '--recount', '-', text=True, input=projection)
            before = (driver / 'obelisk.c').read_text()
            run(work, 'git', 'apply', '--whitespace=error', FONT_BRIDGE)
            self.assertIn('macpanel.c \\\n\tmacpicker.c', (common / 'Makefile.in').read_text())
            self.assertIn('ret = ChooseColorW(lpcc);', (common / 'colordlg.c').read_text())
            for api in ('mac_choose_font', 'mac_choose_font_a'):
                self.assertIn('if (' + api + '( lpChFont, &mac_ret )) return mac_ret;', (common / 'fontdlg.c').read_text())
            for name in ('macpanel.c', 'printdlg.c'):
                self.assertEqual((base / 'dlls/comdlg32' / name).read_bytes(), (common / name).read_bytes())
            reader = (driver / 'obelisk.c').read_text()
            for table in ('__wine_unix_call_funcs', '__wine_unix_call_wow64_funcs'):
                prefix = 'const unixlib_entry_t ' + table + '[] =\n{\n'
                previous = before.split(prefix)[1].split('};')[0]
                self.assertIn(prefix + previous + '    obeliskdrv_font,\n};', reader)
            self.assertEqual(reader.count('    obeliskdrv_file,\n    obeliskdrv_color,'), 2)
            for kind in ('FILE', 'ALERT', 'PROGRESS', 'COLOR', 'FONT'):
                self.assertIn('FW_WSD_' + kind + '_EVENT', reader)
            if os.environ.get('FEX_PICKER_OBJ'):
                self.compile_objects(base, work)
            # Reversing only the original 0109 entry hooks must recover the
            # complete stock Wine fallback (both template paths and callbacks).
            run(work, 'git', 'apply', '-R', '--include=dlls/comdlg32/fontdlg.c', PATCH)
            self.assertEqual((base / 'dlls/comdlg32/fontdlg.c').read_bytes(), (common / 'fontdlg.c').read_bytes())

    def compile_objects(self, base, work):
        obj = Path(os.environ['FEX_PICKER_OBJ']).resolve(strict=True)
        llvm = Path(os.environ['FEX_PICKER_LLVM']).resolve(strict=True) / 'bin'
        cc = llvm / 'x86_64-w64-mingw32-clang'
        flags = ['-I' + str(obj / 'include'), '-I' + str(base / 'include'), '-D__WINESRC__', '-Wall', '-Werror',
                 '-Wdeclaration-after-statement', '-O2', '-ffunction-sections']
        for name in ('macpicker', 'colordlg', 'fontdlg'):
            run(work, cc, '-c', f'dlls/comdlg32/{name}.c', '-o', name + '.o', *flags, '-Idlls/comdlg32',
                '-I' + str(base / 'include/msvcrt'), '-D_UCRT', '-D_COMDLG32_', '-D__WINE_PE_BUILD',
                '-Wno-microsoft-enum-forward-reference', '--no-default-config')
        self.assertIn(b'FineWine.Color.PE.v1\0', (work / 'macpicker.o').read_bytes())
        self.assertIn(b'FineWine.Font.PE.v1\0', (work / 'macpicker.o').read_bytes())
        run(work, cc, '-municode', '-Wall', '-Wextra', '-Werror', ROOT / 'tests/runtime/fex-x64-color.c',
            '-o', 'FineWineColor.exe', '-lcomdlg32', '-luser32')
        run(work, cc, '-municode', '-Wall', '-Wextra', '-Werror', ROOT / 'tests/runtime/fex-x64-font-picker.c',
            '-o', 'FineWineFontPicker.exe', '-lcomdlg32', '-luser32', '-lgdi32')
        if os.environ.get('FEX_PICKER_ZIG'):
            run(work, Path(os.environ['FEX_PICKER_ZIG']).resolve(strict=True), 'cc', '-target', 'x86_64-linux-gnu.2.36',
                '-c', 'dlls/wineobelisk.drv/obelisk.c', '-o', 'obelisk.o', *flags, '-DWINE_UNIX_LIB', '-fPIC',
                '-fvisibility=hidden', '-fdata-sections')
            # Scratch link just for section retention; this is not an installed Wine driver.
            run(work, llvm / 'ld.lld', '-shared', '--gc-sections', '--strip-all', 'obelisk.o', '-o', 'check.so')
            self.assertIn(b'FineWine.Color.Unix.v1\0', (work / 'check.so').read_bytes())
            self.assertIn(b'FineWine.Font.Unix.v1\0', (work / 'check.so').read_bytes())


HARNESS = r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <time.h>
#include <pthread.h>
#include <string.h>
#include "finewine-picker.h"
#undef FW_COLOR_TIMEOUT_MS
#define FW_COLOR_TIMEOUT_MS 20u
#undef FW_FONT_TIMEOUT_MS
static unsigned font_timeout = 20;
#define FW_FONT_TIMEOUT_MS font_timeout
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
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
typedef uint64_t UINT64, unixlib_handle_t;
typedef uint32_t UINT, WPARAM, DWORD;
typedef int BOOL, NTSTATUS;
typedef void *HWND, *HMODULE;
/* params */
C_ASSERT(FW_WSD_CAP_FONT == 0x100 && FW_WSD_CAP_COLOR == 0x10);
C_ASSERT(sizeof(struct fw_font_request) == 96 && offsetof(struct fw_font_request, font) == 20);
C_ASSERT(sizeof(struct fw_font_event) == 88 && offsetof(struct fw_font_event, font) == 12);
C_ASSERT(sizeof(struct fw_font_value) == 76 && offsetof(struct fw_font_value, face) == 12);
static UINT fw_wsd_caps, begins, ends;
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT size, int fd);
#include "obelisk-picker.h"
#include "obelisk-font-picker.h"

enum mode { PENDING, FAIL, EARLY, BAD_SHOWN, NO_ACK, SEND_ERROR, CHOOSE, CANCEL, QUIT, DISPATCH, DROP,
            NO_OWNER, DESTROY, POLL_ERROR, REFUSE_EOF, ASYNC };
static enum mode mode;
static struct fw_color_request last;
static struct fw_font_request sent_font;
static struct fw_font_value choice = {135, 700, 1, {'F', 'o', 'o'}};
static unsigned font_begins, font_ends;
static pthread_t reader;

static void font_reply(UINT64 token, UINT status, struct fw_font_value value)
{
    struct fw_font_event ev = {token, status, value};
    unsigned char data[sizeof(ev) + 1];
    memcpy(data + 1, &ev, sizeof(ev));
    font_event(data + 1, sizeof(ev)); /* socket payload need not be aligned */
}

static void *read_font(void *unused)
{
    struct obeliskdrv_font_call other = {.op=FW_WSD_FONT_BEGIN, .font={120,400,0}};
    assert(obeliskdrv_font(&other) == STATUS_DEVICE_BUSY);
    font_reply(sent_font.token, FW_FONT_SHOWN, (struct fw_font_value){0});
    return NULL;
}

static BOOL send_font(const void *data, UINT len)
{
    UINT64 token;
    assert(len == sizeof(sent_font));
    memcpy(&sent_font, data, len);
    token = sent_font.token;
    assert(token);
    ++font_begins;
    if (mode == SEND_ERROR) return FALSE;
    if (mode == NO_ACK) return TRUE;
    if (mode == ASYNC) return !pthread_create(&reader, NULL, read_font, NULL);
    if (mode == REFUSE_EOF) font_disconnect();
    else if (mode == EARLY) font_reply(token, FW_FONT_CHOSEN, choice);
    else if (mode == FAIL) font_reply(token, FW_FONT_FAILED, (struct fw_font_value){0});
    else if (mode == BAD_SHOWN) font_reply(token, FW_FONT_SHOWN, choice);
    else {
        font_reply(token, FW_FONT_SHOWN, (struct fw_font_value){0});
        if (mode == CHOOSE) font_reply(token, FW_FONT_CHOSEN, choice);
        if (mode == CANCEL) font_reply(token, FW_FONT_CANCELLED, (struct fw_font_value){0});
        if (mode == DROP) font_disconnect();
    }
    return TRUE;
}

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
    if (type == FW_WSD_FONT_BEGIN) return send_font(data, len);
    if (type == FW_WSD_FONT_END) {
        assert(len == sizeof(struct fw_color_key) && !memcmp(data, &sent_font.token, len));
        ++font_ends;
        return TRUE;
    }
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
#define CF_SCREENFONTS 1u
#define CF_INITTOLOGFONTSTRUCT 0x40u
#define CF_LIMITSIZE 0x2000u
#define SCREEN_FONTTYPE 0x2000
#define BOLD_FONTTYPE 0x100
#define ITALIC_FONTTYPE 0x200
#define REGULAR_FONTTYPE 0x400
#define FW_NORMAL 400
#define FW_BOLD 700
#define LF_FACESIZE 32
#define FIELD_OFFSET offsetof
#define ANSI_CHARSET 0
#define DEFAULT_CHARSET 1
#define OUT_DEFAULT_PRECIS 0
#define CLIP_DEFAULT_PRECIS 0
#define DEFAULT_QUALITY 0
#define DEFAULT_PITCH 0
#define FF_DONTCARE 0
#define MB_ERR_INVALID_CHARS 8
#define CP_ACP 0
typedef uint16_t WCHAR;
#define LOGFONT(ch) struct { int32_t lfHeight, lfWidth, lfEscapement, lfOrientation, lfWeight; \
    uint8_t lfItalic, lfUnderline, lfStrikeOut, lfCharSet, lfOutPrecision, lfClipPrecision, lfQuality, lfPitchAndFamily; \
    ch lfFaceName[LF_FACESIZE]; }
typedef LOGFONT(WCHAR) LOGFONTW;
typedef LOGFONT(char) LOGFONTA;
#define CHOOSEFONT(lf) struct { UINT lStructSize; HWND hwndOwner; lf *lpLogFont; int iPointSize; \
    DWORD Flags; uint16_t nFontType; int nSizeMin, nSizeMax; }
typedef CHOOSEFONT(LOGFONTW) CHOOSEFONTW;
typedef CHOOSEFONT(LOGFONTA) CHOOSEFONTA;
static int screen_dpi = 144;
#define GetDeviceCaps(dc,cap) screen_dpi
static int MulDiv(int n, int mul, int div)
{
    assert(n >= 0 && mul > 0 && div > 0);
    int64_t value = ((int64_t)n * mul + div / 2) / div;
    return value > INT32_MAX ? -1 : (int)value;
}
static void lstrcpynW(WCHAR *dest, const WCHAR *src, int n)
{
    while (--n && *src) *dest++ = *src++;
    *dest = 0;
}
/* Model a single-byte ACP, including invalid input, best-fit loss and
 * insufficient output space. No host locale or Windows process required. */
static int MultiByteToWideChar(UINT cp, UINT flags, const char *src, int len, WCHAR *dest, int n)
{
    assert(cp == CP_ACP && len == -1);
    for (int i = 0; i < n; ++i) {
        if ((flags & MB_ERR_INVALID_CHARS) && (unsigned char)src[i] == 0xff) return 0;
        dest[i] = (unsigned char)src[i];
        if (!dest[i]) return i+1;
    }
    return 0;
}
static int WideCharToMultiByte(UINT cp, UINT flags, const WCHAR *src, int len, char *dest, int n, void *def, void *used)
{
    assert(cp == CP_ACP && !flags && len == -1 && !def && !used);
    for (int i = 0; i < n; ++i) {
        if (src[i] == 0x20ac) return 0;
        dest[i] = src[i] <= 255 ? (char)src[i] : '?';
        if (!dest[i]) return i+1;
    }
    return 0;
}
#define WM_QUIT 18
#define GA_ROOT 2
#define TRACE(...) ((void)0)
#define GetDesktopWindow() ((void)0)
#define MESSAGE(fmt,kind,...) ((void)(kind))
typedef void *HDC;
static BOOL loaded = TRUE, have_driver = TRUE;
static unsigned acquired, released;
static HDC GetDC(HWND unused) { acquired++; loaded = have_driver; return (HDC)1; }
static void ReleaseDC(HWND unused, HDC dc) { assert(dc == (HDC)1); released++; }
#define GetModuleHandleW(s) (loaded ? (void *)1 : NULL)
#define NtQueryVirtualMemory(proc,mod,info,out,size,written) ((*(out) = 1), 0)
#define HandleToUlong(h) ((UINT)(uintptr_t)(h))
enum { obeliskdrv_unix_func_color, obeliskdrv_unix_func_font };
static NTSTATUS __wine_unix_call(unixlib_handle_t handle, UINT id, void *args)
{
    assert(handle == 1);
    if (id == obeliskdrv_unix_func_color) return obeliskdrv_color(args);
    assert(id == obeliskdrv_unix_func_font);
    if (mode == POLL_ERROR && ((struct obeliskdrv_font_call *)args)->op == OBELISK_FONT_POLL)
        return STATUS_UNSUCCESSFUL;
    return obeliskdrv_font(args);
}
#define GetAncestor(hwnd,kind) (mode == NO_OWNER ? NULL : (void *)0x23456)
#define IsWindow(hwnd) (!destroyed && (hwnd) == (void *)0x23456)
#define IsWindowEnabled(hwnd) enabled
#define EnableWindow(hwnd,value) do { assert(IsWindow(hwnd)); enabled = value; changes++; } while (0)
#define MsgWaitForMultipleObjectsEx(a,b,c,d,e) ((void)0)
#define TranslateMessage(msg) ((void)0)
#define DispatchMessageW(msg) dispatch()
#define PostQuitMessage(v) (quit_posted = (v))
#define COMDLG32_SetCommDlgExtendedError(v) (error_code = (v))
#define PeekMessageW(m,a,b,c,d) next_message(m)
typedef struct { UINT message, wParam; } MSG;
typedef struct { UINT lStructSize; HWND hwndOwner; UINT *lpCustColors; UINT Flags, rgbResult; } CHOOSECOLORW;
static unsigned changes, dispatched, quit_posted, error_code = 1;
static BOOL enabled = TRUE, destroyed;
static void dispatch(void)
{
    assert(!enabled);
    ++dispatched;
    destroyed = mode == DESTROY;
    if (sent_font.token) font_reply(sent_font.token, FW_FONT_CHOSEN, choice);
    else reply(last.token, FW_COLOR_CHOSEN, 123);
}
static BOOL next_message(MSG *m)
{
    if (mode == QUIT) { m->message = WM_QUIT; m->wParam = 37; return TRUE; }
    if ((mode == DISPATCH || mode == DESTROY) && !dispatched) { m->message = 1; return TRUE; }
    return FALSE;
}
/* PE */

static void test_color(void)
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
}

static void test_font(void)
{
    LOGFONTW lf = {.lfHeight=-24, .lfWeight=600, .lfItalic=1, .lfFaceName={'X', 0xd83d, 0xde00, 0, 'Y'}};
    const DWORD flags = CF_SCREENFONTS | CF_INITTOLOGFONTSTRUCT | CF_LIMITSIZE;
    CHOOSEFONTW cf = {sizeof(cf), (HWND)1, &lf, 87, flags, 7, 8, 24};
    LOGFONTW original = lf;
    BOOL ret = TRUE;

    mode = CHOOSE;
    fw_wsd_caps = FW_WSD_CAP_COLOR; /* no font support on an older WSD */
    assert(!mac_choose_font(&cf, &ret) && !font_begins && !begins);
    fw_wsd_caps = FW_WSD_CAP_FONT;
    for (UINT f = 1; f; f <<= 1) {
        if (f & flags) continue;
        cf.Flags = flags | f;
        assert(!mac_choose_font(&cf, &ret));
    }
    cf.Flags = flags;
    cf.lStructSize--;
    assert(!mac_choose_font(&cf, &ret));
    cf.lStructSize++;
    cf.lpLogFont = NULL;
    assert(!mac_choose_font(&cf, &ret));
    cf.lpLogFont = &lf;
    for (int i = 0; i < 3; ++i) {
        cf.nSizeMin = i == 0 ? 0 : 8;
        cf.nSizeMax = i == 0 ? 24 : i == 1 ? 7 : INT32_MAX;
        assert(!mac_choose_font(&cf, &ret));
    }
    cf.nSizeMax = 24;
    memset(lf.lfFaceName, 1, sizeof(lf.lfFaceName));
    assert(!mac_choose_font(&cf, &ret));
    lf = original; lf.lfFaceName[2] = 0;
    assert(!mac_choose_font(&cf, &ret));
    lf = original; lf.lfHeight = INT32_MIN;
    assert(!mac_choose_font(&cf, &ret));
    lf.lfHeight = INT32_MAX;
    assert(!mac_choose_font(&cf, &ret));
    lf = original; lf.lfWeight = -1;
    assert(!mac_choose_font(&cf, &ret));
    lf = original; lf.lfUnderline = 1;
    assert(!mac_choose_font(&cf, &ret));
    lf = original; screen_dpi = 0;
    assert(!mac_choose_font(&cf, &ret));
    screen_dpi = 144; mode = NO_OWNER;
    assert(!mac_choose_font(&cf, &ret) && !font_begins && !changes);
    for (mode = FAIL; mode <= SEND_ERROR; mode++) {
        assert(!mac_choose_font(&cf, &ret) && ret && !changes && error_code == 1);
        assert(font_ends == font_begins - (mode == SEND_ERROR));
        assert(!memcmp(&lf, &original, sizeof(lf)) && cf.iPointSize == 87 && cf.nFontType == 7);
    }
    mode = DISPATCH;
    assert(mac_choose_font(&cf, &ret) && ret && !error_code && enabled && changes == 2 && dispatched == 1);
    assert(sent_font.owner == 0x23456 && sent_font.min_size == 8 && sent_font.max_size == 24);
    assert(sent_font.font.size == 120 && sent_font.font.weight == 600 && sent_font.font.italic == 1);
    assert(!memcmp(sent_font.font.face, original.lfFaceName, 8) && !sent_font.font.face[4]);
    assert(cf.iPointSize == 135 && cf.nFontType == (SCREEN_FONTTYPE | BOLD_FONTTYPE | ITALIC_FONTTYPE));
    assert(lf.lfHeight == -27 && lf.lfWeight == 700 && lf.lfItalic && lf.lfCharSet == DEFAULT_CHARSET);
    assert(!memcmp(lf.lfFaceName, choice.face, sizeof(choice.face)) && !begins && acquired == released);

    original = lf;
    mode = QUIT;
    assert(mac_choose_font(&cf, &ret) && !ret && enabled && quit_posted == 37 && changes == 4);
    mode = POLL_ERROR;
    assert(mac_choose_font(&cf, &ret) && !ret && enabled && changes == 6);
    mode = CANCEL; enabled = FALSE;
    assert(mac_choose_font(&cf, &ret) && !ret && !enabled && changes == 6);
    assert(!memcmp(&lf, &original, sizeof(lf)) && cf.iPointSize == 135 && !error_code);
    mode = DESTROY; enabled = TRUE; dispatched = 0;
    assert(mac_choose_font(&cf, &ret) && !ret && destroyed && changes == 7);
    assert(font_begins == font_ends + 1); /* only the failed send has no END */
    mode = DROP;
    cf.hwndOwner = NULL;
    assert(mac_choose_font(&cf, &ret) && !ret && !memcmp(&lf, &original, sizeof(lf)));
    assert(!mac_choose_font(&cf, &ret));
}

static void test_ansi(void)
{
    LOGFONTA lf = {.lfFaceName={'A', (char)0xe9, 0}};
    CHOOSEFONTA cf = {sizeof(cf), NULL, &lf, 160, CF_INITTOLOGFONTSTRUCT, 123};
    LOGFONTA saved = lf;
    BOOL ret = TRUE;

    fw_wsd_caps = FW_WSD_CAP_FONT;
    mode = CHOOSE;
    cf.Flags |= 8; /* CF_ENABLEHOOK: do not even read the caller's LOGFONT */
    cf.lpLogFont = (void *)1;
    assert(!mac_choose_font_a(&cf, &ret));
    cf.lpLogFont = &lf; cf.Flags = CF_INITTOLOGFONTSTRUCT;
    memset(lf.lfFaceName, 'x', sizeof(lf.lfFaceName));
    assert(!mac_choose_font_a(&cf, &ret));
    lf = saved; lf.lfFaceName[0] = (char)0xff;
    assert(!mac_choose_font_a(&cf, &ret) && !font_begins);
    lf = saved; mode = FAIL;
    assert(!mac_choose_font_a(&cf, &ret));
    mode = CANCEL;
    assert(mac_choose_font_a(&cf, &ret) && !ret && !error_code);
    assert(!sent_font.owner && sent_font.font.size == 160 && sent_font.font.face[1] == 0xe9);
    mode = CHOOSE;
    choice.face[1] = 0x20ac; /* insufficient space, after a partial conversion */
    assert(mac_choose_font_a(&cf, &ret) && !ret);
    choice.face[1] = 0x4e00; /* best-fit substitution */
    assert(mac_choose_font_a(&cf, &ret) && !ret);
    assert(!memcmp(&lf, &saved, sizeof(lf)) && cf.iPointSize == 160 && cf.nFontType == 123);
    choice = (struct fw_font_value){125, 400, 0, {'B', 0xe9}};
    screen_dpi = 96;
    assert(mac_choose_font_a(&cf, &ret) && ret && !strcmp(lf.lfFaceName, "B\xe9"));
    assert(lf.lfHeight == -17 && lf.lfWeight == 400 && !lf.lfItalic && cf.iPointSize == 125);
    assert(cf.nFontType == (SCREEN_FONTTYPE | REGULAR_FONTTYPE));
    /* No INIT: lpLogFont is output-only, even if it has no terminator. */
    memset(&lf, 0xff, sizeof(lf));
    cf.Flags = 0;
    assert(mac_choose_font_a(&cf, &ret) && ret && !sent_font.font.face[0]);
    assert(sent_font.font.size == 120 && sent_font.font.weight == 400 && !sent_font.font.italic);
    cf.Flags = CF_LIMITSIZE; cf.nSizeMin = 14; cf.nSizeMax = 18;
    choice.size = 180;
    assert(mac_choose_font_a(&cf, &ret) && ret && sent_font.font.size == 140 && cf.iPointSize == 180);
    cf.Flags = CF_INITTOLOGFONTSTRUCT;
    lf.lfHeight = 20; /* 0109 positive cell-height estimate at 96 DPI */
    choice.size = 1; /* would round to zero pixels */
    saved = lf;
    assert(mac_choose_font_a(&cf, &ret) && !ret && sent_font.font.size == 120);
    assert(!memcmp(&lf, &saved, sizeof(lf)) && cf.iPointSize == 180);
    assert(!changes && font_begins == font_ends && acquired == released);
}

static void test_protocol(void)
{
    const struct obeliskdrv_font_call start = {.op=FW_WSD_FONT_BEGIN, .min_size=8, .max_size=24, .font={120,0,0}};
    struct obeliskdrv_font_call a = start, b = start;
    struct obeliskdrv_color_call color = {.op=FW_WSD_COLOR_BEGIN};
    struct fw_font_value bad[] = {
        {0,400,0,{'x'}}, {UINT32_MAX,400,0,{'x'}}, {79,400,0,{'x'}}, {241,400,0,{'x'}},
        {120,1001,0,{'x'}}, {120,400,2,{'x'}}, {120,400,0,{0xd800}}, {120,400,0,{0xdc00}},
        {120,400,0,{0xd800,'x'}}, {120,400,0,{'x'}}, {120,400,0,{0}}
    };
    memset(bad[ARRAY_SIZE(bad)-2].face, 1, sizeof(bad[0].face)); /* unterminated */
    fw_wsd_caps = FW_WSD_CAP_FONT;
    assert(obeliskdrv_color(&color) == STATUS_NOT_SUPPORTED);
    fw_wsd_caps |= FW_WSD_CAP_COLOR;
    for (UINT i = 0; i < ARRAY_SIZE(bad)-1; ++i) {
        b.font = bad[i];
        assert(obeliskdrv_font(&b) == STATUS_INVALID_PARAMETER && !b.token && !font_begins);
    }
    b = start;
    mode = PENDING;
    assert(!obeliskdrv_color(&color) && !obeliskdrv_font(&a) && color.token == a.token && a.token);
    assert(obeliskdrv_font(&b) == STATUS_DEVICE_BUSY && !b.token);
    a.op = OBELISK_FONT_POLL;
    font_reply(a.token + 1, FW_FONT_CHOSEN, choice);
    reply(color.token, FW_COLOR_CHOSEN, 42);
    assert(!obeliskdrv_font(&a) && a.status == FW_FONT_SHOWN);
    color.op = OBELISK_COLOR_POLL;
    assert(!obeliskdrv_color(&color) && color.status == FW_COLOR_CHOSEN && color.color == 42);
    color.op = FW_WSD_COLOR_END;
    assert(!obeliskdrv_color(&color));
    font_event(&a.token, sizeof(a.token)); /* identified, truncated reply */
    assert(!obeliskdrv_font(&a) && a.status == FW_FONT_CANCELLED);
    a.op = FW_WSD_FONT_END;
    assert(!obeliskdrv_font(&a) && !obeliskdrv_font(&a) && font_ends == 1);
    for (UINT i = 0; i < ARRAY_SIZE(bad); ++i) {
        b = start;
        assert(!obeliskdrv_font(&b) && b.token != a.token);
        font_reply(a.token, FW_FONT_CHOSEN, choice);
        assert(!obeliskdrv_font(&a)); /* stale END cannot close b */
        b.op = OBELISK_FONT_POLL;
        assert(!obeliskdrv_font(&b) && b.status == FW_FONT_SHOWN);
        font_reply(b.token, FW_FONT_CHOSEN, bad[i]);
        font_reply(b.token, FW_FONT_CHOSEN, choice); /* terminal state is final */
        assert(!obeliskdrv_font(&b) && b.status == FW_FONT_CANCELLED && !b.font.size && !b.font.face[0]);
        b.op = FW_WSD_FONT_END;
        assert(!obeliskdrv_font(&b));
    }
    b = start;
    assert(!obeliskdrv_font(&b));
    choice = (struct fw_font_value){240,1000,1,{0xd83d,0xde00}};
    font_reply(b.token, FW_FONT_CHOSEN, choice);
    font_reply(b.token, FW_FONT_CANCELLED, (struct fw_font_value){0});
    b.op = OBELISK_FONT_POLL;
    assert(!obeliskdrv_font(&b) && b.status == FW_FONT_CHOSEN && !memcmp(&b.font, &choice, sizeof(choice)));
    b.op = FW_WSD_FONT_END;
    assert(!obeliskdrv_font(&b) && font_begins == font_ends);
}

static void test_disconnect(void)
{
    struct obeliskdrv_font_call a = {.op=FW_WSD_FONT_BEGIN, .font={120,400,0}};
    fw_wsd_caps = FW_WSD_CAP_FONT;
    mode = REFUSE_EOF;
    assert(obeliskdrv_font(&a) == STATUS_CONNECTION_DISCONNECTED && !a.token);
    assert(obeliskdrv_font(&a) == STATUS_CONNECTION_DISCONNECTED && font_begins == 1);
}

static void test_reader(void)
{
    struct obeliskdrv_font_call a = {.op=FW_WSD_FONT_BEGIN, .font={120,400,0}};
    fw_wsd_caps = FW_WSD_CAP_FONT;
    font_timeout = 2000; /* scheduling margin for the separate reader thread */
    mode = ASYNC;
    assert(!obeliskdrv_font(&a) && a.token);
    assert(!pthread_join(reader, NULL));
    a.op = OBELISK_FONT_POLL;
    assert(!obeliskdrv_font(&a) && a.status == FW_FONT_SHOWN);
    font_reply(a.token, FW_FONT_CHOSEN, choice);
    font_disconnect(); /* do not discard a delivered choice */
    assert(!obeliskdrv_font(&a) && a.status == FW_FONT_CHOSEN && a.font.size == choice.size);
    a.op = FW_WSD_FONT_END;
    assert(!obeliskdrv_font(&a) && !font_ends);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    if (!strcmp(argv[1], "color")) test_color();
    else if (!strcmp(argv[1], "font")) test_font();
    else if (!strcmp(argv[1], "ansi")) test_ansi();
    else if (!strcmp(argv[1], "protocol")) test_protocol();
    else if (!strcmp(argv[1], "reader")) test_reader();
    else if (!strcmp(argv[1], "disconnect")) test_disconnect();
    else return 1;
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()
