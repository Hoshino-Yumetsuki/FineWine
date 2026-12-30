#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Inventory imports of a source-built KMDF provider without loading a driver.

Use matching standalone runtime and patched Wine source trees. A named export
that isn't a .spec stub can still be a C stub or have incomplete semantics.
"""

import argparse
import collections
from pathlib import Path
import re
import subprocess
import sys


MODULES = {'ntoskrnl.exe': 'ntoskrnl.exe', 'hal.dll': 'hal', 'wdfldr.sys': 'wdfldr.sys'}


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
    if not separator or '\nFormat: COFF-ARM64X\n' not in native or 'Format: COFF-ARM64EC\n' not in hybrid:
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


def classify(key, tables, stubs):
    seen = set()
    while key not in seen:
        seen.add(key)
        module, symbol = key
        if module not in tables:
            raise ValueError('forwarder outside the driver modules: ' + module)
        if symbol not in tables[module]:
            return 'absent'
        if symbol in stubs[module]:
            return 'spec-stub'
        target = tables[module][symbol]
        if not target:
            return 'named'
        module, symbol = target.rsplit('.', 1)
        key = module.lower(), symbol
    raise ValueError('forwarder cycle at ' + '!'.join(key))


def inventory(runtime, source, providers):
    images, stubs, views = {}, {}, {}
    for provider in providers:
        arch, names = imports(readobj(provider, '--coff-imports'))
        if not images:
            for module, directory in MODULES.items():
                images[module] = readobj(runtime / 'lib/wine/aarch64-windows' / module, '--coff-exports')
                spec = (source / 'dlls' / directory / (directory + '.spec')).read_text()
                stubs[module] = set(re.findall(r'^\s*(?:@|\d+)\s+stub\s+(?:-\S+\s+)*(\S+)', spec, re.M))
        if arch not in views:
            views[arch] = {module: exports(text, arch) for module, text in images.items()}
        report(arch, names, views[arch], stubs)


def report(arch, names, tables, stubs):
    groups = collections.defaultdict(list)
    for key in sorted(names):
        groups[classify(key, tables, stubs)].append('!'.join(key))
    print(f"{arch}: {len(names)} imports, {len(groups['named'])} named (not spec-stubs), "
          f"{len(groups['absent'])} absent, {len(groups['spec-stub'])} spec-stubs")
    for label in ('absent', 'spec-stub'):
        for name in groups[label]:
            print(f'  {label}: {name}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime', type=Path)
    parser.add_argument('source', type=Path)
    parser.add_argument('provider', nargs='+', type=Path)
    args = parser.parse_args()
    try:
        inventory(args.runtime, args.source, args.provider)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(f'kmdf-imports: {error}', file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
