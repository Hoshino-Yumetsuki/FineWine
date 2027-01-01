#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Accept either a progress-enabled baseline or an already staged alert host.
# Operate on private source copies only; the test entry point never starts WSD.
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
parser = argparse.ArgumentParser(prog='fex-alerts.sh')
parser.add_argument('--restage', action='store_true', help='use current renderer and headers in the private copy')
parser.add_argument('wsd', type=Path, help='progress-enabled baseline or prepared WSD')
args = parser.parse_args(sys.argv[2:])
src = args.wsd.resolve(strict=True)
with tempfile.TemporaryDirectory(prefix='fw-alerts-') as tmp:
    work = Path(tmp).resolve()
    wsd = work / 'wsd'
    wsd.mkdir()
    for path in src.iterdir():
        if path.suffix in ('.m', '.h', '.inc') and path.is_file():
            shutil.copyfile(path, wsd / path.name)
    env = dict(PATH=os.environ['PATH'], HOME=str(work), TMPDIR=str(work), LC_ALL='C',
               GIT_CEILING_DIRECTORIES=str(work.parent), GIT_ALLOW_PROTOCOL='', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL='/dev/null', CLANG_MODULE_CACHE_PATH=str(work / 'modules'))

    def run(*args):
        subprocess.run(args, check=True, env=env, cwd=work, timeout=50)

    prepared = '#import "FineWineAlerts.h"' in (wsd / 'wsd.m').read_text()
    if args.restage or not prepared:
        print('Testing current alert sources in a private copy, not a packaged binary.', flush=True)
        run('/bin/bash', repo / 'scripts/fex-x64/stage-alerts.sh', wsd)
    elif (wsd / 'FineWineAlerts.h').read_bytes() != (repo / 'runtime-extras/mac-host/FineWineAlerts.h').read_bytes():
        print('Note: testing a different staged FineWineAlerts.h; --restage tests the current header instead.',
              file=sys.stderr)
    if not prepared:
        run('/usr/bin/git', 'apply', '--whitespace=error', repo / 'patches/fex-darwin/host/0025-native-alerts.patch')
    if 'FW_WSD_CAP_ALERT' not in (wsd / 'wsd.m').read_text():
        sys.exit('missing HELLO alert capability')
    clang = ['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-Wall', '-Werror', '-Wno-deprecated-declarations']
    run(*clang, '-fsyntax-only', wsd / 'wsd.m')
    frameworks = ('Cocoa', 'Metal', 'MetalFX', 'QuartzCore', 'Carbon', 'AudioToolbox', 'CoreAudio', 'IOKit')
    run(*clang, '-O0', '-I', wsd, here / 'fex-alerts.m', wsd / 'FineWineMacHost.m', '-o', work / 'check',
        *(arg for fw in frameworks for arg in ('-framework', fw)))
    run(work / 'check')
PY
