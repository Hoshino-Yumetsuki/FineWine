# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline contract tests for the private Win32 child environment, without starting Wine."""

from pathlib import Path
import re
import runpy
import shutil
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
        parser = LAUNCHER[LAUNCHER.index('static BOOL environment_key('):LAUNCHER.index('static BOOL run(')]
        subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-x', 'c', '-', '-o', cls.tool],
                       input=HARNESS.replace('/* parser */', parser).replace('/* launcher */', LAUNCHER[LAUNCHER.index('int wmain('):]),
                       text=True, check=True)

    def launch(self, *tail, data=b'', target=r'C:\Synthetic\Test App.exe', inherited=False, status=0):
        args = [self.tool, target, 'seed' if inherited else 'cwd', 'result', *tail]
        result = subprocess.run(args, input=data, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, status, result.stderr)
        if status:
            self.assertEqual(result.stdout, b'')  # no child and no result publication
        else:
            self.assertEqual(result.stderr, b'')
        self.assertNotIn(b'private', result.stderr)
        return result.stdout

    def check(self, data, valid=False):
        block = self.launch('windows.env', data=data, status=0 if valid else 1)
        self.assertCountEqual(block.split(b'\0'), (data if valid else b'').split(b'\0'))

    def test_only_trusted_tail_controls_child_identity(self):
        # The synthetic target argv always contains a lookalike option, even in legacy mode.
        self.assertEqual(self.launch(), b'<inherit>')
        self.assertEqual(self.launch('windows.env', data=b'Example=private\0'), b'Example=private\0')
        for app in ('1', '42424242', '4294967295'):
            expected = f'SteamAppId={app}\0SteamGameId={app}\0'.encode()
            self.assertEqual(self.launch('--steam-app-id', app), expected)
            data = 'z=\0Example=合成🙂=value\0'.encode()
            self.assertEqual(self.launch('windows.env', '--steam-app-id', app, data=data),
                             'Example=合成🙂=value\0'.encode() + expected + b'z=\0')
        rows = b''.join(f'K{i}=v\0'.encode() for i in range(64))
        block = self.launch('windows.env', '--steam-app-id', '1', data=rows)
        self.assertCountEqual(block.split(b'\0'), (rows + b'SteamAppId=1\0SteamGameId=1\0').split(b'\0'))
        self.launch('windows.env', '--steam-app-id', '1', data=rows + b'K64=v\0', status=1)

    def test_case_insensitive_replacement_preserves_other_inherited_entries(self):
        self.assertEqual(self.launch(inherited=True), b'<inherit>')
        self.assertEqual(self.launch('windows.env', '--steam-app-id', '99', data=b'MyKey=private\0', inherited=True),
                         b'=C:=C:\\work\0MyKey=private\0SteamAppId=99\0SteamAppIdExtra=keep\0SteamGameId=99\0SystemRoot=C:\\windows\0')
        self.assertEqual(self.launch('windows.env', data=b'MyKey=private\0', inherited=True),
                         b'=C:=C:\\work\0MyKey=private\0sTEAMaPPiD=4\0SteamAppIdExtra=keep\0STEAMGAMEID=5\0SystemRoot=C:\\windows\0')

    def test_reject_malformed_or_misplaced_identity_before_reading_files(self):
        flag = '--steam-app-id'
        for invalid in ('', '0', '00', '01', '228980', '0228980', '-1', '+1', ' 1', '1 ', '1\n', '1.0', '1x',
                        '１２', '١', '4294967296', '18446744073709551617', '9' * 100, 'private'):
            for prefix in ([], ['windows.env']):
                with self.subTest(invalid=invalid, prefix=prefix):
                    self.launch(*prefix, flag, invalid, status=2)
        for tail in [(flag,), ('windows.env', flag), ('--other', '1'), ('--STEAM-APP-ID', '1'),
                     ('--steam-app-id=1',), (flag, '1', 'windows.env'), ('', flag, '1'),
                     (flag, flag, '1'), (flag, '1', flag, '2'), ('windows.env', flag, '1', 'extra')]:
            with self.subTest(tail=tail):
                self.launch(*tail, status=2)

    def test_identity_is_not_for_tools_services_or_staged_files(self):
        for path in (r'Windows\System32\services.exe', r'WINDOWS\System32\other.exe', r'FineWineInput\input.exe',
                     r'bin\..\example.exe', r'bin\CMD.exe', 'Steam.exe', 'steamservice.exe', 'fex-x64-launch.exe',
                     'msiexec.exe', 'unins000.exe', 'setup.exe', 'script.bat'):
            with self.subTest(path=path):
                self.launch('--steam-app-id', '7', target='C:\\' + path, status=2)
        self.assertEqual(self.launch(target=r'C:\Windows\System32\cmd.exe'), b'<inherit>')

    @unittest.skipUnless(shutil.which('x86_64-w64-mingw32-gcc'), 'requires the AMD64 probe compiler')
    def test_stripped_guest_image_contains_receipt(self):
        image = self.tool.with_suffix('.exe')
        subprocess.run(['x86_64-w64-mingw32-gcc', '-O2', '-Wall', '-Wextra', '-Werror', '-s', '-o', image,
                        ROOT / 'tests/runtime/fex-x64-launch.c', '-municode'], check=True, timeout=60)
        data = image.read_bytes()
        runpy.run_path(str(ROOT / 'scripts/fex-x64/verify-images.py'))['pe'](data)
        self.assertIn(b'FineWine.SteamAppID.PE.v1\0', data)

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
        for key in ['SteamAppId', 'sTEamGaMeID', 'SteamOverlayGameId', 'STEAM_COMPAT_APP_ID', 'Path', 'WINEDEBUG']:
            data = f'private=1\0{key}=value\0'.encode()
            self.check(data)
            self.launch('windows.env', '--steam-app-id', '7', data=data, status=1)


# Exercise wmain and the production parsers. Stand in for file I/O and Win32;
# no SetEnvironmentVariableW stub: modifying the parent must not compile here.
HARNESS = r'''
#define _POSIX_C_SOURCE 200809L
#include <locale.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <wchar.h>
#include <wctype.h>
typedef int BOOL;
typedef unsigned long DWORD;
typedef wchar_t WCHAR;
enum { LIMIT = 32767, TRUE = 1, FALSE = 0, CP_UTF8 = 65001, MB_ERR_INVALID_CHARS = 8, ERROR_INVALID_DATA = 13,
       ERROR_OUTOFMEMORY = 14, CSTR_LESS_THAN = 1, CSTR_EQUAL = 2, SCS_64BIT_BINARY = 6 };
#define MAXDWORD 4294967295u
#define _wcsicmp wcscasecmp
#define _wcsnicmp wcsncasecmp
#define ARRAYSIZE(a) (sizeof(a)/sizeof(a[0]))
#define GetLastError() 1
static BOOL error(const char *step, int code) { fprintf(stderr, "%s: %d\n", step, code); return FALSE; }
static int MultiByteToWideChar(int cp, int flags, const char *src, int bytes, WCHAR *dst, int limit)
{
    if (cp != CP_UTF8 || flags != MB_ERR_INVALID_CHARS || bytes != (int)strlen(src) + 1) abort();
    size_t n = mbstowcs(dst, src, limit);
    return n < (size_t)limit ? (int)n + 1 : 0;
}
static int CompareStringOrdinal(const WCHAR *a, int n, const WCHAR *b, int m, BOOL ignore_case)
{
    if (!ignore_case || n < 1 || m < 1) abort();
    int cmp = wcsncasecmp(a, b, n < m ? n : m);
    if (!cmp) cmp = n - m;
    return cmp < 0 ? 1 : (cmp > 0 ? 3 : 2);
}
static const WCHAR seed[] = L"=C:=C:\\work\0MYKEY=old\0sTEAMaPPiD=4\0SteamAppIdExtra=keep\0STEAMGAMEID=5\0SystemRoot=C:\\windows\0";
static WCHAR parent[ARRAYSIZE(seed)];
static int seeded, acquired;
static WCHAR *GetEnvironmentStringsW(void) { if (acquired++) abort(); return parent; }
static void FreeEnvironmentStringsW(WCHAR *p) { if (p != parent || --acquired) abort(); }
/* parser */
static BOOL read_input(const WCHAR *path, char *bytes, DWORD capacity, DWORD *count)
{
    if (wcscmp(path, L"windows.env")) abort();
    *count = fread(bytes, 1, capacity, stdin);
    return getchar() == EOF;
}
static BOOL read_utf8(const WCHAR *path, WCHAR *text, int *length)
{
    static const WCHAR args[] = L"--steam-app-id\0private\0";
    if (path[0] != L'C') { *length = 0; *text = 0; return TRUE; }
    size_t size = wcslen(path) + 1;
    if (size + ARRAYSIZE(args) > LIMIT) abort();
    wmemcpy(text, path, size);
    wmemcpy(text + size, args, ARRAYSIZE(args));
    *length = size + ARRAYSIZE(args) - 1;
    return TRUE;
}
static BOOL GetBinaryTypeW(const WCHAR *exe, DWORD *type) { (void)exe; *type = SCS_64BIT_BINARY; return TRUE; }
static BOOL run(const WCHAR *exe, WCHAR *line, const WCHAR *cwd, WCHAR *env, DWORD *code)
{
    (void)exe;
    const WCHAR *tail = wcsstr(line, L" --steam-app-id private");
    if (!tail || wcscmp(tail, L" --steam-app-id private") || *cwd || acquired || env == parent) abort();
    *code = 259;
    if (!env) return printf("<inherit>") > 0;
    if (!*env) abort();
    for (; *env; env += wcslen(env) + 1) if (printf("%ls%c", env, 0) < 0) abort();
    return TRUE;
}
static BOOL publish(const WCHAR *path, DWORD code) { return !wcscmp(path, L"result") && code == 259; }
/* launcher */
int main(int argc, char **argv)
{
    WCHAR *args[16];
    if (!setlocale(LC_CTYPE, "en_US.UTF-8") && !setlocale(LC_CTYPE, "C.UTF-8")) return 2;
    if (argc > (int)ARRAYSIZE(args)) abort();
    for (int i = 0; i < argc; ++i)
    {
        size_t n = strlen(argv[i]) + 1;
        args[i] = malloc(n * sizeof(WCHAR));
        if (!args[i] || mbstowcs(args[i], argv[i], n) >= n) abort();
    }
    seeded = argc > 2 && !strcmp(argv[2], "seed");
    if (seeded) wmemcpy(parent, seed, ARRAYSIZE(seed));
    int status = wmain(argc, args);
    if (acquired || (seeded && wmemcmp(parent, seed, ARRAYSIZE(seed)))) abort();
    for (int i = 0; i < argc; ++i) free(args[i]);
    return status;
}
'''


if __name__ == '__main__':
    unittest.main()
