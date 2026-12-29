#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Inventory a source-built KMDF provider or check public WDK names without loading a driver.

Use matching standalone runtime and patched Wine source trees. A named export
that isn't a .spec stub can still be a C stub or have incomplete semantics.
With --wdk-names, supply only public API identifiers, not files or imports.
The first hit follows Wine's MmGetSystemRoutineAddress lookup order. Distinct
targets are flagged even when the first hit is a stub. Gaps are not errors.
"""

import argparse
import collections
from pathlib import Path
import re
import subprocess
import sys


MODULES = {'ntoskrnl.exe': 'ntoskrnl.exe', 'hal.dll': 'hal', 'wdfldr.sys': 'wdfldr.sys'}
# MmGetSystemRoutineAddress in dlls/ntoskrnl.exe/ntoskrnl.c tries HAL only
# if GetProcAddress returned NULL. An exported .spec stub is still a hit.
ROUTINE_MODULES = ('ntoskrnl.exe', 'hal.dll')
VIEWS = {'ARM64': 'ARM64X (native ARM64)', 'AMD64': 'ARM64EC'}


def readobj(path, option):
    return subprocess.run(['llvm-readobj', option, str(path.resolve())], check=True,
                          stdout=subprocess.PIPE, text=True).stdout


def imports(text):
    machine = re.findall(r'^Format: (\S+)', text, re.M)
    if machine not in (['COFF-ARM64'], ['COFF-x86-64']):
        raise ValueError('expected an ARM64 or AMD64 provider')
    names = set()
    for block in re.findall(r'^Import \{\n([^}]+)\}', text, re.M):
        module = re.search(r'^ +Name: (\S+)', block, re.M)
        if not module or module[1].lower() not in MODULES:
            raise ValueError('unexpected provider import module')
        for symbol in re.findall(r'^ +Symbol: (\S+) \(\d+\)$', block, re.M):
            names.add((module[1].lower(), symbol))
    if not names or len(names) != text.count('Symbol:') or 'DelayImport {' in text:
        raise ValueError('empty, duplicate or unsupported provider imports')
    return ('ARM64' if machine[0] == 'COFF-ARM64' else 'AMD64'), names


def exports(text, arch):
    native, separator, hybrid = text.partition('HybridObject {')
    if (not separator or separator in hybrid or
            re.findall(r'^[ \t]*Format: (\S+)', native, re.M) != ['COFF-ARM64X'] or
            re.findall(r'^[ \t]*Format: (\S+)', hybrid, re.M) != ['COFF-ARM64EC']):
        raise ValueError('need llvm-readobj with both ARM64X views')
    view = native if arch == 'ARM64' else hybrid
    result = {}
    for name, kind, value in re.findall(r'Export \{\s+Ordinal: \d+\s+Name: (\S+)\s+(RVA|ForwardedTo): (\S+)\s+\}', view):
        if kind == 'RVA' and not int(value, 0):
            raise ValueError('empty export RVA for ' + name)
        result[name] = value if kind == 'ForwardedTo' else None
    if not result or len(result) != view.count('Export {'):
        raise ValueError('empty, duplicate or unsupported system exports')
    return result


def spec_stubs(spec, arch):
    # winebuild's -arch=x86_64 also selects ARM64EC, but -arch=arm64 does not.
    cpus = {'win64', 'arm64', 'aarch64'} if arch == 'ARM64' else {'win64', 'arm64ec', 'x86_64', 'amd64'}
    names = set()
    for line in spec.splitlines():
        fields = line.partition('#')[0].split()
        if len(fields) < 3 or fields[1] != 'stub' or not re.fullmatch(r'@|\d+', fields[0]):
            continue
        selectors = set()
        for field in fields[2:]:
            if field.startswith('-arch='):
                selectors.update(field[6:].split(','))
            elif field == '-i386':
                selectors.add('i386')
            elif not field.startswith('-'):
                excluded = {s[1:] for s in selectors if s.startswith('!')}
                if not selectors or selectors & cpus or (excluded and excluded.isdisjoint(cpus)):
                    names.add(field.split('(')[0])
                break
    return names


def resolve(key, tables, stubs):
    chain = []
    while key not in chain:
        chain.append(key)
        module, symbol = key
        if module not in tables:
            raise ValueError('forwarder outside the driver modules: ' + module)
        if symbol not in tables[module]:
            return 'absent', chain
        target = tables[module][symbol]
        if target is None:
            return ('spec-stub' if symbol in stubs[module] else 'named'), chain
        if len(chain) > 32:  # dlls/ntdll/loader.c: find_forwarded_export
            raise ValueError('forwarder depth exceeds 32 at ' + '!'.join(key))
        module, _, symbol = target.rpartition('.')
        if not module or not symbol or symbol.startswith('#'):
            raise ValueError('unsupported named forwarder: ' + target)
        if '.' not in module:  # Wine's build_import_name appends .dll, not .exe.
            module += '.dll'
        key = module.lower(), symbol
    raise ValueError('forwarder cycle at ' + '!'.join(key))


def classify(key, tables, stubs):
    return resolve(key, tables, stubs)[0]


def read_modules(runtime, source, modules):
    images = {}
    for module in modules:
        directory = MODULES[module]
        text = readobj(runtime / 'lib/wine/aarch64-windows' / module, '--coff-exports')
        spec = (source / 'dlls' / directory / (directory + '.spec')).read_text()
        images[module] = text, spec
    return images


def tables_for(images, arch):
    tables, stubs = {}, {}
    for module, (text, spec) in images.items():
        tables[module] = exports(text, arch)
        stubs[module] = spec_stubs(spec, arch)
    return tables, stubs


def inventory(runtime, source, providers):
    images, views = None, {}
    for provider in providers:
        arch, names = imports(readobj(provider, '--coff-imports'))
        if images is None:
            images = read_modules(runtime, source, MODULES)
        if arch not in views:
            views[arch] = tables_for(images, arch)
        report(arch, names, *views[arch])


def report(arch, names, tables, stubs):
    groups = collections.defaultdict(list)
    for key in sorted(names):
        groups[classify(key, tables, stubs)].append('!'.join(key))
    print(f"{arch}: {len(names)} imports, {len(groups['named'])} named (not spec-stubs), "
          f"{len(groups['absent'])} absent, {len(groups['spec-stub'])} spec-stubs")
    for label in ('absent', 'spec-stub'):
        for name in groups[label]:
            print(f'  {label}: {name}')


def routine_lookup(name, tables, stubs):
    kind, via = 'absent', ''
    details, targets = [], set()
    for module in ROUTINE_MODULES:
        status, chain = resolve((module, name), tables, stubs)
        path = module + ''.join(' -> ' + '!'.join(key) for key in chain[1:])
        details.append(f'{path}={status}')
        if status != 'absent':
            if not targets:
                kind, via = status, ' via ' + module
            targets.add(chain[-1])
    # A forwarding alias of the same terminal export is not a second target.
    if len(targets) > 1:
        details.append('ambiguous exports: distinct targets')
    return kind, f"  {name}: {kind}{via} ({'; '.join(details)})"


def wdk_inventory(runtime, source, names):
    images = read_modules(runtime, source, ROUTINE_MODULES)
    lines = []
    for arch in VIEWS:
        tables, stubs = tables_for(images, arch)
        results = [routine_lookup(name, tables, stubs) for name in names]
        counts = collections.Counter(kind for kind, _ in results)
        lines.append(f"{VIEWS[arch]}: {len(names)} WDK names, named={counts['named']}, "
                     f"spec-stub={counts['spec-stub']}, absent={counts['absent']}")
        lines.extend(line for _, line in results)
    print('\n'.join(lines))


def main(argv=None):
    parser = argparse.ArgumentParser(
        usage='%(prog)s runtime source (provider [provider ...] | --wdk-names NAME [NAME ...])',
        description=__doc__, allow_abbrev=False)
    parser.add_argument('runtime', type=Path)
    parser.add_argument('source', type=Path)
    parser.add_argument('provider', nargs='*', type=Path)
    parser.add_argument('--wdk-names', nargs='+', action='extend', metavar='NAME',
                        help='check public names in ntoskrnl.exe then hal.dll, both ARM64X views (no provider)')
    args = parser.parse_args(argv)
    if bool(args.provider) == bool(args.wdk_names):
        parser.error('supply either providers or --wdk-names, not both')
    if args.wdk_names:
        if any(not re.fullmatch(r'[A-Za-z_][A-Za-z_0-9]*', name) for name in args.wdk_names):
            parser.error('expected bare public WDK API names')
        if len(set(args.wdk_names)) != len(args.wdk_names):
            parser.error('duplicate WDK names')
    try:
        if args.wdk_names:
            wdk_inventory(args.runtime, args.source, args.wdk_names)
        else:
            inventory(args.runtime, args.source, args.provider)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f'kmdf-imports: {error}', file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
