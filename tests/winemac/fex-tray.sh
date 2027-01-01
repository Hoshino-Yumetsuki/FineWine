#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: tests/winemac/fex-tray.sh [--restage] /prepared/wsd
# Only the temporary test process runs. Never launch WSD or a status item.
set -euo pipefail
python3 -IB - "$0" "$@" <<'PY'
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

here = Path(sys.argv[1]).resolve().parent
repo = here.parents[1]
parser = argparse.ArgumentParser(prog='fex-tray.sh')
parser.add_argument('--restage', action='store_true', help='use current tray headers in the private copy')
parser.add_argument('wsd', type=Path, help='prepared WSD through host/0030 or already including 0031')
args = parser.parse_args(sys.argv[2:])
with tempfile.TemporaryDirectory(prefix='fw-tray-') as tmp:
    work = Path(tmp).resolve()
    wsd = work / 'wsd'
    wsd.mkdir()
    for source in args.wsd.resolve(strict=True).iterdir():
        if source.suffix in ('.m', '.inc', '.h') and not source.is_symlink() and source.is_file():
            shutil.copyfile(source, wsd / source.name)
    env = dict(PATH='/usr/bin:/bin', HOME=str(work), CFFIXED_USER_HOME=str(work), TMPDIR=str(work),
               CLANG_MODULE_CACHE_PATH=str(work / 'modules'), GIT_CEILING_DIRECTORIES=str(work.parent),
               GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', GIT_ALLOW_PROTOCOL='',
               GIT_NO_LAZY_FETCH='1', LC_ALL='C')

    def run(*cmd):
        subprocess.run(cmd, cwd=work, env=env, check=True, timeout=45)

    host = wsd / 'wsd.m'
    prepared = '#import "FineWineTray.h"' in host.read_text()
    if not prepared:
        run('/usr/bin/git', 'apply', '--whitespace=error', repo / 'patches/fex-darwin/host/0031-native-tray.patch')
    files = ('FineWineTray.h', 'finewine-tray.h', 'FineWineTrayButton.inc')
    staged = {f: (wsd / f).read_bytes() for f in files} if prepared and not args.restage else {}
    run('/bin/bash', repo / 'scripts/fex-x64/stage-tray.sh', wsd)
    for name, data in staged.items():
        if data != (wsd / name).read_bytes():
            sys.exit(f'{name} differs from source; --restage to test the current headers')
    clang = ['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-Wall', '-Werror', '-Wno-deprecated-declarations']
    run(*clang, '-fsyntax-only', host)
    frameworks = ('Cocoa', 'Metal', 'MetalFX', 'QuartzCore', 'Carbon', 'AudioToolbox', 'CoreAudio', 'IOKit')
    exe = work / 'check'
    run(*clang, '-O2', '-I', wsd, here / 'fex-tray.m', wsd / 'FineWineMacHost.m', '-o', exe,
        *(arg for fw in frameworks for arg in ('-framework', fw)))
    if b'FineWine.Tray.WSD.v1\0' not in exe.read_bytes():
        sys.exit('fex-tray: missing WSD tray marker')
    result = subprocess.run([exe], cwd=work, env=env, capture_output=True, timeout=15)
    if b'FW_TRAY_PRIVATE' in result.stdout + result.stderr:
        sys.exit('fex-tray: tooltip content leaked to diagnostics')
    if result.returncode:
        sys.stderr.buffer.write(result.stderr)
        sys.exit(f'fex-tray: fixture failed ({result.returncode})')
    print(result.stdout.decode().strip())
PY
