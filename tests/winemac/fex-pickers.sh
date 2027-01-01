#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Test a private copy of WSD. The Foundation harness has its own main and
# stand-ins for the color panel, windows, application and buttons.
set -euo pipefail
python3 -IB - "$0" "$@" <<'PY'
import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

here = Path(sys.argv[1]).resolve().parent
repo = here.parents[1]
parser = argparse.ArgumentParser(prog='fex-pickers.sh')
parser.add_argument('--restage', action='store_true', help='refresh current headers on the private copy')
parser.add_argument('wsd', type=Path, help='WSD source through 0027 or already prepared with 0028')
args = parser.parse_args(sys.argv[2:])
with tempfile.TemporaryDirectory(prefix='fw-color-') as tmp:
    work = Path(tmp).resolve()
    wsd = work / 'wsd'
    wsd.mkdir()
    for f in args.wsd.resolve(strict=True).iterdir():
        if f.suffix in ('.h', '.inc', '.m') and f.is_file():
            shutil.copyfile(f, wsd / f.name)
    env = dict(PATH=os.environ['PATH'], HOME=str(work), TMPDIR=str(work), CLANG_MODULE_CACHE_PATH=str(work / 'modules'),
               GIT_CEILING_DIRECTORIES=str(work.parent), GIT_ALLOW_PROTOCOL='', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL='/dev/null', LC_ALL='C')

    def run(*args):
        subprocess.run(args, cwd=work, env=env, check=True, timeout=45)

    host = wsd / 'wsd.m'
    prepared = '#import "FineWinePickers.h"' in host.read_text()
    if not prepared or args.restage:
        run('/bin/bash', repo / 'scripts/fex-x64/stage-pickers.sh', wsd)
    if not prepared:
        run('/usr/bin/git', 'apply', '--whitespace=error', repo / 'patches/fex-darwin/host/0028-native-color.patch')
    for name, source in [('FineWinePickers.h', 'runtime-extras/mac-host'), ('finewine-picker.h', 'scripts/fex-x64')]:
        if (wsd / name).read_bytes() != (repo / source / name).read_bytes():
            sys.exit(f'{name} differs from source; --restage to test the current headers')
    for token in ('FW_WSD_CAP_FILE', 'FW_WSD_CAP_COLOR', 'icon != dockIcon', 'FW_WSD_CAP_ALERT'):
        assert token in host.read_text(), token
    accessory = (wsd / 'FineWinePickerButtons.inc').read_text()
    assert 'FW_PICKER_OK' in accessory and 'FW_PICKER_CANCEL' in accessory
    assert 'keyEquivalent = @"\\r"' in accessory and 'keyEquivalent = @"\\033"' in accessory
    for text in ('@"OK"', '@"Cancel"', 'FINEWINE_PICKER_ANSWER', 'forcedAnswer', 'runModal', 'stopModal'):
        assert text not in accessory + (wsd / 'FineWinePickers.h').read_text(), text
    clang = ['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-Wall', '-Werror', '-Wno-deprecated-declarations']
    run(*clang, '-fsyntax-only', host)
    contents = work / 'Fixture.app/Contents'
    exe = contents / 'MacOS/check'
    exe.parent.mkdir(parents=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleExecutable='check',
        CFBundleIdentifier='org.finewine.tests.pickers', CFBundleDevelopmentRegion='zh-Hans', CFBundlePackageType='APPL')))
    table = contents / 'Resources/zh-Hans.lproj/Localizable.strings'
    table.parent.mkdir(parents=True)
    frameworks = ('Cocoa', 'Metal', 'MetalFX', 'QuartzCore', 'Carbon', 'AudioToolbox', 'CoreAudio', 'IOKit')
    run(*clang, '-O1', '-I', wsd, here / 'fex-pickers.m', wsd / 'FineWineMacHost.m', '-o', exe,
        *(arg for fw in frameworks for arg in ('-framework', fw)))
    assert b'FineWine.Color.WSD.v1\0' in exe.read_bytes()
    table.write_bytes(plistlib.dumps({'FW_PICKER_CANCEL': '取消'}))
    run(exe, '--missing-label')
    table.write_bytes(plistlib.dumps({'FW_PICKER_OK': '确定', 'FW_PICKER_CANCEL': '取消'}))
    run(exe)
PY
