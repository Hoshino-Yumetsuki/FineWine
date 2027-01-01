#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# No AppKit session or Wine. Only generated fixtures, never a real HOME or device.
set -euo pipefail
python3 -IB - "$0" "$@" <<'PY'
import argparse
import hashlib
import os
import plistlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

here = Path(sys.argv[1]).resolve().parent
repo = here.parents[1]
parser = argparse.ArgumentParser(prog='fex-files.sh')
parser.add_argument('--restage', action='store_true', help='stage the current headers in a private copy')
parser.add_argument('wsd', type=Path, help='prepared WSD, with or without 0026')
args = parser.parse_args(sys.argv[2:])
with tempfile.TemporaryDirectory(prefix='fw-files-') as tmp:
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

    prepared = '#import "FineWineFiles.h"' in (wsd / 'wsd.m').read_text()
    if args.restage or not prepared:
        print('Testing freshly staged headers in a private copy.', flush=True)
        run('/bin/bash', repo / 'scripts/fex-x64/stage-files.sh', wsd)
    elif (wsd / 'FineWineFiles.h').read_bytes() != (repo / 'runtime-extras/mac-host/FineWineFiles.h').read_bytes():
        print('Note: staging differs from source. Use --restage for current headers.', file=sys.stderr)
    if not prepared:
        run('/usr/bin/git', 'apply', '--whitespace=error', repo / 'patches/fex-darwin/host/0026-native-files.patch')
    assert hashlib.sha256((wsd / 'filepanel.h').read_bytes()).hexdigest() == 'a6f804b78c60ca10ad451a77d73b971e31d4deaa9faee23b8cb111c84ee454fc'
    assert 'FW_WSD_CAP_FILE' in (wsd / 'wsd.m').read_text()
    for file in ('FineWineFiles.h', 'FineWineFileFilters.inc', 'FineWineFilePopup.inc'):
        text = (wsd / file).read_text()
        assert not any(key in text for key in ('FINEWINE_FILE_PANEL_ANSWER', 'forcedAnswer', 'O_CREAT', 'O_TRUNC', 'O_WRONLY', 'O_RDWR'))
    clang = ['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-Wall', '-Werror', '-Wno-deprecated-declarations']
    run(*clang, '-fsyntax-only', wsd / 'wsd.m')
    frameworks = ('Cocoa', 'Metal', 'MetalFX', 'QuartzCore', 'Carbon', 'AudioToolbox', 'CoreAudio', 'IOKit')
    # A real bundle is needed for NSBundle's language negotiation. Launch the
    # CLI directly, not through LaunchServices. No GUI or user defaults change.
    contents = work / 'Fixture.app/Contents'
    exe = contents / 'MacOS/check'
    exe.parent.mkdir(parents=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleExecutable='check',
        CFBundleIdentifier='org.finewine.tests.files', CFBundleDevelopmentRegion='zh-Hans', CFBundlePackageType='APPL')))
    table = contents / 'Resources/zh-Hans.lproj/Localizable.strings'
    table.parent.mkdir(parents=True)
    labels = dict(FW_FILE_OPEN='打开', FW_FILE_OPEN_TITLE='打开文件', FW_FILE_SAVE='保存', FW_FILE_SAVE_AS='另存为',
                  FW_FILE_SELECT_FOLDER='选择文件夹', FW_FILE_CANCEL='取消', FW_FILE_BACK='后退', FW_FILE_UP='上一级',
                  FW_FILE_DOWNLOADS='下载', FW_FILE_NAME='文件名：', FW_FILE_TYPES='文件类型：',
                  FW_FILE_REPLACE='替换', FW_FILE_OVERWRITE='指定文件已经存在。您要替换它吗？')
    run(*clang, '-O0', '-I', wsd, here / 'fex-files.m', wsd / 'FineWineMacHost.m', '-o', exe,
        *(arg for fw in frameworks for arg in ('-framework', fw)))
    root, downloads, outside = (work / name for name in ('C', 'shared', 'C-Sibling'))
    stub = root / 'users/user/Downloads'
    stub.mkdir(parents=True, mode=0o700)
    for folder in [downloads, outside, root / 'Data', root / 'Data/Sub', downloads / 'Sub']:
        folder.mkdir(mode=0o700)
    for path in [root / 'Data/Alpha.TXT', root / 'Data/数据.log', root / 'Data/.hidden', root / 'Data/image.png',
                 downloads / 'OnlyHere.txt', downloads / 'Sub/Item.txt', outside / 'Private.txt']:
        path.write_bytes(b'fixed original')
    for name, dest in [('out', outside), ('in', root / 'Data/Sub'), ('file.txt', outside / 'Private.txt'),
                       ('dangling.txt', outside / 'missing')]:
        (root / 'Data' / name).symlink_to(dest)
    (work / 'linked').symlink_to(root)
    (downloads / 'out').symlink_to(outside)
    (root / 'Data/hard.txt').hardlink_to(outside / 'Private.txt')
    os.mkfifo(root / 'Data/pipe')
    env.update(FINEWINE_FEX_DRIVE_C=str(root), FINEWINE_FEX_DOWNLOADS=str(downloads))
    table.write_bytes(plistlib.dumps({k: v for k, v in labels.items() if k != 'FW_FILE_REPLACE'}))
    run(exe, '--expect-fallback')
    table.write_bytes(plistlib.dumps(labels))
    run(exe)
    assert sorted(p.name for p in outside.iterdir()) == ['Private.txt']
    assert (outside / 'Private.txt').read_bytes() == b'fixed original'
    assert (root / 'Data/Alpha.TXT').read_bytes() == b'fixed original'
    assert not (root / 'Data/Fresh.txt').exists() and not (downloads / 'Sub/Fresh.txt').exists()
    assert not any(stub.iterdir())
PY
