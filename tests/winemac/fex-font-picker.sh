#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Compile the actual WSD, then run only the Foundation fixture in a private copy.
set -euo pipefail
python3 -IB - "$0" "$@" <<'PY'
import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

here = Path(sys.argv[1]).resolve().parent
repo = here.parents[1]
parser = argparse.ArgumentParser(prog='fex-font-picker.sh')
parser.add_argument('--restage', action='store_true', help='use current picker headers in the temporary export')
parser.add_argument('wsd', type=Path, help='WSD source before or after host/0036')
args = parser.parse_args(sys.argv[2:])
with tempfile.TemporaryDirectory(prefix='fw-font-') as tmp:
    work = Path(tmp).resolve()
    wsd = work / 'wsd'
    wsd.mkdir()
    for source in args.wsd.resolve(strict=True).iterdir():
        if source.suffix in ('.m', '.inc', '.h') and not source.is_symlink() and source.is_file():
            shutil.copyfile(source, wsd / source.name)
    env = dict(PATH='/usr/bin:/bin', HOME=str(work), CFFIXED_USER_HOME=str(work), TMPDIR=str(work),
               CLANG_MODULE_CACHE_PATH=str(work / 'modules'), GIT_CEILING_DIRECTORIES=str(work.parent),
               GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', GIT_ALLOW_PROTOCOL='', LC_ALL='C')

    def run(*cmd):
        subprocess.run(cmd, cwd=work, env=env, check=True, timeout=45)

    host = wsd / 'wsd.m'
    prepared = '#import "FineWineFontPicker.h"' in host.read_text()
    if not prepared:
        run('/usr/bin/git', 'apply', '--whitespace=error', repo / 'patches/fex-darwin/host/0036-native-font-picker.patch')
    files = ('FineWinePickers.h', 'FineWineFontPicker.h', 'FineWinePickerButtons.inc', 'FineWineFontButtons.inc',
             'FineWineFontWeight.inc', 'finewine-picker.h')
    previous = {f: (wsd / f).read_bytes() for f in files} if prepared and not args.restage else {}
    run('/bin/bash', repo / 'scripts/fex-x64/stage-pickers.sh', wsd)
    for name, data in previous.items():
        if data != (wsd / name).read_bytes():
            sys.exit(f'{name} differs from source; --restage to test the current headers')
    code = ''.join((wsd / name).read_text() for name in files)
    for text in ('@"OK"', '@"Cancel"', 'FINEWINE_PICKER_ANSWER', 'forcedAnswer', 'runModal', 'stopModal'):
        assert text not in code, text
    clang = ['/usr/bin/clang', '-arch', 'arm64', '-mmacosx-version-min=15.0', '-fobjc-arc', '-O2', '-Wall',
             '-Werror', '-Wno-deprecated-declarations']
    frameworks = ('Cocoa', 'Metal', 'MetalFX', 'QuartzCore', 'Carbon', 'AudioToolbox', 'CoreAudio', 'IOKit')
    link = [wsd / 'FineWineMacHost.m', *(arg for fw in frameworks for arg in ('-framework', fw))]
    binary = work / 'real-wsd'
    run(*clang, host, *link, '-o', binary)
    image = binary.read_bytes()
    for marker in (b'FineWine.Font.WSD.v1\0', b'FineWine.Color.WSD.v1\0'):
        assert marker in image, marker

    contents = work / 'Fixture.app/Contents'
    exe = contents / 'MacOS/check'
    exe.parent.mkdir(parents=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleExecutable='check',
        CFBundleIdentifier='org.finewine.tests.fontpicker', CFBundleDevelopmentRegion='zh-Hans', CFBundlePackageType='APPL')))
    table = contents / 'Resources/zh-Hans.lproj/Localizable.strings'
    table.parent.mkdir(parents=True)
    run(*clang, '-I', wsd, here / 'fex-font-picker.m', *link, '-o', exe)
    for labels in ({'FW_PICKER_CANCEL': '取消'}, {'FW_PICKER_OK': '确定', 'FW_PICKER_CANCEL': '取消'}):
        table.write_bytes(plistlib.dumps(labels))
        result = subprocess.run([exe, *(['--missing-label'] if len(labels) == 1 else [])], cwd=work,
                                env=env, capture_output=True, timeout=15)
        if b'FW_FONT_PRIVATE' in result.stdout + result.stderr:
            sys.exit('fex-font-picker: face leaked to diagnostics')
        if result.returncode:
            sys.stderr.buffer.write(result.stderr)
            sys.exit(f'fex-font-picker: fixture failed ({result.returncode})')
        sys.stdout.buffer.write(result.stdout)
PY
