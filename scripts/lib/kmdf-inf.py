#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Render FineWine's optional KMDF demand service into a staged Wine INF.

Only the selected native architecture installs the image. CopyFiles, not
WineFakeDlls: this is a real native driver, not a builtin or a placeholder.
"""

import argparse
from pathlib import Path
import re
import sys


SERVICE = rb"""
[KmdfInstall]
CopyFiles=KmdfFiles
AddReg=KmdfMapping

[KmdfFiles]
Wdf01000.sys

[KmdfMapping]
HKLM,System\CurrentControlSet\Control\Wdf\Kmdf\KmdfLibrary\Versions\1,"Service",,"Wdf01000"

[KmdfService]
ServiceBinary="%12%\Wdf01000.sys"
ServiceType=1
StartType=3
ErrorControl=1
"""


def render(data: bytes, arch: str) -> bytes:
    if arch not in ('arm64', 'amd64') or re.search(rb'Wdf01000|Kmdf', data, re.I):
        raise ValueError('expected an unprovisioned Wine INF and a supported native architecture')
    section = b'DefaultInstall.nt' + arch.encode('ascii')
    additions = [
        (b'[' + section + b']\nNeeds=BaseInstall', b',KmdfInstall'),
        (b'[' + section + b'.Services]', b'\nAddService=Wdf01000,0,KmdfService'),
        (b'[WineSourceDirs]', b'\nKmdfFiles = kmdf'),
        (b'[DestinationDirs]', b'\nKmdfFiles = 12'),
    ]
    for anchor, add in additions:
        pattern = rb'^' + re.escape(anchor) + rb'$'
        data, n = re.subn(pattern, lambda m: m.group() + add, data, flags=re.M)
        if n != 1:
            raise ValueError(f'expected exactly one Wine INF section: {anchor!r}')
    return data + SERVICE


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('arch', choices=('amd64', 'arm64'))
    parser.add_argument('inf', type=Path)
    args = parser.parse_args()
    try:
        sys.stdout.buffer.write(render(args.inf.read_bytes(), args.arch))
    except (OSError, ValueError) as error:
        parser.error(str(error))
