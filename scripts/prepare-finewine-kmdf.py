#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Create a new developer workspace for one trusted, locally built KMDF image.

Never updates a prefix or edits the runtime. A failed workspace is left for
inspection; only a successful cold readback with an unchanged runtime produces
kmdf.json.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


PROVIDER = 'Wdf01000'
IMAGE = r'C:\windows\system32\drivers\Wdf01000.sys'
CONTROL = r'HKLM\System\CurrentControlSet'
SERVICE = CONTROL + r'\Services\Wdf01000'
VERSIONS = CONTROL + r'\Control\Wdf\Kmdf\KmdfLibrary\Versions'
MAPPING = VERSIONS + r'\1'
NATIVE = Path('lib/wine/aarch64-windows')
RUNTIME_BINARIES = (
    'bin/wine', 'bin/wineserver',
    'lib/wine/aarch64-unix/ntdll.so', 'lib/wine/aarch64-unix/wine',
    *(f'{NATIVE}/{name}' for name in ('ntdll.dll', 'ntoskrnl.exe', 'services.exe', 'winedevice.exe', 'wdfldr.sys')),
)
FEX_BINARIES = (f'{NATIVE}/xtajit64.dll', f'{NATIVE}/xtajit64.dll.winestub')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def provider_bytes(path, arch, digest):
    require(stat.S_ISREG(path.lstat().st_mode), 'expected a local regular provider file')
    data = path.read_bytes()
    require(hashlib.sha256(data).hexdigest() == digest, 'provider SHA-256 mismatch')
    # Examine the same bytes that will be installed, not a second read by name.
    info = subprocess.run(['llvm-readobj', '--file-headers', '--coff-imports', '-'],
                          input=data, stdout=subprocess.PIPE, check=True, timeout=30).stdout.decode('utf-8')
    fmt = {'arm64': 'COFF-ARM64', 'amd64': 'COFF-x86-64'}[arch]
    require(re.findall(r'^\s*Format: (\S+)', info, re.M) == [fmt] and
            '  Magic: 0x20B\n' in info and '  Subsystem: IMAGE_SUBSYSTEM_NATIVE (0x1)\n' in info,
            'expected a native PE32+ provider matching the driver architecture')
    require(re.search(r'^Import \{\n  Name: wdfldr\.sys\n[^}]*?^  Symbol: WdfRegisterLibrary \(\d+\)$',
                      info, re.I | re.M), 'missing WdfRegisterLibrary import from wdfldr.sys')
    return data


def runtime_file(rt, name):
    path = rt / name
    require(not path.is_symlink() and path.is_file() and path.resolve(strict=True).is_relative_to(rt),
            f'invalid runtime file: {name}')
    return path


def check_runtime(rt, arch):
    # Bind the exact bytes used for the identity and provisioning checks.
    manifest = runtime_file(rt, 'runtime.json').read_bytes()
    meta = json.loads(manifest)
    require(isinstance(meta, dict) and meta.get('architecture') == 'arm64' and
            isinstance(meta.get('id'), str) and meta['id'], 'expected a standalone ARM64 runtime')
    data = rt / 'share/wine'
    inf = runtime_file(rt, 'share/wine/wine.inf')
    require(inf.resolve() == inf, 'invalid wine.inf')
    contents = inf.read_bytes()
    require(not re.search(rb'Wdf01000|Kmdf', contents, re.I) and
            not os.path.lexists(data / 'kmdf'), 'need an unprovisioned Wine installation')
    for target in ('aarch64-windows', 'i386-windows'):
        require(not os.path.lexists(rt / 'lib/wine' / target / 'Wdf01000.sys'), 'provider already present')

    hashes = {'runtime.json': hashlib.sha256(manifest).hexdigest(),
              'share/wine/wine.inf': hashlib.sha256(contents).hexdigest()}
    for name in RUNTIME_BINARIES + (FEX_BINARIES if arch == 'amd64' else ()):
        path = runtime_file(rt, name)
        if name.startswith('bin/'):
            require(path.resolve() == path and os.access(path, os.X_OK), f'invalid {name}')
        digest = hashlib.sha256()
        with path.open('rb') as f:
            while chunk := f.read(1024 * 1024):
                digest.update(chunk)
        hashes[name] = digest.hexdigest()
    return meta['id'], hashes


def create_workspace(rt, out):
    require(out.name not in ('', '.', '..') and not os.path.lexists(out), 'output must not exist')
    out = out.parent.resolve(strict=True) / out.name
    # Compare filesystem identities too: macOS can resolve alternate spellings
    # of the same directory on a case-insensitive volume.
    for parent in out.parents:
        require(not parent.samefile(rt), 'output must be outside the runtime')
        require(not any(os.path.lexists(parent / name) for name in ('system.reg', 'dosdevices', '.update-timestamp')),
                'output must be outside existing prefixes')
    out.mkdir(mode=0o700)
    for name in ('home', 'tmp', 'pfx', 'pfx/drive_c', 'pfx/dosdevices'):
        (out / name).mkdir(mode=0o700)
    # Creating dosdevices before Wine runs avoids its default host-root Z: drive.
    (out / 'pfx/dosdevices/c:').symlink_to('../drive_c')
    return out


def readback(status, service, mapping):
    for field, value in [('TYPE', '1'), ('STATE', '1'), ('WIN32_EXIT_CODE', '1077'), ('SERVICE_EXIT_CODE', '0')]:
        require(re.search(rf'^\s*{field}\s*:\s*{value}(?:\s|$)', status, re.M),
                f'expected an unstarted kernel service: {field}')
    for text, name, kind, value in [(service, 'Type', 'REG_DWORD', '0x1'),
                                     (service, 'Start', 'REG_DWORD', '0x3'),
                                     (service, 'ErrorControl', 'REG_DWORD', '0x1'),
                                     (service, 'ImagePath', 'REG_EXPAND_SZ', IMAGE),
                                     (mapping, 'Service', 'REG_SZ', PROVIDER)]:
        rows = [line.split(None, 2) for line in text.splitlines() if line.split()[:1] == [name]]
        require(rows == [[name, kind, value]], f'unexpected persisted value: {name}')


def provision(rt, out, data):
    prefix = out / 'pfx'
    c = prefix / 'drive_c'
    identity = prefix.stat()
    ipc = Path('/tmp').resolve() / f'.wine-{os.getuid()}' / f'server-{identity.st_dev:x}-{identity.st_ino:x}'
    require(not os.path.lexists(ipc), 'pre-existing server identity')
    env = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin', HOME=str(out / 'home'), CFFIXED_USER_HOME=str(out / 'home'),
               TMPDIR=str(out / 'tmp') + '/', LANG='C', LC_ALL='C', WINEPREFIX=str(prefix),
               WINESERVER=str(rt / 'bin/wineserver'), DYLD_FALLBACK_LIBRARY_PATH=f'{rt}/lib:/usr/lib',
               WINEDEBUG=os.environ.get('WINEDEBUG', '-all'), FINEWINE_WINEBOOT_WAIT='0',
               FINEWINE_DOCK_NAMES='0', FINEWINE_GAME_PRESENCE='0',
               WINEDLLOVERRIDES='winemenubuilder.exe=d;mscoree=d;mshtml=d', WINEMSYNC='1')

    def run(*args, server=False, expected=0):
        require(prefix.resolve() == prefix and os.path.samestat(identity, prefix.lstat()) and
                c.resolve() == c and (prefix / 'dosdevices/c:').resolve() == c and
                not os.path.lexists(prefix / 'dosdevices/z:'), 'workspace changed during setup')
        binary = rt / 'bin' / ('wineserver' if server else 'wine')
        result = subprocess.run([binary, *args], cwd=c, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, timeout=90)
        require(result.returncode == expected, f'{binary.name} {args} returned {result.returncode}, expected {expected}')
        return result.stdout.decode('ascii', 'replace')

    def drain():
        run('-w', server=True)
        require(not os.path.lexists(ipc / 'socket'), 'private server still active')

    run('wineboot', '--init')
    drain()
    system = c / 'windows/system32'
    drivers = system / 'drivers'
    dest = drivers / 'Wdf01000.sys'
    wow = c / 'windows/syswow64/drivers/Wdf01000.sys'
    require(drivers.resolve() == drivers and (prefix / '.update-timestamp').is_file(), 'incomplete initialization')
    for path in (system / 'ntdll.dll', system / 'ntoskrnl.exe', drivers / 'wdfldr.sys'):
        require(path.resolve() == path and path.read_bytes() == runtime_file(rt, NATIVE / path.name).read_bytes(),
                f'wrong installed {path.name}')
    require(not os.path.lexists(wow) and not os.path.lexists(dest), 'existing framework image')
    run('-p4', server=True)
    # No upgrades. Check both SCM and the registry; Wine reports only the low
    # byte of ERROR_SERVICE_DOES_NOT_EXIST through the Unix process status.
    try:
        run('sc', 'query', PROVIDER, expected=1060 % 256)
        run('reg', 'query', SERVICE, expected=1)
        run('reg', 'query', VERSIONS, expected=1)
        require(drivers.resolve() == drivers, 'drivers directory changed')
        with dest.open('xb') as f:
            f.write(data)
        run('sc', 'create', PROVIDER, 'type=', 'kernel', 'start=', 'demand', 'error=', 'normal', 'binPath=', IMAGE)
        run('reg', 'add', MAPPING, '/v', 'Service', '/t', 'REG_SZ', '/d', PROVIDER)
    finally:
        drain()
    run('-p4', server=True)
    try:
        readback(run('sc', 'query', PROVIDER), run('reg', 'query', SERVICE), run('reg', 'query', MAPPING))
    finally:
        drain()
    require(not os.path.lexists(prefix / '.finewine-apps'), 'unexpected per-program bundles during setup')
    require(not os.path.lexists(wow) and dest.resolve() == dest and dest.stat().st_nlink == 1 and
            dest.read_bytes() == data, 'installed framework differs from the input')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime', type=Path)
    parser.add_argument('provider', type=Path)
    parser.add_argument('output', type=Path, help='new directory outside the runtime; its parent must exist')
    parser.add_argument('--arch', required=True, choices=('arm64', 'amd64'), help='driver architecture')
    parser.add_argument('--sha256', required=True, help='expected SHA-256 from the trusted build')
    args = parser.parse_args()
    try:
        rt = args.runtime.resolve(strict=True)
        runtime_id, runtime_files = check_runtime(rt, args.arch)
        data = provider_bytes(args.provider, args.arch, args.sha256)
        out = create_workspace(rt, args.output)
        provision(rt, out, data)
        require(check_runtime(rt, args.arch) == (runtime_id, runtime_files), 'runtime changed during setup')
        # The marker alone signals success. Publish it complete, without replacing an existing file.
        pending = out / '.kmdf.json.tmp'
        with pending.open('x') as f:
            json.dump(dict(runtime=runtime_id, arch=args.arch, sha256=args.sha256,
                           formatVersion=1, runtimeFiles=runtime_files), f, indent=2)
            f.write('\n')
        os.link(pending, out / 'kmdf.json')
        pending.unlink()
        print(f'KMDF {args.arch} demand service ready in {out / "pfx"} (not started)')
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print(f'prepare-finewine-kmdf: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    os.umask(0o077)
    sys.exit(main())
