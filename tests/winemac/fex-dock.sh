#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: tests/winemac/fex-dock.sh [--restage] /prepared/wsd
# Compile and exercise the real dispatch in a private copy; no app or display server.
set -euo pipefail
python3 -IB - "$0" "$@" <<'PY'
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

here = Path(sys.argv[1]).resolve().parent
repo = here.parents[1]
parser = argparse.ArgumentParser(prog='fex-dock.sh')
parser.add_argument('--restage', action='store_true', help='refresh the staged Dock headers in the private copy')
parser.add_argument('wsd', type=Path, help='WSD source through host/0028 or already patched with 0029')
args = parser.parse_args(sys.argv[2:])
with tempfile.TemporaryDirectory(prefix='fw-dock-') as tmp:
    work = Path(tmp).resolve()
    wsd = work / 'wsd'
    wsd.mkdir()
    for source in args.wsd.resolve(strict=True).iterdir():
        if source.suffix in ('.m', '.inc', '.h') and not source.is_symlink() and source.is_file():
            shutil.copyfile(source, wsd / source.name)
    env = dict(PATH=os.environ['PATH'], HOME=str(work), CFFIXED_USER_HOME=str(work), TMPDIR=str(work),
               CLANG_MODULE_CACHE_PATH=str(work / 'modules'), GIT_CEILING_DIRECTORIES=str(work.parent),
               GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', GIT_ALLOW_PROTOCOL='', LC_ALL='C')

    def run(*cmd):
        subprocess.run(cmd, cwd=work, env=env, check=True, timeout=45)

    host = wsd / 'wsd.m'
    patch = repo / 'patches/fex-darwin/host/0029-native-dock.patch'
    if '#import "FineWinePickers.h"' not in host.read_text():
        sys.exit('fex-dock: expected a WSD export including host/0028')
    prepared = '#import "FineWineDock.h"' in host.read_text()
    if not prepared:
        run('/usr/bin/git', 'apply', '--whitespace=error', patch)
    staged = ('FineWineDock.h', 'finewine-dock.h', 'FineWineDockDrawing.inc')
    previous = {name: (wsd / name).read_bytes() for name in staged} if prepared and not args.restage else {}
    run('/bin/bash', repo / 'scripts/fex-x64/stage-dock.sh', wsd)
    for name, content in previous.items():
        if content != (wsd / name).read_bytes():
            sys.exit(f'{name} differs from source; --restage to test the current headers')
    source = host.read_text()
    hello = source.split('case WSD_HELLO:', 1)[1].split('break;', 1)[0]
    assert 'caps |= FW_WSD_CAP_DOCK' in hello and 'query == FW_WSD_CAP_QUERY ?' in hello
    if 'FineWineShell.h' in source:
        assert 'if (fw_shell_enabled()) caps |= FW_WSD_CAP_DOCK | FW_WSD_CAP_SHELL;' in hello
    assert 'if (icon && icon != dockIcon)' in source and source.count('NSApp.applicationIconImage =') == 1
    drawing = (wsd / 'FineWineDockDrawing.inc').read_text()
    assert '[[NSApp applicationIconImage] drawInRect:' in drawing and 'controlAccentColor' in drawing
    assert '[overlay drawInRect:' in drawing
    for token in ('Notification', 'setApplicationIconImage', 'applicationIconImage =', 'getenv('):
        assert token not in drawing + (wsd / 'FineWineDock.h').read_text(), token
    clang = ['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-Wall', '-Werror', '-Wno-deprecated-declarations']
    run(*clang, '-fsyntax-only', host)
    frameworks = ('Cocoa', 'Metal', 'MetalFX', 'QuartzCore', 'Carbon', 'AudioToolbox', 'CoreAudio', 'IOKit')
    exe = work / 'check'
    run(*clang, '-O2', '-I', wsd, here / 'fex-dock.m', wsd / 'FineWineMacHost.m', '-o', exe,
        *(arg for fw in frameworks for arg in ('-framework', fw)))
    assert b'FineWine.Dock.WSD.v1\0' in exe.read_bytes()
    result = subprocess.run([exe], cwd=work, env=env, capture_output=True, timeout=15)
    if result.returncode:
        sys.stderr.buffer.write(result.stderr)
        sys.exit('fex-dock: fixture failed')
    receipts = [line for line in result.stderr.splitlines() if b'Dock progress' in line]
    assert receipts == [b'wsd: native Dock progress accepted'] * 3, 'expected one fixed receipt per connection'
    print(result.stdout.decode().strip())
    print('PASS: three clients, one receipt each, no duplicate on 1000 repeated updates or clear/restart')
PY
