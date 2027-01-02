#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Build the non-virtualized FEX Darwin runner for a new FineWine prefix."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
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
PATCHES = REPO / 'patches/fex-darwin'


def run(*cmd):
    subprocess.run(cmd, check=True)


def probes(out, d3d12=False):
    out.mkdir()
    cc = shutil.which('x86_64-w64-mingw32-gcc')
    if not cc:
        raise ValueError('x86_64-w64-mingw32-gcc required')
    run('/usr/bin/lipo', Path(cc).resolve(), '-verify_arch', 'arm64')
    lib = Path(subprocess.check_output([cc, '-print-file-name=libntoskrnl.a'], text=True).strip()).resolve(strict=True)
    ddk = lib.parents[1] / 'include/ddk'
    jobs = [('guest', 'fex-x64-guest.exe', '-ladvapi32'),
            ('driver', 'fex-x64-driver.exe', '-ladvapi32'),
            ('driver', 'orchardfex.sys', '-I' + str(ddk), '-DORCHARD_FEX_DRIVER',
             '-DORCHARD_FEX_MUTEX_CONTENTION', '-ffreestanding',
             '-fno-stack-protector', '-nostdlib', '-shared', '-Wl,--subsystem,native,--entry,DriverEntry', '-lntoskrnl'),
            ('launch', 'fex-x64-launch.exe', '-municode'), ('echo', 'fex-x64-echo.exe', '-municode'),
            ('window', 'fex-x64-window.exe', '-lgdi32', '-luser32'),
            ('cjk', 'fex-x64-cjk.exe', '-mconsole', '-municode', '-Wno-unused-parameter',
             '-Wno-missing-field-initializers', '-lgdi32', '-ldwrite', '-luuid'),
            ('d3d', 'fex-x64-d3d.exe', '-ld3d11', '-ldxgi', '-ldxguid', '-ld3dcompiler_47', '-lgdi32', '-luser32')]
    if d3d12:
        jobs.append(('d3d12-clear', 'fex-x64-d3d12.exe', '-Wno-missing-field-initializers',
                     '-ld3d12', '-ldxgi', '-ldxguid', '-luuid'))
    check_pe = runpy.run_path(str(HERE / 'verify-images.py'))['pe']
    for name, dest, *flags in jobs:
        source = f'{name}.c' if name in ('cjk', 'd3d12-clear') else f'fex-x64-{name}.c'
        run(cc, '-O2', '-Wall', '-Wextra', '-Werror', '-s', '-o', out / dest, TESTS / source, *flags)
        check_pe((out / dest).read_bytes())


def graphics_manifest(output, d3d12, *, neptune=None, signed_display=None, shader_activity=False,
                      wow64=False, settings=False):
    config = dict(graphics=True, engine='fex-darwin')
    if wow64:
        config['wow64'] = True
    if signed_display is not None:
        # Advertise the presentation modes only for the WSD that we sealed.
        host = signed_display.read_bytes()
        config['fullscreen'] = hashlib.sha256(host).hexdigest()
        plan = (output / 'bin/FineWineRunnerPlan').read_bytes()
        config['presentation'] = {'plan': hashlib.sha256(plan).hexdigest(), 'metalFX': True}
        runner = runpy.run_path(str(HERE / 'runner.py'))
        wine = output / runner['WINE_LIB']
        if wine.is_dir():
            images = sorted({path for group in runner['NATIVE_UI'].values() for path in group})
            modules = {path: (wine / path).read_bytes() for path in images}
            config['presentation']['nativeUI'] = {
                path: hashlib.sha256(image).hexdigest() for path, image in modules.items()
            }
            # Require both transport endpoints and, for custom PE calls,
            # the matching caller. Standard driver callbacks need no PE shim.
            extensions = []
            for feature, (name, clients) in runner['NATIVE_MARKERS'].items():
                parts = [('WSD', host), ('Unix', modules['x86_64-unix/wineobelisk.so'])]
                parts.extend(('PE', modules[client]) for client in clients)
                if feature == 'fex.native-controls.v1':
                    relay = (output / 'run-fex').read_bytes()
                    # The control background and GDI label are drawn by separate
                    # modules. A re-staged old win32u must not qualify as the pair.
                    if (b'drawMacControls' not in plan or b'drawMacControls' not in relay or
                            b'FINEWINE_FEX_GRAY_TEXT' not in relay or
                            b'FINEWINE_FEX_GRAY_TEXT\0' not in modules['x86_64-unix/win32u.so']):
                        continue
                if all(f'FineWine.{name}.{kind}.v1\0'.encode() in image for kind, image in parts):
                    extensions.append(feature)
            if extensions:
                config['presentation']['nativeExtensions'] = extensions
        if settings:
            paths = set(runner['SETTINGS_COMMON']).union(runner['INSTALLER_CONSUMERS'])
            for feature, consumers in runner['SETTINGS_CONSUMERS'].items():
                if feature != 'fex.pipeline-archive.v1' or shader_activity:
                    paths.update(consumers)
            # The same PE/Unix module often owns both a control and a setting.
            # Keep a single digest per path in the bounded preflight receipt;
            # only an explicit reference can stand in for the UI digest.
            ui = config['presentation'].get('nativeUI', {})
            digests = {}
            for path in sorted(paths):
                name = path.removeprefix(runner['WINE_LIB'])
                if name != path and name in ui:
                    digests[path], ui[name] = ui[name], 'settings'
                else:
                    digests[path] = hashlib.sha256((output / path).read_bytes()).hexdigest()
            config['presentation']['settings'] = digests
            # Bind the live marker to this exact signed WSD. Re-sealing a
            # staged legacy runner or relay must not grant live controls.
            current_relay = all(config['presentation']['settings'][p] == hashlib.sha256((HERE / p).read_bytes()).hexdigest()
                                for p in runner['LAUNCH_RELAY'])
            # Both keys are part of the same hashed plan and supervisor. An
            # older helper would silently ignore a nominated packaged game.
            if current_relay and b'--apply-unreal' in plan and b'unrealGamePath' in plan:
                config['presentation']['unrealLauncher'] = True
            handler = runner['DOCUMENT_HANDLER']
            if current_relay and b'--check-document' in plan and (output / handler).is_file():
                image = (output / handler).read_bytes()
                if image.startswith(b'MZ') and b'Wine builtin DLL\0' in image[:128]:
                    digests[handler] = hashlib.sha256(image).hexdigest()
                    config['presentation']['commandOpen'] = runner['settings_digest'](
                        config['presentation'], 'fex.command-open.v1')
            if (current_relay and b'--check-steam-program' in plan and b'steamProgramAppID' in plan
                    and b'FineWine.SteamAppID.PE.v1\0' in (output / 'probes/fex-x64-launch.exe').read_bytes()
                    and (output / 'probes/wine-session.sh').read_bytes() == (HERE / 'wine-session.sh').read_bytes()):
                mode = ('fex.steam-options.v1' if b'steamLaunchOptions' in plan and b'steamOptionIndices' in plan
                        else 'fex.steam-app-id.v1')
                config['presentation']['steamAppID'] = runner['settings_digest'](config['presentation'], mode)
            if current_relay and b'FineWine.LiveMetalFX.WSD.v1\0' in host and b'metalFXUpscaling' in plan:
                config['presentation']['liveMetalFX'] = runner['live_metalfx_digest'](config)
            # KnownVariables already includes the name in old Swift binaries. Require the typed field
            # as well, and the wide literals read by the Windows consumer, not an ASCII filename match.
            relay = (output / 'run-fex').read_bytes()
            unix_ntdll, kernelbase = runner['SETTINGS_CONSUMERS']['fex.file-memory-options.v1']
            image = (output / kernelbase).read_bytes()
            key = 'FINEWINE_CHROMIUM_FLAGS'
            if (current_relay and all(b'disableChromiumDefaults' in data and key.encode() in data
                                      for data in (plan, relay))):
                if all((text + '\0').encode('utf-16le') in image for text in (key, 'none')):
                    config['presentation']['chromiumDefaults'] = runner['settings_digest'](
                        config['presentation'], 'fex.chromium-defaults.v1')
            # These names predate the FEX plan (KnownVariables). Require the
            # typed projection and both C literals in the same Unix consumer.
            ntdll = (output / unix_ntdll).read_bytes()
            controls = (b'WINE_DISABLE_SFN', b'WINE_RAM_REPORTING_BIAS')
            if (current_relay and b'FineWine.MemoryLoad.Pages.v1\0' in image
                    and all(ntdll.startswith(k + b'\0') or b'\0' + k + b'\0' in ntdll for k in controls)
                    and all(k + b'=\0' in ntdll for k in controls)
                    and all(all(k in data for k in (*controls, b'fileMemoryOptions')) for data in (plan, relay))):
                config['presentation']['fileMemoryOptions'] = runner['settings_digest'](
                    config['presentation'], 'fex.file-memory-options.v1')
            # Seal each option only if both the plan and the actual endpoints
            # implement it. A newly signed old payload must not gain a setting.
            if current_relay:
                for feature, (field, marker) in runner['SEALED_SETTINGS'].items():
                    if field.encode() not in plan:
                        continue
                    paths = runner['SETTINGS_CONSUMERS'][feature]
                    if marker in ('nativeDisplayMode', 'restoreGamma', 'nativeShell', 'liveControls', 'dualSense',
                                  'gameInputSource', 'displayResync', 'gameFocus'):
                        name, kinds = {
                            'gameFocus': ('GameFocus', ('WSD',)),
                            'displayResync': ('DisplayResync', ('WSD',)),
                            'gameInputSource': ('GameInputSource', ('WSD',)),
                            'nativeDisplayMode': ('NativeDisplayMode', ('WSD',)),
                            'restoreGamma': ('RestoreGamma', ('WSD', 'Unix')),
                            'nativeShell': ('Shell', ('WSD', 'Unix', 'PE')),
                            'liveControls': ('LiveControls', ('WSD', 'Unix', 'PE', 'PE', 'PE')),
                            'dualSense': ('DualSense', ('WSD', 'Unix', 'PE', 'HID', 'XInput')),
                        }[marker]
                        if (field.encode() not in relay or len(paths) != len(kinds)
                                or not all(f'FineWine.{name}.{kind}.v1\0'.encode() in (output / path).read_bytes()
                                           for path, kind in zip(paths, kinds))):
                            continue
                    elif field == 'guestOptions':
                        # Both the classic and themed combo controls must read
                        # the setting. A native menu receipt alone isn't enough.
                        key = 'FINEWINE_MAC_DROPDOWNS'
                        if (key.encode() not in relay or b'mesaCacheMiB' not in plan or b'followOutput' not in plan
                                or b'forceActivation' not in plan
                                or any(token not in part for part in (host, relay)
                                       for token in (b'FINEWINE_AUDIO_FOLLOW_OUTPUT', b'FINEWINE_FORCE_ACTIVATION'))
                                or b'mesaCacheMiB' not in (output / paths[2]).read_bytes()
                                or not all((key + '\0').encode('utf-16le') in (output / p).read_bytes() for p in paths[:2])):
                            continue
                    elif field == 'startWineAhead':
                        # Old sessions do not exit after setup: never advertise
                        # prepare just because wineboot and wineserver exist.
                        if (output / 'probes/wine-session.sh').read_bytes() != (HERE / 'wine-session.sh').read_bytes():
                            continue
                    elif field == 'zeroPages':
                        if not all(b'LKD_FINEWINE_ZERO_PAGES' in part for part in (relay, (output / paths[0]).read_bytes())):
                            continue
                    elif field == 'wineD3D':
                        if (b'FINEWINE_FEX_SOFTWARE_GL\0' not in (output / paths[2]).read_bytes()
                                or b'guest_graphics_environment' not in relay or b'mesaShaderMiB' not in plan
                                or b'FINEWINE_FEX_SOFTWARE_GL' not in (output / 'probes/wine-session.sh').read_bytes()
                                or (output / paths[1]).read_bytes() != (HERE / '50_mesa.json').read_bytes()):
                            continue
                    elif field != 'streamlineLog':
                        continue  # Chromium and file/memory options have their own compatibility probes above.
                    config['presentation'][marker] = runner['settings_digest'](config['presentation'], feature)
            if (d3d12 and not wow64 and 'mesaGraphics' in config['presentation']
                    and all(b'wineD3D9' in b for b in (plan, relay))
                    and (output / 'graphics.py').read_bytes() == (HERE / 'graphics.py').read_bytes()
                    and (output / 'probes/wine-session.sh').read_bytes() == (HERE / 'wine-session.sh').read_bytes()):
                # The mesaGraphics digest already includes the plan, session,
                # renderer policy and all guest images for both modes.
                config['presentation']['d3d9Split'] = True
            # Old builds already shipped the same filenames. Require the plan,
            # relay and both actual consumers, then seal their individual digests.
            display = (b'FINEWINE_COMMAND_SHORTCUTS', b'FINEWINE_KEEP_CAMERA_ROWS')
            socket_option = b'FINEWINE_DUALSTACK_IPV4_OPTIONS'
            options = (*display, socket_option, b'compatibilityOptions')
            if (all(k in host for k in display) and
                    socket_option in ntdll and
                    all(all(k in data for k in options) for data in (plan, relay))):
                config['presentation']['compatibilityOptions'] = True
        if shader_activity:
            dxmt = output / runner['RENDERER']
            image = dxmt.read_bytes()
            digest = hashlib.sha256(image).hexdigest()
            # Older readers only accept the inline digest. When both readers
            # are current reuse the archive's fixed path, never a supplied path.
            shared = settings and current_relay and digests.get(runner['RENDERER']) == digest
            config['presentation']['shaderIPC'] = 'settings' if shared else digest
            # Reuse this exact digest. Counters and 0022 predate the writer, so
            # neither is enough to qualify an older renderer for local replay.
            if settings and all(marker in image for marker in (b'FW_DXMT_RECIPES_DIR\0', b'.dxmtrecipe\0')):
                config['presentation']['dxmtRecipes'] = True
    if neptune is not None:
        # Preserve the D3D12 receipt shape, with exactly one digest for each client.
        config['neptune'] = {name: digest for name, digest in neptune.items() if name != 'd3d12.dll'}
    if d3d12:
        # A stock worker has the same CPU architecture and path but different
        # D3D12 support-query semantics. Bind the final, signed image too.
        files = ['graphics/dxmt-native.framework/Versions/A/dxmt-native',
                 'graphics/libexec/virgl_render_server', 'graphics/bin/virgl_test_server']
        config['d3d12'] = {Path(f).name: hashlib.sha256((output / f).read_bytes()).hexdigest() for f in files}
        if not neptune or 'd3d12.dll' not in neptune:
            raise ValueError('missing Neptune D3D12 client receipt')
        config['d3d12']['d3d12.dll'] = neptune['d3d12.dll']
    manifest = json.dumps(config, separators=(',', ':')) + '\n'
    if len(manifest.encode()) > 8192:
        raise ValueError('backend receipt exceeds the runner preflight limit')
    (output / 'backend.json').write_text(manifest)


def finish(output, target, d3d12, wine_source, *, neptune, shader_activity=False, wow64=False):
    # Do not let either manifest pass re-seal unrelated DLLs copied into the runtime.
    graphics_manifest(output, d3d12, neptune=neptune, wow64=wow64)
    run(sys.executable, '-IB', HERE / 'verify-images.py', '--graphics', output)
    for name in ('fex-x64-echo.exe', 'fex-x64-cjk.exe'):
        (output / 'probes' / name).rename(output / name)
    for name in ('runner.py', 'run-fex', 'verify-images.py', 'display-identity.py', 'graphics.py', 'msi.py', 'packages.lock.json'):
        shutil.copy(HERE / name, output)
    for name in ('wine-session.sh', '50_mesa.json'):
        shutil.copy(HERE / name, output / 'probes')
    # Sealed template. Its internal path stays compatible with older verifiers;
    # run-fex launches a separately named copy for each user program.
    app = output / 'FineWine FEX Display.app'
    path = app / 'Contents/MacOS/wsd'
    path.parent.mkdir(parents=True)
    shutil.copy(output / 'bin/wsd', path)
    # Use the same patched export as build_wine, never the checkout or the
    # build machine's preferred language. Cocoa negotiates the .lproj files.
    menus = runpy.run_path(str(HERE / 'menu-resources.py'))
    menus['generate'](wine_source, app / 'Contents/Resources')
    info = dict(CFBundleIdentifier='org.finewine.fex-darwin.display', CFBundleName='FineWine',
                CFBundleExecutable='wsd', CFBundlePackageType='APPL', CFBundleVersion='1',
                CFBundleShortVersionString='0.1.0', CFBundleDevelopmentRegion='en', NSHighResolutionCapable=True)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    run('/usr/bin/codesign', '-s', '-', '-f', app)
    run('/usr/bin/codesign', '--verify', '--strict', app)
    # Use a single verified binary for both paths, including after signing.
    (output / 'bin/wsd').unlink()
    os.link(path, output / 'bin/wsd')
    graphics_manifest(output, d3d12, neptune=neptune, signed_display=path, shader_activity=shader_activity,
                      wow64=wow64, settings=True)
    manifest = dict(formatVersion=3, kind='runner', id='fex-darwin-x64', version='0.2.0',
                    name='FineWine FEX x64 · Darwin', root=str(target.resolve()), runner='runner.py', runnerProtocol=1)
    (output / 'runtime.json').write_text(json.dumps(manifest, indent=2) + '\n')
    run(output / 'runner.py', 'hello')


def build_plan(output):
    # Build the very same FineWineCore as the app. No Python reimplementation
    # of prefix defaults, FEX options, debug policy or Retina DPI rules.
    args = ['/usr/bin/swift', 'build', '--jobs', '3', '--package-path', REPO / 'finewine-app',
            '--configuration', 'release', '--product', 'FineWineRunnerPlan']
    run(*args)
    path = Path(subprocess.check_output([*args, '--show-bin-path'], text=True).strip()) / 'FineWineRunnerPlan'
    runpy.run_path(str(HERE / 'verify-images.py'))['macho'](path.read_bytes())
    shutil.copy(path, output)


def neptune_bridge(stage):
    # Read the just-verified Wine DESTDIR, before the package is assembled.
    images = runpy.run_path(str(HERE / 'verify-images.py'))
    lib = stage / images['WINE'] / 'lib/wine'
    return {name: hashlib.sha256((lib / arch / name).read_bytes()).hexdigest()
            for name, arch in images['NEPTUNE_BRIDGE'].items()}


def build_wine(work, output, driver_fixtures=False, *, wow64=False):
    # No Wine binaries in the dependency archive. Rebuild server, loader,
    # Windows DLLs, Unix modules and drivers together from one source export.
    run(HERE / 'compile-wine.sh', '--source', work / 'src', '--runtime', output,
        '--dev', work / 'dev', '--output', work / 'wine', *(['--driver-fixtures'] if driver_fixtures else []),
        *(['--wow64'] if wow64 else []))
    bridge = neptune_bridge(work / 'wine')
    (work / 'wine/opt').rename(output / 'opt')
    if driver_fixtures:
        # Not a probe mount. Only the isolated test harness stages these files.
        (work / 'wine/driver-fixtures').rename(output / 'driver-fixtures')
    licenses = output / 'licenses/wine'
    licenses.mkdir()
    for name in ('LICENSE', 'COPYING.LIB', 'AUTHORS', 'finewine-source.json'):
        shutil.copy(work / 'src' / name, licenses)
    return bridge


def stage_kmdf(output, provider, digest):
    # Private stage only. The same checked bytes, demand service, major
    # mapping and Wine INF sections as the native FineWine developer tests.
    scripts = HERE.parent
    tools = runpy.run_path(str(HERE / 'build-components.py'))
    reader = tools['llvm_mingw']() / 'bin/llvm-readobj'
    tools['arm64'](reader)
    data = runpy.run_path(str(scripts / 'prepare-finewine-kmdf.py'))['provider_bytes'](
        provider, 'amd64', digest, readobj=reader)
    runpy.run_path(str(HERE / 'verify-images.py'))['pe'](data)
    wine = output / 'opt/wine-devel'
    tree = wine / 'share/wine'
    inf = tree / 'wine.inf'
    if (inf.resolve(strict=True) != inf or inf.stat().st_nlink != 1 or
            not (wine / 'lib/wine/x86_64-windows/wdfldr.sys').is_file() or
            os.path.lexists(wine / 'lib/wine/x86_64-windows/Wdf01000.sys')):
        raise ValueError('expected a clean x64 Wine stage with WDF loader support')
    content = runpy.run_path(str(scripts / 'lib/kmdf-inf.py'))['render'](inf.read_bytes(), 'amd64')
    (tree / 'kmdf').mkdir()
    (tree / 'kmdf/Wdf01000.sys').write_bytes(data)
    inf.write_bytes(content)
    notice = provider.parent / 'LICENSE'
    if notice.is_file() and not notice.is_symlink():
        shutil.copyfile(notice, output / 'licenses/wine/Wdf01000.LICENSE')
    receipt = dict(arch='amd64', sha256=digest, service='Wdf01000', start='demand')
    with (output / 'licenses/wine/kmdf.json').open('x') as f:
        json.dump(receipt, f, indent=2)
        f.write('\n')


def build_render_server(work, cache, output):
    script = HERE / 'build-render-server.py'
    builder = runpy.run_path(str(script))
    pin = builder['EPOXY']
    name = pin['url'].rsplit('/', 1)[1]
    epoxy = cache / name
    if not os.path.lexists(epoxy):
        # Use our verified snapshot even if a concurrent download wins the cache race.
        epoxy = work / name
        with epoxy.open('xb') as archive:
            runpy.run_path(str(HERE / 'packages.py'))['fetch'](pin, cache, archive, name)
    dest = work / 'render-server'
    # Freeze the exact patch bytes before compiling, including for parallel builds.
    patch_dir = work / 'render-server-patches'
    patch_dir.mkdir()
    inputs = []
    for patch in sorted((PATCHES / 'render-server').iterdir()):
        if patch.suffix not in ('.patch', '.diff'):
            continue
        if patch.is_symlink() or not patch.is_file():
            raise ValueError(f'expected a regular worker patch: {patch}')
        data = patch.read_bytes()
        (patch_dir / patch.name).write_bytes(data)
        inputs.append(dict(name=patch.name, sha256=hashlib.sha256(data).hexdigest()))
    run(sys.executable, '-IB', script, '--epoxy', epoxy, '--patch-dir', patch_dir,
        '--output', dest)
    # The builder has signed and verified both endpoints. Record the exact
    # bytes we install, rather than re-signing either side independently.
    signed = {}
    for server, directory in builder['SERVERS'].items():
        signed[server] = hashlib.sha256((dest / server).read_bytes()).hexdigest()
        (dest / server).replace(output / 'graphics' / directory / server)
    receipt = dict(commit=builder['NEPTUNE'].commit, libepoxy=pin, patches=inputs, signedSHA256=signed)
    with (output / 'licenses/render-server-source.json').open('x') as stream:
        json.dump(receipt, stream, indent=2)
        stream.write('\n')


def package(args):
    target = args.output.parent.resolve() / args.output.name
    if os.path.lexists(target):
        raise ValueError('choose a new output directory; never replace an existing installation')
    if platform.machine() != 'arm64' or sys.platform != 'darwin':
        raise ValueError('build on native Apple Silicon macOS')
    if not (args.wine_source / '.git').exists() or target.is_relative_to(args.wine_source.resolve()):
        raise ValueError('set WINE_SRC_DIR to a FineWine Wine checkout, outside of the output')
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.build-fex-', dir=target.parent) as directory:
        work = Path(directory)
        output = work / 'runtime'
        with ThreadPoolExecutor(max_workers=8) as pool:
            native_flags = ['--d3d12'] if args.d3d12 else []
            metal = pool.submit(run, sys.executable, '-IB', HERE / 'build-dxmt-native.py',
                                '--output', work / 'dxmt', *native_flags) if args.build_dxmt or args.d3d12 else None
            source = pool.submit(run, sys.executable, '-IB', HERE / 'shared-wine.py',
                                 '--source', args.wine_source, '--output', work / 'src')
            deps = [sys.executable, '-IB', HERE / 'packages.py', '--cache', args.cache]
            headers = pool.submit(run, *deps, '--headers', '--output', work / 'dev')
            host = pool.submit(run, '/usr/bin/nice', '-n', '10', '/usr/bin/env', f'WINE_SRC_DIR={args.wine_source.resolve()}',
                               HERE / 'build-host.sh', work / 'host')
            plan = pool.submit(build_plan, work / 'FineWineRunnerPlan')
            windows = pool.submit(probes, work / 'probes', args.d3d12)
            neptune = pool.submit(run, HERE / 'build-neptune.sh', '--receipt', '--patch-dir', PATCHES / 'neptune',
                                  '--output', work / 'neptune')
            aliases = pool.submit(run, HERE / 'export-fonts.sh', work / 'font-aliases.reg')
            run(*deps, '--output', output)
            # Keep the archive's server pair and build dependencies for D3D11-only runners.
            if args.d3d12:
                renderer = pool.submit(build_render_server, work, args.cache, output)
            source.result()
            headers.result()
            bridge = build_wine(work, output, args.driver_fixtures, wow64=args.wow64)
            if args.kmdf_provider:
                stage_kmdf(output, args.kmdf_provider, args.kmdf_sha256)
            for task in (host, windows, aliases, neptune, plan):
                task.result()
            if args.d3d12:
                renderer.result()
            if metal:
                metal.result()
                (work / 'dxmt/dxmt-native').replace(output / 'graphics/dxmt-native.framework/Versions/A/dxmt-native')
                dxmt = runpy.run_path(str(HERE / 'build-dxmt-native.py'))
                sha256 = dxmt['PREP']['sha256']
                source = dict(commit=dxmt['DXMT'][0], headers=dxmt['DIRECTX'][0], shaderIPC=sha256(dxmt['SHADER_IPC']),
                              archiveAdapter=sha256(dxmt['ARCHIVE_ADAPTER']), recipeAdapter=sha256(dxmt['RECIPE_ADAPTER']),
                              patches=[dict(name=p.name, sha256=sha256(p)) for p in dxmt['patches'](args.d3d12)])
                if args.d3d12:
                    source.update(d3d12Header=dxmt['D3D12_SHA'], headerAdapter=sha256(dxmt['D3D12'] / 'd3d12.h'))
                (output / 'licenses/dxmt-source.json').write_text(json.dumps(source, indent=2) + '\n')
        receipt = (work / 'neptune/neptune-source.json').rename(output / 'licenses/neptune-source.json')
        clients = json.loads(receipt.read_bytes())['sha256']
        if not args.d3d12:
            (work / 'neptune/d3d12.dll').unlink()
        (work / 'neptune').rename(output / 'windows')
        (work / 'font-aliases.reg').rename(work / 'probes/font-aliases.reg')
        (work / 'host/bin').rename(output / 'bin')
        (work / 'FineWineRunnerPlan').rename(output / 'bin/FineWineRunnerPlan')
        (work / 'host/licenses/fex-darwin').rename(output / 'licenses/fex-darwin')
        (work / 'probes').rename(output / 'probes')
        finish(output, target, args.d3d12, work / 'src', neptune={**clients, **bridge},
               shader_activity=metal is not None, wow64=args.wow64)
        runpy.run_path(str(HERE / 'prepare-display.py'))['publish'](output, target)
    print(f'Built {target}. No app or prefix was changed.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='new directory; keep it at this path')
    parser.add_argument('--cache', type=Path, default=REPO / 'build/fex-darwin/voile-cache')
    parser.add_argument('--build-dxmt', action='store_true', help='rebuild native DXMT with the shared shader patches')
    parser.add_argument('--d3d12', action='store_true', help='build experimental D3D12 on native DXMT (implies --build-dxmt)')
    parser.add_argument('--wow64', action='store_true', help='build i386 Windows modules for 32-bit children of x64 apps')
    parser.add_argument('--wine-source', type=Path, help='FineWine Wine checkout; read only',
                        default=os.getenv('WINE_SRC_DIR') or REPO / 'build/finewine-runtime-src')
    parser.add_argument('--driver-fixtures', action='store_true',
                        help='retain AMD64 notification, work-item and token tests and, with WDF_SRC, KMDF tests')
    parser.add_argument('--kmdf-provider', type=Path, help='trusted local AMD64 build of Wdf01000.sys')
    parser.add_argument('--kmdf-sha256', help='required digest of that local KMDF build')
    args = parser.parse_args()
    if bool(args.kmdf_provider) != bool(args.kmdf_sha256):
        parser.error('pass --kmdf-provider and --kmdf-sha256 together')
    if (args.driver_fixtures and os.getenv('WDF_SRC') and
            args.output.resolve().is_relative_to(Path(os.environ['WDF_SRC']).resolve())):
        parser.error('choose an output outside WDF_SRC')
    if args.cache.resolve().is_relative_to(args.output.resolve()):
        parser.error('keep the package cache outside the output directory')
    try:
        package(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as e:
        sys.exit(f'build-fex-x64: {e}')


if __name__ == '__main__':
    main()
