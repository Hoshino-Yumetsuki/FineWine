#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run trusted AMD64 notification and/or KMDF fixtures on a disposable Darwin FEX runner.

python3 -IB tests/runtime/fex-x64-drivers.py ROOT --work NEW_DIR --notify NOTIFY_C [--kmdf KMDF_C]
Use the exact new C: trees from fex-x64-{notify,kmdf}-build.sh. KMDF needs a
runtime built with --kmdf-provider and a running WineBus in the guest.
Only logs and runner results survive. No prefix or arbitrary commands are accepted.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import signal
import stat
import struct
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
SMOKE = runpy.run_path(str(HERE / 'fex-x64-smoke.py'))
PE = runpy.run_path(str(HERE.parents[1] / 'scripts/fex-x64/verify-images.py'))['pe']
DRIVERS = 'windows/system32/drivers/'
NOTIFY = {
    'lifecycle': ('notify-lifecycle.exe', DRIVERS + 'OrchardNotifyA.sys', DRIVERS + 'OrchardNotifyB.sys'),
    'reentry': ('driver-notify-reentry.exe', DRIVERS + 'driver-notify-reentry.sys'),
    'image': ('image-notify.exe', 'OrchardImageTest.dll', DRIVERS + 'OrchardImage.sys'),
}
KMDF = {'bind133': 'FineWineBind133.sys', 'requests': 'FineWineKmdfRequests.sys'}
OBSERVERS = ('wdf-host.exe', 'modules.exe')
MARKERS = {'memory': b'KMDF 1.15 memory', 'timer': b'timer', 'requests': b'send timeout cancel', 'unbound': b'unbound'}

# The normal session needs Z: for /request and /result. Keep those transfers
# on the Linux side instead, with no host writes through a Wine drive link.
SESSION = r'''#!/bin/sh
set -eu
umask 077
[ "$HOME" = /home/user ] && [ "$WINEPREFIX" = /home/user/prefix ] && [ -z "${VTEST_SOCKET_NAME:-}" ] || exit 4
cd "$HOME"
mkdir prefix
mkdir prefix/drive_c prefix/dosdevices
ln -s ../drive_c prefix/dosdevices/c:
export FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0 FINEWINE_BUNDLE_ICONS=0
cd prefix/drive_c
check_c() {
    [ -d ../dosdevices ] && [ ! -L ../dosdevices ] || exit 4
    set -- ../dosdevices/[A-Za-z]:
    [ "$#" = 1 ] && [ "$1" = ../dosdevices/c: ] && [ "$(readlink "$1")" = ../drive_c ] || exit 4
}
install() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ ! -e "$2" ] && [ ! -L "$2" ] || exit 4
    cp "$1" "$2"
}
check_c
WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}mscoree,mshtml=" wine wineboot.exe --init </dev/null >&2
wineserver -w
check_c
for dir in windows windows/system32 windows/system32/drivers; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || exit 4
done
[ -s ../system.reg ] && [ -f ../.update-timestamp ] && [ ! -L ../.update-timestamp ] || exit 4
stamp=$(cat ../.update-timestamp)
cr=$(printf '\r')
[ "${stamp%"$cr"}" = "$(stat -c %Y /opt/wine/share/wine/wine.inf)" ] || exit 4
base=/opt/finewine/fixtures
for file in "$base"/* "$base"/windows/system32/drivers/*.sys; do
    [ "$file" != "$base/windows" ] || continue
    install "$file" "${file#"$base/"}"
done
install /opt/finewine/fex-x64-launch.exe fex-x64-launch.exe
install /request/argv argv
install /request/cwd cwd
wine 'C:\fex-x64-launch.exe' 'C:\argv' 'C:\cwd' 'C:\exit-code' </dev/null
wineserver -w
check_c
install exit-code /result/exit-code
'''


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def regular(path):
    require(path.parent.resolve(strict=True) == path.parent, f'redirected parent: {path}')
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f'expected a private regular file: {path}')
    return path.read_bytes()


def image(path):
    data = regular(path)
    PE(data)
    opt = struct.unpack_from('<I', data, 60)[0] + 24
    subsystem = {'.sys': 1, '.dll': 2, '.exe': 3}[path.suffix]
    require(struct.unpack_from('<H', data, opt + 68)[0] == subsystem and
            struct.unpack_from('<I', data, opt + 16)[0], f'wrong PE subsystem or missing entry: {path}')
    return data


def fixtures(tree, names):
    # Never copy arbitrary user files, alternate providers or caller-supplied scripts.
    folders = ('windows', 'windows/system32', DRIVERS.rstrip('/'))
    expected = set(names).union(folders)
    require(not tree.is_symlink(), f'redirected fixture tree: {tree}')
    tree = tree.resolve(strict=True)
    for folder in ('', *folders):
        path = tree / folder
        require(not path.is_symlink() and path.is_dir(), f'invalid fixture directory: {path}')
        require({p.relative_to(tree).as_posix() for p in path.iterdir()} ==
                {n for n in expected if (tree / n).parent == path}, f'unexpected or missing fixtures in {path}')
    return {name: image(tree / name) for name in names}


def provider(root):
    receipt = json.loads(regular(root / 'licenses/wine/kmdf.json'))
    data = image(root / 'opt/wine-devel/share/wine/kmdf/Wdf01000.sys')
    require(receipt == dict(arch='amd64', service='Wdf01000', start='demand', sha256=hashlib.sha256(data).hexdigest()),
            'need the intact AMD64 KMDF developer runtime and its original receipt')
    return data


def batch(case):
    # Fixed commands only. The provider must have been installed by wine.inf;
    # the client binds it, and the observer verifies both services across STOP.
    client = KMDF[case]
    steps = [r'C:\wdf-host.exe kmdf-installed',
             r'C:\windows\system32\sc.exe create FineWineKmdfClient type= kernel start= demand '
             rf'group= FineWineKmdfProbe binPath= C:\windows\system32\drivers\{client}',
             rf'C:\modules.exe -{client}', r'C:\modules.exe -Wdf01000.sys',
             r'C:\windows\system32\sc.exe start FineWineKmdfClient',
             rf'C:\modules.exe +{client}', r'C:\modules.exe +Wdf01000.sys',
             r'C:\wdf-host.exe kmdf', rf'C:\modules.exe -{client}', r'C:\modules.exe -Wdf01000.sys',
             r'C:\windows\system32\sc.exe delete FineWineKmdfClient']
    lines = ['@echo off']
    for i, command in enumerate(steps, 10):
        if command == r'C:\wdf-host.exe kmdf' and case == 'requests':
            lines.append(r'if exist C:\FineWineKmdfClient.unbound exit /b 30')
            for token in ('memory', 'timer', 'requests'):
                lines.append(rf'if not exist C:\FineWineKmdfClient.{token} exit /b 31')
        lines.append(f'{command} || exit /b {i}')
    lines.extend([f'echo KMDF {case} complete', 'exit /b 0'])
    return ('\r\n'.join(lines) + '\r\n').encode('ascii')


def clone_runtime(root, clone):
    # Clone on APFS, never hard-link or edit the installed runtime.
    subprocess.run(['/bin/cp', '-cR', root, clone], check=True, timeout=90)
    probes = clone / 'probes'
    manifest = clone / 'runtime.json'
    meta = json.loads(regular(manifest))
    require(isinstance(meta, dict) and meta.get('id') == SMOKE['RUNTIME'] and meta.get('runner') == 'runner.py' and
            meta.get('runnerProtocol') == 1, 'expected a packaged Darwin FEX x64 runtime')
    meta['root'] = str(clone)
    manifest.write_text(json.dumps(meta) + '\n')
    session = probes / 'wine-session.sh'
    regular(session)
    return session


def stage(root, clone, case, files):
    # One clone per case so the read-only guest fixture binding is case-specific.
    session = clone_runtime(root, clone)
    session.write_text(SESSION)
    session.chmod(0o700)
    folder = session.parent / 'fixtures'
    folder.mkdir()
    (folder / DRIVERS).mkdir(parents=True)
    if case in NOTIFY:
        names = NOTIFY[case]
        command = names[0]
    else:
        names = (*OBSERVERS, DRIVERS + KMDF[case])
        command = 'kmdf.cmd'
        (folder / command).write_bytes(batch(case))
    for name in names:
        (folder / name).write_bytes(files[name])
    return 'C:\\' + command


def lifecycle(lines):
    # Both hosts must have seen the original notifications *before* lookup.
    expected = []
    for mode in ('passive', 'probe'):
        expected.append(rf'{mode} two distinct hosts registered process-ex, legacy and thread callbacks; '
                        r'creator=[1-9]\d*/[1-9]\d*')
        for stage in ('first-live', 'before-lookup', 'after-lookup', 'worker-exit', 'child-exit', 'unregister'):
            if mode == 'passive' and stage == 'after-lookup':
                continue
            exited = int(stage in ('child-exit', 'unregister'))
            worker = f'{int(stage != "first-live")}/{int(exited or stage == "worker-exit")}'
            extra = {'first-live': ' ex-size/creator=ok', 'child-exit': ' exit-info=NULL',
                     'after-lookup': ' lookup-only=0/0/0 legacy-lookup-only=0'}.get(stage, '')
            if mode == 'probe' and stage not in ('first-live', 'before-lookup'):
                extra += {'after-lookup': ' identity=ok', 'unregister': ' lifetime=ok'}.get(stage, ' held-threads=ok')
                extra += ' held-status=' + ('0x59' if exited else '0x103')
            for label in ('A', 'B'):
                expected.append(f'{mode} {label} {stage} process=1/{exited} first=1/{exited} worker={worker} '
                                f'faults=0 legacy=1/{exited}{extra} ok')
    expected.append(r'PASS \(0 failed checks\), hosts stopped and services deleted')
    require(len(lines) == len(expected), f'lifecycle: expected {len(expected)} records, got {len(lines)}')
    for line, pattern in zip(lines, expected):
        require(re.fullmatch('driver-notify-lifecycle: ' + pattern, line), f'lifecycle: unexpected record: {line}')


def check_output(case, output):
    lines = output.decode('utf-8').splitlines()
    if case == 'lifecycle':
        lifecycle(lines)
    elif case == 'reentry':
        require(lines == ['driver-notify-reentry: PASS'], f'reentry: unexpected output {lines[-2:]}')
    elif case == 'image':
        def hits(label, n):
            return (f'{label} basename-hits={n} expected={n} pid-match=1 base-match=1 size-match=1 user-mode=1 ok')
        expected = ['registered in separate host, child ready before DLL load', hits('child EXE', 1),
                    'before load DLL hits=0 ok', 'duplicate registration status=0 ok',
                    'SEC_IMAGE_NO_EXECUTE map-error=0 DLL hits=0/0 ok', hits('DLL registered twice', 2),
                    'first removal status=0 ok', hits('DLL after one removal', 3), 'second removal status=0 ok',
                    'DLL after both removals hits=3->3 unchanged', 'extra removal status=0xc000007a ok',
                    'PASS (0 failed checks), host stopped and service deleted']
        require(lines == ['driver-image-notify: ' + s for s in expected], 'image: incorrect or missing callback evidence')
    else:
        # Require the client/provider module pair at all three stages, not
        # six interchangeable success lines or just the batch trailer.
        records = [' '.join(line.split()) for line in lines]
        require(records and re.fullmatch(r'driver-modules: ok \(classes 11 and 77, winebus.sys ImageSize '
                                         r'0x[1-9a-f][0-9a-f]*\)', records[0]), f'{case}: invalid module query')
        pair = records[:1] * 2
        started = ['SERVICE_NAME: FineWineKmdfClient', 'TYPE : 1', 'STATE : 4 RUNNING',
                   'WIN32_EXIT_CODE : 0 (0x0)', 'SERVICE_EXIT_CODE : 0 (0x0)', 'CHECKPOINT : 0x0', 'WAIT_HINT : 0x0']
        before = pair + started + pair
        require(records[:len(before)] == before and records[-3:] == pair + [f'KMDF {case} complete'],
                f'{case}: expected unloaded, running with zero errors, then unloaded and deleted')
        host = '\n'.join(records[len(before):-3])
        require(re.fullmatch(r'driver-wdf: observer machine 0x8664, host machine 0x8664 \(expected 0x8664\)\n'
                             r'driver-wdf: pid ([1-9]\d*) at STOP wait (?:0|258)\n'
                             r'driver-wdf: pid \1 exited 0 after \d+ ms', host), f'{case}: invalid host evidence: {host}')


def check_kmdf(case, drive, framework):
    installed = regular(drive / DRIVERS / 'Wdf01000.sys')
    require(installed == framework, 'installed KMDF provider changed')
    markers = {}
    for token in (*MARKERS, 'unmapped'):
        path = drive / ('FineWineKmdfClient.' + token)
        if case == 'requests' and token in MARKERS:
            data = regular(path)
            require(data == MARKERS[token], f'wrong KMDF {token} marker')
            markers[token] = data.decode('ascii')
        else:
            require(not os.path.lexists(path), f'unexpected KMDF {token} marker')
    return dict(installedSHA256=hashlib.sha256(installed).hexdigest(), markers=markers)


def exercise(root, work, case, files, framework):
    logs = work / case
    logs.mkdir()
    with tempfile.TemporaryDirectory(dir=logs, prefix='private-') as tmp:
        home, clone = Path(tmp) / 'home', Path(tmp) / 'runtime'
        home.mkdir()
        command = stage(root, clone, case, files)
        smoke = SMOKE['Smoke'](clone, logs, home)
        del smoke.prefixes['B']
        smoke.env['PATH'] = '/usr/bin:/bin:/usr/sbin:/sbin'
        prefix = smoke.prefixes['A']
        uid = json.loads((prefix / 'finewine.json').read_text())['id']
        state = home / 'Library/Application Support/FineWine-FEX-Darwin' / uid
        require(not os.path.lexists(state), 'expected a fresh runner UUID')
        try:
            hello = smoke.query('hello')
            require(hello.get('protocol') == 1 and hello.get('runner') == SMOKE['RUNTIME'], 'unexpected runner')
            require(smoke.query('check', 'A').get('ok') is True, 'runner check failed')
            # The runner's system cmd.exe route is headless. Do not use run-file:
            # it renames the controller, omits drivers, and launches graphics.
            smoke.start(case, 'launch', 'A', '--path', SMOKE['CMD'], '--cwd', 'C:\\', args=('/d', '/c', command))
            output = smoke.finish(case)
            require(smoke.query('running', 'A').get('running') == [], 'runner still active after tree wait')
            require(regular(state / 'runner.owner') == os.fsencode(prefix), 'private state owner mismatch')
            check_output(case, output)
            if case in KMDF:
                evidence = check_kmdf(case, state / 'home/prefix/drive_c', framework)
                smoke.log(case, 'evidence.json').write_text(json.dumps(evidence, indent=2) + '\n')
        finally:
            # As in Smoke.main, let stop --force finish before private storage
            # disappears. Restore signal handling for the next serial case.
            handlers = {sig: signal.signal(sig, signal.SIG_IGN) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
            try:
                if not smoke.cleanup():
                    raise RuntimeError(f'{case}: runner cleanup failed')
            finally:
                for sig, handler in handlers.items():
                    signal.signal(sig, handler)
    print(f'[{case}] PASS', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    parser.add_argument('root', type=Path, help='trusted packaged Wine 12 Darwin FEX runtime')
    parser.add_argument('--notify', type=Path, help='output of fex-x64-notify-build.sh')
    parser.add_argument('--kmdf', type=Path, help='output of fex-x64-kmdf-build.sh')
    parser.add_argument('--case', choices=(*NOTIFY, *KMDF), action='append', help='limit to a case (repeatable)')
    parser.add_argument('--work', type=Path, required=True, help='new directory for logs on the runtime APFS volume')
    args = parser.parse_args()
    cases = []
    files = {}
    if args.notify:
        files.update(fixtures(args.notify, [name for group in NOTIFY.values() for name in group]))
        require(files[NOTIFY['lifecycle'][1]] == files[NOTIFY['lifecycle'][2]], 'notification driver pair differs')
        cases.extend(NOTIFY)
    if args.kmdf:
        files.update(fixtures(args.kmdf, [*OBSERVERS, *(DRIVERS + n for n in KMDF.values())]))
        cases.extend(KMDF)
    chosen = args.case or cases
    if not chosen or len(set(chosen)) != len(chosen) or not set(chosen) <= set(cases):
        parser.error('select distinct cases and supply their --notify or --kmdf build directories')
    root = args.root.resolve(strict=True)
    regular(root / 'runner.py')
    image(root / 'probes/fex-x64-launch.exe')
    framework = provider(root) if set(chosen).intersection(KMDF) else None
    work = args.work.resolve()
    for source in (root, args.notify, args.kmdf):
        if source and work.is_relative_to(source.resolve()):
            parser.error('--work must be outside all input trees')
    args.work.mkdir(mode=0o700, exist_ok=False)
    print(f'Logs: {work}', flush=True)
    for case in chosen:
        exercise(root, work, case, files, framework)
    print(f'fex-x64-drivers: PASS ({len(chosen)} cases)')


if __name__ == '__main__':
    os.umask(0o077)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.default_int_handler)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'fex-x64-drivers: FAIL: {error}')
