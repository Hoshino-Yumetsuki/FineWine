#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Compile the real winemac mode picker and the guest's EV_DISPLAY decoder.

fex-mode-catalogue.py PREPARED_WSD EXPORTED_WINE ARM_WINEMAC_DISPLAY_C
No visible windows, NSApplication, desktop input, display writes or Wine process.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile


def section(text, start, end):
    if text.count(start) != 1:
        raise ValueError(f'expected one {start!r}')
    offset = text.index(start)
    return text[offset:text.index(end, offset)]


def check(host, tree, arm, tmp):
    drv = tree / 'dlls/wineobelisk.drv'
    if (drv / 'finewine-modes.h').read_bytes() != (host / 'finewine-modes.h').read_bytes():
        raise ValueError('different mode ABIs')
    native = arm.read_text()
    # Use the Mac driver's code, not a second model of how to filter modes.
    blocks = [native[:native.index('#if 0')]]
    for a, b in [('struct display_mode_descriptor\n{', 'static const WCHAR initial_mode_keyW'),
                 ('bool macdrv_any_display_has_retina_pixels(void)', 'static BOOL set_setting_value('),
                 ('static void free_display_mode_descriptor(', 'static struct display_mode_descriptor* create_original_display_mode_descriptor('),
                 ('static BOOL display_mode_matches_descriptor(', 'static int get_default_bpp('),
                 ('static CFDictionaryRef create_mode_dict(', 'void check_retina_status('),
                 ('static DEVMODEW *display_get_modes(', 'static void display_get_current_mode(')]:
        blocks.append(section(native, a, b))
    (tmp / 'mac.inc').write_text('\n'.join(blocks))
    guest = (drv / 'obelisk.c').read_text()
    (tmp / 'decode.inc').write_text(section(guest, 'static struct fw_mode display_modes[',
                                          'static UINT OBELISK_UpdateDisplayDevices('))
    (tmp / 'event.inc').write_text(section(guest, '    case WSD_EV_DISPLAY:', '    case WSD_EV_ERROR:'))
    env = dict(PATH='/usr/bin:/bin', HOME=str(tmp), CFFIXED_USER_HOME=str(tmp), TMPDIR=str(tmp),
               CLANG_MODULE_CACHE_PATH=str(tmp/'modules'), FINEWINE_NATIVE_DISPLAY_MODE='0', FINEWINE_GAME_INPUT_SOURCE='0')
    exe = tmp / 'catalogue'
    frameworks = 'Cocoa Metal MetalFX QuartzCore Carbon AudioToolbox CoreAudio IOKit UserNotifications'.split()
    subprocess.run(['/usr/bin/clang', '-arch', 'arm64', '-fobjc-arc', '-O2', '-Wall', '-Werror',
                    '-Wno-deprecated-declarations', '-I', tmp, '-I', host, Path(__file__).with_suffix('.m'),
                    host / 'FineWineMacHost.m', '-o', exe, *[v for f in frameworks for v in ('-framework', f)]],
                   check=True, timeout=90, env=env)
    imports = subprocess.check_output(['/usr/bin/nm', '-u', exe], text=True)
    for name in ('BeginDisplayConfiguration', 'ConfigureDisplay', 'CompleteDisplayConfiguration', 'DisplaySet',
                 'DisplayCapture', 'SetDisplayTransfer', 'CaptureAll', 'WarpMouse', 'AssociateMouse'):
        if '_CG' + name in imports:
            raise ValueError(f'forbidden import: CG{name}')
    subprocess.run([exe], check=True, timeout=30, env=env)


if __name__ == '__main__':
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as work:
        check(*(Path(a).resolve(strict=True) for a in sys.argv[1:]), Path(work))
