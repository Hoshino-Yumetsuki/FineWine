# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the actual 0137 projection offline, without starting Wine or AppKit."""

import os
from pathlib import Path
import re
import runpy
import shutil
import struct
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
FONT = runpy.run_path(str(ROOT / 'scripts/fex-x64/native-font-series.py'))
PATCH, = (ROOT / 'patches/runtime').glob('0137-*.patch')
SFNS = Path('/System/Library/Fonts/SFNS.ttf')


def additions(hunk):
    return '\n'.join(s[1:] for s in hunk.splitlines() if s.startswith('+') and not s.startswith('+++ ')) + '\n'


def run_c(source, cases, *flags):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / 'test'
        subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', *flags, '-x', 'c', '-', '-o', path],
                       input=source, text=True, cwd=tmp, check=True)
        for args in cases:
            subprocess.run([path, *args], cwd=tmp, check=True, timeout=5)


class NativeFontSeries(unittest.TestCase):
    def test_scope(self):
        files = ('dlls/user32/dialog.c', 'dlls/win32u/font.c')
        self.assertEqual(FONT['SERIES'], ('0137',))
        self.assertEqual(FONT['FILES'], {'0137': files})
        self.assertTrue(FONT['required'](PATCH))
        for other in (ROOT / 'patches/fex-darwin' / PATCH.name, PATCH.with_name('0138-controls.patch')):
            self.assertFalse(FONT['required'](other))
            with self.assertRaises(ValueError):
                FONT['adapt'](other)
        diff = FONT['adapt'](PATCH)
        self.assertEqual(tuple(re.findall(r'^\+\+\+ b/(.+)$', diff, re.M)), files)
        for forbidden in ('winemac.drv', 'CoreText', 'freetype.c', '/System/Library/', 'LoadLibrary', 'RegSetValue'):
            self.assertNotIn(forbidden, diff)
        self.assertNotIn('0x7fff', diff)  # leave NONCLIENTMETRICS alone
        self.assertNotRegex(diff.split('diff --git a/dlls/win32u/font.c')[1], r'\bL"')
        self.assertIn('+    finewine_wine_ui_font_subst();\n     load_gdi_font_subst();', diff)

    def test_rejects_ambiguous_or_changed_inputs(self):
        text = PATCH.read_text()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'runtime' / PATCH.name
            path.parent.mkdir()
            for bad in ('', text * 2, *(text.replace(s, 'changed') for s in (
                    '+++ b/dlls/user32/dialog.c', '+++ b/dlls/win32u/font.c', 'winemac.drv',
                    'info.AllocationBase != dos', 'Wine builtin DLL', 'FINEWINE_MAC_FONT', 'populate_system_links('))):
                path.write_text(bad)
                with self.assertRaises(ValueError):
                    FONT['adapt'](path)

    @unittest.skipUnless(SFNS.is_file(), 'no local SFNS.ttf')
    def test_windows_family_name(self):
        # Read only the SFNT directory and name records, not the glyph data.
        with SFNS.open('rb') as f:
            count = struct.unpack('>4xH6x', f.read(12))[0]
            tables = struct.iter_unpack('>4s4xII', f.read(count * 16))
            offset, size = next((o, n) for tag, o, n in tables if tag == b'name')
            f.seek(offset)
            data = f.read(size)
        _, count, start = struct.unpack_from('>HHH', data)
        records = struct.iter_unpack('>6H', data[6:6 + count * 12])
        names = {data[start + i:start + i + n].decode('utf-16-be')
                 for platform, _, lang, key, n, i in records if (platform, lang, key) == (3, 0x409, 1)}
        self.assertIn('System Font', names)

    def test_builtin_resource_and_fallback(self):
        dialog = FONT['adapt'](PATCH).split('diff --git a/dlls/win32u/font.c')[0]
        _, helpers, select = dialog.split('@@ -')
        decision, create = select.split('hUserFont = CreateFontW( -pixels,')
        self.assertRegex(create, r'\n\+ +face \);')
        policy = additions(decision)
        run_c(COMMON + PE.replace('/* helpers */', additions(helpers)).replace('/* select */', policy),
              [()], '-fshort-wchar')

    def test_unix_substitutions_and_localized_links(self):
        unix = FONT['adapt'](PATCH).split('diff --git a/dlls/win32u/font.c')[1]
        _, helpers, links, _ = unix.split('@@ -')
        # Keep the host's normal 32-bit wchar_t. Each process has its own cached image check.
        run_c(COMMON + UNIX.replace('/* helpers */', additions(helpers)).replace('/* links */', additions(links)),
              [('winecfg.exe', 'builtin', '4'), ('winecfg.exe', 'game', '0'),
               ('notepad.exe', 'game', '0'), ('game.exe', 'builtin', '0')])

    @unittest.skipUnless(os.getenv('FEX_WINE_MERGED_DIR'), 'set FEX_WINE_MERGED_DIR for isolated patch replay')
    def test_merged_source(self):
        base = Path(os.environ['FEX_WINE_MERGED_DIR']).resolve(strict=True)
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            for name in FONT['FILES']['0137']:
                (folder / name).parent.mkdir(parents=True)
                shutil.copyfile(base / name, folder / name)
            env = dict(PATH='/usr/bin:/bin', HOME=tmp, GIT_CEILING_DIRECTORIES=str(folder.parent))
            subprocess.run(['git', 'apply', '--recount', '--whitespace=error', '-'], cwd=folder,
                           env=env, input=FONT['adapt'](PATCH), text=True, check=True)
            dialog = (folder / 'dlls/user32/dialog.c').read_text()
            self.assertIn('is_wine_template( hInst, template.faceName )', dialog)
            self.assertIn('result->faceName = p;', dialog)
            self.assertIn('finewine_wine_ui_font_subst();', (folder / 'dlls/win32u/font.c').read_text())


COMMON = r'''
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#define FALSE 0
#define TRUE 1
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define IMAGE_DOS_SIGNATURE 0x5a4d
typedef int BOOL;
typedef unsigned short WCHAR;
typedef struct { unsigned short e_magic; } IMAGE_DOS_HEADER;
struct image { _Alignas(4) IMAGE_DOS_HEADER dos; char signature[16]; WCHAR face[32]; };
static struct image builtin = {{IMAGE_DOS_SIGNATURE}, "Wine builtin DLL", u"MS Shell Dlg"};
static struct image game = {{IMAGE_DOS_SIGNATURE}, "native", u"MS Shell Dlg"};
static int cmp(const WCHAR *a, const WCHAR *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a - *b;
}
'''

PE = r'''
#define CALLBACK
#define DEFAULT_CHARSET 1
#define MEM_IMAGE 0x1000000
#define LOGPIXELSY 90
#define GetDeviceCaps(dc, cap) dpi
#define MulDiv(a,b,c) (((a) * (b) + (c)/2) / (c))
#define lstrcmpiW cmp
#define lstrcpyW(dst, src) memcpy(dst, src, sizeof(src))
typedef void *HINSTANCE;
typedef uintptr_t ULONG_PTR;
typedef intptr_t LPARAM;
typedef unsigned int DWORD;
typedef int HDC, TEXTMETRICW;
typedef struct { WCHAR lfFaceName[32]; int lfCharSet; } LOGFONTW;
typedef struct { int Type; void *AllocationBase; } MEMORY_BASIC_INFORMATION;
static int driver = 1, off, fonts = 1;
static HINSTANCE GetModuleHandleW(const WCHAR *name) {
    if (!name) return &game;
    assert(!cmp(name, L"wineobelisk.drv"));
    return driver ? &builtin : NULL;
}
static int VirtualQuery(const void *p, MEMORY_BASIC_INFORMATION *m, size_t size) {
    if (p != builtin.face && p != game.face) return 0;
    m->Type = MEM_IMAGE;
    m->AllocationBase = p == builtin.face ? &builtin : &game;
    return size;
}
static int GetEnvironmentVariableW(const WCHAR *name, WCHAR *out, size_t size) {
    assert(!cmp(name, L"FINEWINE_MAC_FONT")); out[0] = '0'; return off;
}
static int EnumFontFamiliesExW(HDC dc, LOGFONTW *lf,
        int (*cb)(const LOGFONTW *, const TEXTMETRICW *, DWORD, LPARAM), LPARAM lp, int flags) {
    assert(dc && !cmp(lf->lfFaceName, L"System Font"));
    if (!fonts) return 1;
    if (fonts < 0) return 0;  /* error without any callback */
    if (fonts == 2) lf->lfFaceName[0] = 'X';
    return cb(lf, NULL, 0, lp);
}
/* helpers */
static void check(HINSTANCE hInst, const WCHAR *resource, HDC dc, int dpi, int expected) {
    struct { int pointSize; const WCHAR *faceName; } template = {8, resource};
    int pixels = MulDiv(template.pointSize, dpi, 72);
    /* select */
    assert(pixels == expected);
    if (expected == 13 || expected == 26) assert(!cmp(face, L"System Font"));
    else assert(face == resource);
}
int main(void) {
    check(&game, game.face, 1, 96, 11);
    check(&builtin, game.face, 1, 96, 11); /* custom template passed via comdlg32 */
    check(&builtin, L"MS Shell Dlg", 1, 96, 11); /* indirect template */
    check(&builtin, builtin.face, 0, 96, 11);
    driver = 0; check(&builtin, builtin.face, 1, 96, 11); driver = 1;
    off = 1; check(&builtin, builtin.face, 1, 96, 11); off = 0;
    for (fonts = -1; fonts <= 2; ++fonts) check(&builtin, builtin.face, 1, 96, fonts == 1 ? 13 : 11);
    fonts = 1; check(&builtin, builtin.face, 1, 192, 26);
    return 0;
}
'''

UNIX = r'''
#define TRACE(...) ((void)0)
#define wcsicmp cmp
typedef struct { unsigned short Length; WCHAR *Buffer; } UNICODE_STRING;
static struct parameters { UNICODE_STRING ImagePathName; } params;
static struct peb { void *ImageBaseAddress; struct parameters *ProcessParameters; } peb = {0, &params};
static struct { struct peb *Peb; } teb = { &peb };
#define NtCurrentTeb() (&teb)
struct gdi_font_family { const WCHAR *family_name; void *replacement; } family = {u"系统字体", NULL};
static int present, substitutions, linked, existing;
static struct gdi_font_family *find_family_from_any_name(const WCHAR *name) {
    assert(!cmp(name, u"System Font")); return present ? &family : NULL;
}
static void add_gdi_font_subst(const WCHAR *from, int a, const WCHAR *to, int b) {
    assert(!cmp(from, u"MS Shell Dlg") || !cmp(from, u"MS Shell Dlg 2") ||
           !cmp(from, u"Tahoma") || !cmp(from, u"MS Sans Serif"));
    assert(!cmp(to, family.family_name)); ++substitutions;
}
static struct { int CodePage; } ansi_cp;
static struct { int substitutes; } font_links_defaults_list[] = {{0}, {1}, {2}, {3}, {4}};
static int find_gdi_font_link(const WCHAR *name) { assert(!cmp(name, family.family_name)); return existing; }
static void populate_system_links(const WCHAR *name, int i) { assert(!cmp(name, family.family_name)); linked = i; }
static const char *setting;
#define getenv(key) setting
/* helpers */
static void load_system_links(void) {
    unsigned int i;
    /* links */
}
int main(int argc, char **argv) {
    WCHAR path[64] = u"C:\\";
    const int pages[] = {1252, 932, 936, 949, 950};
    int len = 3;
    assert(argc == 4 && strlen(argv[1]) < 60);
    for (const char *p = argv[1]; *p; ++p) path[len++] = *p;
    params.ImagePathName = (UNICODE_STRING){len * sizeof(WCHAR), path};
    peb.ImageBaseAddress = !strcmp(argv[2], "builtin") ? &builtin : &game;
    linked = -1;
    finewine_wine_ui_font_subst(); load_system_links(); /* missing font */
    present = 1; family.replacement = &family;
    finewine_wine_ui_font_subst(); load_system_links(); /* alias only */
    family.replacement = NULL; setting = "0";
    finewine_wine_ui_font_subst(); load_system_links(); /* disabled */
    assert(!substitutions && linked == -1);
    setting = NULL; existing = 1;
    finewine_wine_ui_font_subst(); load_system_links();
    assert(substitutions == atoi(argv[3]) && linked == -1);
    existing = 0;
    for (int i = 0; i < 5; ++i) {
        linked = -1; ansi_cp.CodePage = pages[i]; load_system_links(); assert(linked == i);
    }
    return 0;
}
'''


if __name__ == '__main__':
    unittest.main()
