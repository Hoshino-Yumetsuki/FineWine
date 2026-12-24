# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run deterministic thread-alert interleavings against a patched Wine source tree.

Usage: python3 tests/test-thread-alerts.py build/finewine-runtime-src
"""

import argparse
from pathlib import Path
import subprocess
import tempfile

FIXTURE = Path(__file__).parent / 'fixtures/thread-alerts.c'


def futex_branch(source, name):
    function = source.index('NTSTATUS WINAPI ' + name + '(')
    start = source.index('#ifdef USE_FUTEX\n', function) + len('#ifdef USE_FUTEX\n')
    return source[start:source.index('#elif defined(HAVE_KQUEUE)', start)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wine_source', type=Path)
    args = parser.parse_args()
    source = (args.wine_source / 'dlls/ntdll/unix/sync.c').read_text()
    start = source.index('enum tid_alert_state {')
    code = FIXTURE.read_text().replace('/* @states */', source[start:source.index(';', start) + 1])
    for name in ('NtAlertThreadByThreadId', 'NtWaitForAlertByThreadId'):
        code = code.replace('/* @' + name + ' */', futex_branch(source, name))
    with tempfile.TemporaryDirectory(prefix='thread-alerts-') as tmp:
        path = Path(tmp) / 'alerts.c'
        binary = Path(tmp) / 'alerts'
        path.write_text(code)
        subprocess.run(['clang', '-O2', '-Wall', '-Wextra', '-Werror', path, '-o', binary], check=True)
        return subprocess.run([binary], timeout=5).returncode


if __name__ == '__main__':
    raise SystemExit(main())
