# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline contract tests for the private Win32 child environment, without starting Wine."""

from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
LAUNCHER = (ROOT / 'tests/runtime/fex-x64-launch.c').read_text()
POLICY = (ROOT / 'finewine-app/Sources/FineWineCore/Runtime/DarwinFEXLaunchPolicy.swift').read_text()


class ChildEnvironment(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.tool = Path(folder.name) / 'env-test'
        parser = LAUNCHER[LAUNCHER.index('static BOOL environment_key('):LAUNCHER.index('static BOOL command_line(')]
        subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-x', 'c', '-', '-o', cls.tool],
                       input=HARNESS.replace('/* parser */', parser), text=True, check=True)

    def check(self, data, valid=False):
        result = subprocess.run([self.tool], input=data, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0 if valid else 1, result.stderr)
        # The stand-in setter records calls on stdout. Even a bad last record must reject
        # the entire file before the launcher sets the first variable.
        self.assertEqual(result.stdout, data if valid else b'')
        self.assertNotIn(b'private', result.stderr)

    def test_runner_records_round_trip_without_shell_or_equals_splitting(self):
        stage = runpy.run_path(str(ROOT / 'scripts/fex-x64/runner.py'))['stage_windows_environment']
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / 'windows.env'
            stage(path.parent, {})
            self.assertFalse(path.exists())
            entries = {'Game_1': '识别🙂 = one=two; $HOME', '_empty': '', 'MixedCase': '"a b"'}
            stage(path.parent, entries)
            data = path.read_bytes()
            self.assertCountEqual(data.split(b'\0'), [f'{k}={v}'.encode() for k, v in entries.items()] + [b''])
            self.check(data, valid=True)

    def test_malformed_tail_never_sets_earlier_variables(self):
        for tail in (b'\0', b'not-terminated=1', b'no_equal\0', b'=empty\0', b'x-y=1\0', b'1x=2\0',
                     b'k=\xff\0', b'k=bad\rline\0', b'k=\xc2\x85\0', b'k=\xe2\x80\xa8\0', b'k=\x7f\0', b'mYKey=2\0'):
            with self.subTest(tail=tail):
                self.check(b'MyKey=private-value\0' + tail)
        self.check(b'')

    def test_utf8_byte_record_and_count_limits(self):
        self.check(b'a' * 64 + b'=' + '🙂'.encode() * 1024 + b'\0', valid=True)
        self.check(b'a' * 65 + b'=1\0')
        self.check(b'a=' + '🙂'.encode() * 1024 + b'x\0')
        rows = b''.join(f'K{i}=v\0'.encode() for i in range(64))
        self.check(rows, valid=True)
        self.check(rows + b'Extra=1\0')
        full = b''.join(f'K{i}='.encode() + b'x' * 4096 + b'\0' for i in range(7))
        full += b'K7=' + b'y' * (32766 - len(full) - 4) + b'\0'
        self.check(full, valid=True)
        self.check(full[:-1] + b'z\0')

    def test_reserved_names_are_case_insensitive_and_match_the_editor(self):
        def names(text):
            return set(re.findall(r'"([A-Z0-9_]+)"', text))

        for swift, c in [('reservedNames', 'reserved'), ('reservedPrefixes', 'prefixes')]:
            swift_names = names(POLICY.split('let ' + swift, 1)[1].split(']', 1)[0])
            c_names = names(LAUNCHER.split(c + '[] = {', 1)[1].split('};', 1)[0])
            self.assertTrue(swift_names)
            self.assertEqual(swift_names, c_names)
        for key in ['Path', 'wInEaRcH', 'WineDllOverrides', 'Processor_Architecture', 'COMSPEC', 'Ld_PreLoad',
                    'FINEWINE_STARRAIL_WORKAROUNDS', 'fexdarwin_bind', 'WINEDEBUG', 'LC_ALL', 'OPENSSL_ia32cap',
                    'webview2_additional_browser_arguments', 'dYld_insert_librAries', '__COMPAT_LAYER']:
            with self.subTest(key=key):
                self.check(f'private=1\0{key}=value\0'.encode())


# Execute the production record parser, substituting only decoding and the Win32 calls.
HARNESS = r'''
#include <locale.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <wchar.h>
typedef int BOOL;
typedef wchar_t WCHAR;
enum { LIMIT = 32767, TRUE = 1, FALSE = 0, CP_UTF8 = 65001, MB_ERR_INVALID_CHARS = 8, ERROR_INVALID_DATA = 13 };
#define ARRAYSIZE(a) (sizeof(a)/sizeof(a[0]))
#define GetLastError() 1
static BOOL error(const char *step, int code) { fprintf(stderr, "%s: %d\n", step, code); return FALSE; }
static int MultiByteToWideChar(int cp, int flags, const char *src, int bytes, WCHAR *dst, int limit)
{
    if (cp != CP_UTF8 || flags != MB_ERR_INVALID_CHARS || bytes != (int)strlen(src) + 1) abort();
    size_t n = mbstowcs(dst, src, limit);
    return n < (size_t)limit ? (int)n + 1 : 0;
}
static BOOL SetEnvironmentVariableW(const WCHAR *name, const WCHAR *value)
{
    return printf("%ls=%ls%c", name, value, 0) > 0;
}
/* parser */
int main(void)
{
    char input[LIMIT + 1];
    if (!setlocale(LC_CTYPE, "en_US.UTF-8") && !setlocale(LC_CTYPE, "C.UTF-8")) return 2;
    size_t count = fread(input, 1, sizeof(input), stdin);
    return apply_environment(input, count) ? 0 : 1;
}
'''


if __name__ == '__main__':
    unittest.main()
