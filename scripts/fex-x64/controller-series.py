# SPDX-License-Identifier: LGPL-2.1-or-later
"""Portable HIDClass/XInput changes; the Mac half is staged by stage-controllers.sh."""
from hashlib import sha256
from pathlib import Path
import re

HERE = Path(__file__).resolve().parent
BUS = 'dlls/winebus.sys/'
FILES = {
    '0080': (BUS + 'main.c',),
    '0084': (BUS + 'main.c', BUS + 'bus_iohid.c', BUS + 'dualsense-guest.h', BUS + 'dualsense-wire.h'),
    '0085': ('dlls/hidclass.sys/hid.h', 'dlls/hidclass.sys/pnp.c', 'dlls/xinput1_3/main.c'),
}
SERIES = tuple(FILES)
# The transport is paired with specific report layouts. Review both endpoints together.
REVIEWED = {
    '0080': 'cb0fff33204a95a5e9d980946512786bbb9d38e3a883465a6b2adaa6cd0e0935',
    '0084': '821bc40d187fd55cbbc56c530e6ebc4fbd6d119a07330a0c74e75cb141bf37c4',
    '0085': 'ce4becc599b98e290eb7222400ffe2b8125b17dc8732c493b4df361b83ef3fbc',
    '0087': 'a54ed8b1ec45313ebf0b59e95aa9527241d2935c1b80632171a83f358da9d9bc',
    '0088': '4733a9e7ab0767b98e6e7499e5cb682bc7368d7b571289cf46b955cfcdc3072f',
}


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in SERIES


def reviewed(path):
    if path.is_symlink() or not path.is_file() or sha256(path.read_bytes()).hexdigest() != REVIEWED.get(path.name[:4]):
        raise ValueError(f'review the DualSense adapter against {path.name}')
    return path.read_text()


def _add_header(name):
    src = HERE / name
    if src.is_symlink() or not src.is_file():
        raise ValueError(f'missing controller source: {name}')
    text = src.read_text().splitlines()
    return (f'diff --git a/{BUS}{name} b/{BUS}{name}\nnew file mode 100644\n--- /dev/null\n+++ b/{BUS}{name}\n'
            f'@@ -0,0 +1,{len(text)} @@\n' + ''.join(f'+{line}\n' for line in text))


def adapt(path):
    if not required(path):
        raise ValueError('expected shared controller patch')
    number = path.name[:4]
    chunks = re.split(r'(?m)(?=^diff --git )', reviewed(path))
    result = ''
    for file in FILES[number]:
        if file == BUS + 'bus_iohid.c':
            # Replace the stub on Linux only. IOHID.framework never enters a Wine ELF image.
            result += f'''diff --git a/{file} b/{file}
--- a/{file}
+++ b/{file}
@@ -509,6 +509,10 @@
     return STATUS_SUCCESS;
 }}
\x20
+#elif defined(__linux__)
+
+#include "dualsense-guest.h"
+
 #else
\x20
 NTSTATUS iohid_bus_init(void *args)
'''
        elif file.startswith(BUS + 'dualsense-'):
            result += _add_header(Path(file).name)
        else:
            part, = (chunk for chunk in chunks if chunk.startswith(f'diff --git a/{file} b/{file}\n'))
            if file == 'dlls/hidclass.sys/pnp.c':
                # Leave the keyboard line directly above the removal lock. The portable
                # 0208 adapter uses it as its anchor, including builds without XInput.
                keyboard = '             if (pdo->is_keyboard) IoSetDeviceInterfaceState( &pdo->keyboard_link_name, FALSE );\n'
                xinput = '+            if (pdo->is_xinput) IoSetDeviceInterfaceState( &pdo->xinput_link_name, FALSE );\n'
                if part.count(keyboard + xinput) != 1:
                    raise ValueError('review HIDClass interface removal order')
                part = part.replace(keyboard + xinput, xinput + keyboard)
            # Keep the receipt independent from the mere presence of a DLL with this name.
            markers = {'dlls/hidclass.sys/pnp.c': ('+static BOOL has_haptics_collection(', 'HID'),
                       'dlls/xinput1_3/main.c': ('+    if (usage == HID_USAGE_GENERIC_HATSWITCH)', 'XInput'),
                       BUS + 'main.c': ('+static BOOL get_usb_container_id(', 'PE')}
            if file in markers and number != '0084':
                anchor, tag = markers[file]
                if part.count(anchor) != 1:
                    raise ValueError(f'ambiguous controller marker: {file}')
                marker = f'+    static const char fw_ds_abi[] __attribute__((used)) = "FineWine.DualSense.{tag}.v1";\n'
                part = part.replace(anchor, marker + anchor)
            result += part
    return result
