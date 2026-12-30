#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Build a local, opt-in FineWine runner, never a replacement for bundled Wine."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import gzip
import json
import os
from pathlib import Path
import platform
import plistlib
import runpy
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
TESTS = REPO / 'tests/runtime'
KERNEL = '6.8.0-163-generic'
BASE_MODULES = ('binfmt_misc', 'virtio-rng')
DISPLAY_MODULES = ('virtio_dma_buf', 'virtio-gpu', 'hid', 'hid-generic', 'usbhid',
                   'xhci-pci-renesas', 'xhci-pci')


def run(*cmd, **options):
    subprocess.run(cmd, check=True, **options)


def executable(name):
    path = shutil.which(name)
    if not path:
        raise ValueError(f'not found: {name}')
    path = Path(path).resolve()
    run('/usr/bin/lipo', path, '-verify_arch', 'arm64')
    return path


def vm(output):
    # A stable bundle identity lets macOS present the guest window and route
    # input without rebuilding, renaming or re-signing the FineWine app.
    bundle = output / 'FineWine FEX Guest.app'
    cli = bundle / 'Contents/MacOS/vm'
    cli.parent.mkdir(parents=True)
    info = dict(CFBundleIdentifier='org.finewine.fex-x64.guest', CFBundleName='FineWine FEX Guest',
                CFBundleExecutable='vm', CFBundlePackageType='APPL', CFBundleVersion='1',
                CFBundleShortVersionString='0.1.0', NSHighResolutionCapable=True)
    (bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    run('/usr/bin/xcrun', 'swiftc', '-O', HERE / 'vm.swift', '-o', cli)
    run('/usr/bin/codesign', '-s', '-', '-f', '--entitlements', HERE / 'virtualization.entitlements', bundle)
    run('/usr/bin/codesign', '--verify', '--strict', bundle)
    (output / 'vm').symlink_to(cli.relative_to(output))


def probes(out, graphics):
    cc = executable('x86_64-w64-mingw32-gcc')
    lib = Path(subprocess.check_output([cc, '-print-file-name=libntoskrnl.a'], text=True).strip()).resolve(strict=True)
    ddk = lib.parents[1] / 'include/ddk'
    jobs = [('guest', 'fex-x64-guest.exe', '-ladvapi32'),
            ('driver', 'fex-x64-driver.exe', '-ladvapi32'),
            ('driver', 'orchardfex.sys', '-I' + str(ddk), '-DORCHARD_FEX_DRIVER', '-ffreestanding',
             '-fno-stack-protector', '-nostdlib', '-shared', '-Wl,--subsystem,native,--entry,DriverEntry', '-lntoskrnl'),
            ('launch', 'fex-x64-launch.exe', '-municode'), ('echo', 'fex-x64-echo.exe', '-municode')]
    if graphics:
        jobs.append(('window', 'fex-x64-window.exe', '-lgdi32', '-luser32'))
    check_pe = runpy.run_path(str(HERE / 'verify-images.py'))['pe']

    def compile_one(job):
        name, dest, *flags = job
        run(cc, '-O2', '-Wall', '-Wextra', '-Werror', '-s', '-o', out / dest,
            TESTS / f'fex-x64-{name}.c', *flags)
        check_pe((out / dest).read_bytes())

    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(compile_one, jobs))


def ramdisk(work, output, graphics):
    kernel = work / 'packages/kernel'
    if 'CONFIG_ARM64_4K_PAGES=y' not in (kernel / 'boot' / ('config-' + KERNEL)).read_text().splitlines():
        raise ValueError('the guest kernel must have 4K pages')
    with gzip.open(kernel / 'boot' / ('vmlinuz-' + KERNEL), 'rb') as src, (output / 'kernel').open('xb') as dst:
        shutil.copyfileobj(src, dst)
    root = work / 'init'
    for name in ('bin', 'lib', 'proc', 'sys', 'dev', 'ro', 'input', 'data', 'run', 'root', 'tmp', 'etc'):
        (root / name).mkdir(parents=True)
    shutil.copy(work / 'packages/arm/usr/bin/busybox', root / 'bin/busybox')
    (root / 'bin/sh').symlink_to('busybox')
    shutil.copy(HERE / 'guest-init', root / 'init')
    shutil.copy(HERE / 'guest-run', root)
    shutil.copy(HERE / 'guest-dhcp', root)
    if graphics:
        for name in ('guest-display', 'xorg.conf'):
            shutil.copy(HERE / name, root)
    zstd = executable('zstd')
    for name in BASE_MODULES + (DISPLAY_MODULES if graphics else ()):
        module, = (kernel / 'lib/modules' / KERNEL / 'kernel').rglob(name + '.ko.zst')
        with (root / 'lib' / (name + '.ko')).open('xb') as dst:
            run(zstd, '-dc', module, stdout=dst)
    files = '\n'.join(sorted(str(path.relative_to(root)) for path in root.rglob('*'))) + '\n'
    with (output / 'initrd').open('xb') as dst:
        archive = subprocess.check_output(['/usr/bin/cpio', '-o', '-H', 'newc'], input=files.encode(), cwd=root)
        dst.write(gzip.compress(archive, mtime=0))


def disk(work, output, mkfs):
    packages = work / 'packages'
    data = packages / 'arm'
    (packages / 'wine/opt').rename(data / 'opt')
    x64 = data / 'x64'
    (packages / 'x64').rename(x64)
    # The Ubuntu debs use usrmerge. binfmt starts only the FEX x86-64 matcher.
    (x64 / 'lib').rmdir()
    for name in ('lib', 'lib64'):
        (x64 / name).symlink_to('usr/' + name)
    (work / 'probes/fex-x64-echo.exe').rename(output / 'fex-x64-echo.exe')
    (work / 'probes').rename(data / 'probes')
    for name in ('wine', 'kernel'):
        (packages / name / 'usr/share/doc').rename(data / f'{name}-doc')
    run(sys.executable, '-IB', HERE / 'verify-images.py', data)
    run(mkfs, '-q', '-t', 'ext4', '-m', '0', '-b', '4096', '-F', '-d', data, output / 'runtime.raw', '1800M')


def package(args):
    target = args.output.absolute()
    if os.path.lexists(target):
        raise ValueError('choose a new output directory; this tool never replaces an installation')
    if platform.machine() != 'arm64' or sys.platform != 'darwin':
        raise ValueError('build on Apple Silicon, outside Rosetta')
    mkfs = executable(args.mke2fs)
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.build-fex-', dir=target.parent) as directory:
        work = Path(directory)
        output = work / 'runtime'
        output.mkdir()
        (work / 'probes').mkdir()
        with ThreadPoolExecutor(max_workers=3) as pool:
            swift = pool.submit(vm, output)
            windows = pool.submit(probes, work / 'probes', args.graphics)
            run(sys.executable, '-IB', HERE / 'packages.py', '--cache', args.cache,
                '--output', work / 'packages', *(['--graphics'] if args.graphics else []))
            init = pool.submit(ramdisk, work, output, args.graphics)
            windows.result()
            disk(work, output, mkfs)
            init.result()
            swift.result()
        for name in ('runner.py', 'run-vm', 'verify-images.py', 'seed.py', 'packages.lock.json'):
            shutil.copy(HERE / name, output)
        if args.graphics:
            shutil.copy(HERE / 'graphics.lock.json', output)
        config = {'diskGiB': args.disk_gib, 'mke2fs': str(mkfs), 'graphics': args.graphics}
        (output / 'backend.json').write_text(json.dumps(config, indent=2) + '\n')
        manifest = dict(formatVersion=3, kind='runner', id='fex-linux-x64', version='0.1.0',
                        name='FEX x64 Wine (Linux VM, ' + ('X11' if args.graphics else 'console') + ')',
                        root=str(target.resolve()), runner='runner.py', runnerProtocol=1)
        (output / 'runtime.json').write_text(json.dumps(manifest, indent=2) + '\n')
        run(output / 'runner.py', 'hello')
        output.rename(target)
    print(f'Built {target}. No app or prefix was changed.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='new directory; keep it at this path')
    parser.add_argument('--cache', type=Path, default=REPO / 'build/fex-x64-debs')
    parser.add_argument('--mke2fs', default='mke2fs', help='native arm64 executable, also needed at runtime')
    parser.add_argument('--disk-gib', type=int, default=32, help='sparse state capacity for each new prefix (default 32)')
    parser.add_argument('--graphics', action='store_true', help='include Xorg software display and virtual USB input')
    args = parser.parse_args()
    if not 4 <= args.disk_gib <= 512:
        parser.error('--disk-gib must be in [4, 512]')
    if args.cache.resolve().is_relative_to(args.output.resolve()):
        parser.error('keep the package cache outside the output directory')
    try:
        package(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as e:
        sys.exit(f'build-fex-x64: {e}')


if __name__ == '__main__':
    main()
