#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline: fex-display-resync.py PREPARED_WSD_DIR EXPORTED_WINE_SOURCE

Compile only the display observers, snapshot, socket and Wine receive paths.
No WSD entry point, AppKit, CoreGraphics, Wine process or real windows.
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def section(text, start, end):
    if text.count(start) != 1:
        raise ValueError(f"expected one {start!r}")
    pos = text.index(start)
    return text[pos:text.index(end, pos)]


def function(text, start):
    return section(text, start, "\n}") + "\n}\n"


def test(wsd, wine, tmp):
    driver = wine / 'dlls/wineobelisk.drv'
    host = (wsd / 'wsd.m').read_text()
    guest = (driver / 'obelisk.c').read_text()
    protocols = [(p / 'wsd_protocol.h').read_text() for p in (wsd, driver)]
    for key, end in [('WSD_EV_DISPLAY =', ','), ('struct wsd_hdr {', '};'), ('struct wsd_hello_reply {', '};')]:
        if section(protocols[0], key, end) != section(protocols[1], key, end):
            raise ValueError(f'host/guest protocol mismatch: {key}')

    (tmp / 'send.inc').write_text(
        section(host, '- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra {',
                '- (void)error:(uint32_t)req'))
    (tmp / 'display.inc').write_text(
        section(host, 'static WsdScale scale_for_mode(', '/* For what has no axes:')
        + function(host, 'static struct wsd_hello_reply display_info(void) {')
        + function(host, 'static BOOL update_display(WsdClient *joining, BOOL refit) {')
        + function(host, 'static BOOL screens_changed(void) {')
        + function(host, 'static void set_display_mode(WsdClient *client, uint32_t width, uint32_t height) {'))
    (tmp / 'observers.inc').write_text(
        section(host, '    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidChangeScreenParametersNotification',
                '    static dispatch_source_t acc;'))
    (tmp / 'read.inc').write_text(function(guest, 'static BOOL read_all(') + function(guest, 'static BOOL wsd_read('))
    (tmp / 'event.inc').write_text(section(guest, '    case WSD_EV_DISPLAY:', '    case WSD_EV_ERROR:'))

    exe = tmp / 'resync'
    subprocess.run(['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-fno-modules', '-Wall', '-Wextra',
                    '-Werror', '-Wno-unused-parameter', '-I', tmp, '-I', wsd, Path(__file__).with_suffix('.m'),
                    '-framework', 'Foundation', '-o', exe], check=True, timeout=45)
    deps = subprocess.check_output(['/usr/bin/otool', '-L', exe], text=True)
    for lib in deps.splitlines()[1:]:
        if Path(lib.strip().split(' (')[0]).name not in {'Foundation', 'CoreFoundation', 'libSystem.B.dylib', 'libobjc.A.dylib'}:
            raise ValueError(f'unexpected dependency: {lib}')
    for value in (None, 'always', 'ALWAYS', '1', '', 'always '):
        env = os.environ.copy()
        env.pop('FINEWINE_DISPLAY_RESYNC', None)
        if value is not None:
            env['FINEWINE_DISPLAY_RESYNC'] = value
        subprocess.run([exe, 'force' if value == 'always' else 'changed'], env=env, check=True, timeout=5)
        print(f'PASS FINEWINE_DISPLAY_RESYNC={value!r}')


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as tmp:
        test(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(strict=True), Path(tmp))
