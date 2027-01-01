#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Check WSD transitions through Wine's actual key map and queue rules.

python3 -IB tests/winemac/fex-key-handoff.py /prepared/wsd /prepared/wine
Accepts exports immediately before or after host 0030 / wine 0024. All
staging, extraction and compilation is temporary. No window server, AppKit
application, hardware, clipboard or Wine process is used.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
PATCHES = HERE.parents[1] / 'patches/fex-darwin'


def section(source, start, stop):
    if source.count(start) != 1:
        raise ValueError(f'expected one {start!r}')
    i = source.index(start)
    return source[i:source.index(stop, i)]


def function(source, start):
    return section(source, start, '\n}') + '\n}\n'


def check(work, wsd, wine):
    env = dict(PATH='/usr/bin:/bin', TMPDIR=str(work), HOME=str(work), LC_ALL='C',
               CLANG_MODULE_CACHE_PATH=str(work / 'modules'), GIT_CEILING_DIRECTORIES=str(work.parent),
               GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', GIT_ALLOW_PROTOCOL='', GIT_NO_LAZY_FETCH='1')

    def run(*args, **kw):
        return subprocess.run(args, cwd=work, env=env, timeout=45, **kw)

    host = work / 'wsd'
    host.mkdir()
    for f in wsd.iterdir():
        if f.suffix in ('.m', '.h', '.inc') and f.is_file():
            shutil.copyfile(f, host / f.name)
    path = Path('dlls/wineobelisk.drv/obelisk.c')
    (work / path).parent.mkdir(parents=True)
    shutil.copyfile(wine / path, work / path)
    for patch in ('host/0030-key-handoff.patch', 'wine/0024-right-shift.patch'):
        command = ('/usr/bin/git', 'apply', '--whitespace=error')
        if not run(*command, '--check', PATCHES / patch, capture_output=True).returncode:
            run(*command, PATCHES / patch, check=True)
        else:
            run(*command, '--check', '-R', PATCHES / patch, check=True)
    run('/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-Wall', '-Werror', '-Wno-deprecated-declarations',
        '-fsyntax-only', host / 'wsd.m', check=True)

    source = (host / 'wsd.m').read_text()
    driver = (work / path).read_text()
    queue = (wine / 'server/queue.c').read_text()
    keys = (host / 'FineWineMacKeys.h').read_text()
    host_wire = (host / 'wsd_protocol.h').read_text()
    guest_wire = (wine / path.parent / 'wsd_protocol.h').read_text()
    for start in ('enum { WSD_KEY_DOWN', 'struct wsd_ev_key {'):
        if section(host_wire, start, '};') != section(guest_wire, start, '};'):
            raise ValueError('host/guest key record mismatch')
    # Compile the exact key-only pieces. The stub device reports layout and
    # physical modifier state from the fixture, never from the HID system.
    (work / 'keys.inc').write_text(section(keys, 'typedef struct {', '/* Call for key-down/up') +
                                  section(source, 'static BOOL g_left_option_alt', '/* Main thread only.'))
    # Keep the actual event encoder and held-key bookkeeping. Exclude any
    # pasteboard preflight between obtaining the window and encoding a key.
    post = function(source, '- (void)postKey:')
    start = post.index('  WsdWindow *w = self.ww;')
    encoder = post[:post.index('\n', start) + 1] + post[post.index('  struct wsd_ev_key k = '):]
    (work / 'view.inc').write_text(function(source, '- (void)resetCommandKeys {') + encoder +
                                   function(source, '- (void)syncCommand:') +
                                   section(source, '- (void)key:(NSEvent *)e down:', '- (void)button:'))
    (work / 'window.inc').write_text(section(source, '- (void)noteKey:(uint32_t)code down:(BOOL)down {',
                                            '/* Caps Lock is a toggle:') +
                                     function(source, '- (void)releaseHeldKeys {') +
                                     function(source, '- (void)pressHeldModifiers {') +
                                     function(source, '- (void)windowDidResignKey:'))
    (work / 'driver.inc').write_text(section(driver, 'static const struct { WORD vk; WORD scan; } keymap[128]',
                                            '\n};') + '\n};\n' + function(driver, 'static void send_key( HWND hwnd,'))
    # Wine 12 chooses modifier sides *after* NtUserSendHardwareInput. Do not
    # substitute an assertion about the upstream wVk for the actual result.
    (work / 'normalize.inc').write_text(section(queue, '    switch (vkey)\n    {\n    case 0:\n        if (unicode)',
                                               '    message_code = '))
    (work / 'state.inc').write_text(function(queue, 'static void set_input_key_state(') +
                                    function(queue, 'static void update_key_state('))
    headers = (wine / 'include/winuser.rh').read_text() + (wine / 'include/winuser.h').read_text()
    defines = re.findall(r'^#define[ \t]+(?:VK_\w+|WM_(?:KEY|SYSKEY|[LMRX]BUTTON)\w+|XBUTTON[12]|KEYEVENTF_\w+)[ \t]+[^\n]+',
                         headers, re.M)
    (work / 'win-keys.inc').write_text('\n'.join(defines) + '\n')
    run('/usr/bin/clang', '-std=gnu17', '-fobjc-arc', '-O2', '-Wall', '-Werror', '-I', work, '-I', host,
        HERE / 'fex-key-handoff.m', '-framework', 'Foundation', '-o', 'check', check=True)
    run('./check', check=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wsd', type=Path)
    parser.add_argument('wine', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='fex-key-handoff-') as tmp:
        check(Path(tmp).resolve(), args.wsd.resolve(strict=True), args.wine.resolve(strict=True))
