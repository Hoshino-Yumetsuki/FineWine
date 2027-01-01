# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project 0110's actual control clients and AppKit class; Obelisk owns placement."""
from hashlib import sha256
from pathlib import Path
import re

LAYOUT = 'dlls/winemac.drv/maclook.h'
CLIENT = 'dlls/winemac.drv/maclook_client.h'
FILES = {'0110': ('dlls/comctl32/progress.c', 'dlls/comctl32/trackbar.c', 'dlls/comctl32_v6/button.c',
                  'dlls/user32/button.c', LAYOUT, CLIENT)}
SERIES = tuple(FILES)
REVIEWED = '353f2030adbafea4577c273b03775251fc3a89da5788efb69d243629120b2f0b'


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def _read(path):
    if not required(path) or path.is_symlink() or not path.is_file() or sha256(path.read_bytes()).hexdigest() != REVIEWED:
        raise ValueError('review changed or ambiguous live control source 0110')
    return {section.split(' b/', 1)[0]: 'diff --git a/' + section
            for section in path.read_text().split('diff --git a/')[1:]}


def _added(section):
    return ''.join(line[1:] for line in section.splitlines(True) if line.startswith('+') and not line.startswith('+++'))


def _append(name, tail, text):
    # The preceding patches have only staged the static Mac-look subset.
    additions = ''.join('+' + line for line in text.splitlines(True))
    return (f'diff --git a/{name} b/{name}\n--- a/{name}\n+++ b/{name}\n'
            f'@@ -183,3 +183,3 @@\n }}\n \n{additions} #endif /* __WINE_MACDRV_{tail}_H */\n')


def adapt(path: Path):
    parts = _read(path)
    clients = ''.join(parts[name] for name in FILES['0110'][:-2])
    # Win32 trackbar limits may cover the whole signed range.
    clients = clients.replace('(infoPtr->lRangeMax - infoPtr->lRangeMin) / infoPtr->uTicFreq',
                              '((ULONGLONG)((LONGLONG)infoPtr->lRangeMax - infoPtr->lRangeMin)) / infoPtr->uTicFreq')
    layout = _added(parts[LAYOUT]).split('\n', 1)[1]
    h = (f'diff --git a/{LAYOUT} b/{LAYOUT}\n--- a/{LAYOUT}\n+++ b/{LAYOUT}\n'
         '@@ -54,3 +54,31 @@\n };\n \n' + ''.join('+' + line for line in layout.splitlines(True)) +
         ' #endif /* __WINE_MACDRV_MACLOOK_H */\n')
    client = _added(parts[CLIENT]).replace('MACDRV_UNIX_LIVE_CONTROL', 'obeliskdrv_unix_func_live')
    client = client.replace('!(handle = maclook_driver( FALSE ))', '!maclook_controls_enabled() || !(handle = maclook_handle)')
    client = client.replace('    /* a subclassed control', '''    /* Printing/snapshots need their own complete pixels. Do not tear down a live view. */
    if (!hdc || GetObjectType( hdc ) != OBJ_DC) return FALSE;
    if (title && lstrlenW( title ) >= ARRAY_SIZE(params.title))
    {
        maclook_live_remove( hwnd );
        return FALSE;
    }

    /* a subclassed control''')
    client = ('static const char fw_live_pe_marker[] __attribute__((used)) = "FineWine.LiveControls.PE.v1";\n'
              'C_ASSERT( sizeof(struct macdrv_live_control_params) == 284 );\n\n' + client)
    return clients + h + _append(CLIENT, 'MACLOOK_CLIENT', client)


def renderer(path: Path):
    """The original view is not ARC. Stage just it and its flags, not Cocoa windows or events."""
    parts = _read(path)
    text = _added(parts['dlls/winemac.drv/cocoa_livecontrols.m'])
    body = text[text.index('/* A Windows label'):text.index('static NSMutableDictionary<NSNumber*, WineLiveControlView*>* live_views;')]
    body = re.sub(r'    - \(void\) dealloc\n    \{.*?\n    \}\n\n', '', body, flags=re.S)
    body = body.replace('            [control release];\n', '').replace('[[self makeControl] retain]', '[self makeControl]')
    body = body.replace('[[[NSProgressIndicator alloc] initWithFrame:bounds] autorelease]',
                        '[[NSProgressIndicator alloc] initWithFrame:bounds]')
    body = body.replace('max > min ? max : min + 1', 'max > min ? max : (double)min + 1')
    flags = _added(parts[LAYOUT]).split('\n', 1)[1].split('struct macdrv_live_control_params\n')[0]
    return '// SPDX-License-Identifier: LGPL-2.1-or-later\n' + flags + body
