#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Run after host patches, on a private staged copy. Never modify the Wine checkout.
set -euo pipefail
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export LC_ALL=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL= GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1
[[ $# == 1 && -n $1 && ! -L $1 ]] || { echo 'usage: stage-controllers.sh WSD_DIR' >&2; exit 2; }
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "$1" && pwd)
source=${WINE_SRC_DIR:-$repo/build/finewine-runtime-src}
[[ -e $source/.git && -f $wsd/wsd.m && -f $wsd/build.sh && ! -L $wsd/wsd.m && ! -L $wsd/build.sh ]] || {
    echo 'stage-controllers: expected a staged WSD and a pinned Wine checkout (WINE_SRC_DIR)' >&2; exit 1;
}
work=$(mktemp -d "$wsd/.controllers.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
/usr/bin/git -C "$work" init -q --template=
python3 -IB - "$repo" "$wsd" "$source" "$work" <<'PY'
from hashlib import sha256
from pathlib import Path
import re, runpy, shutil, subprocess, sys
repo, wsd, source, work = map(Path, sys.argv[1:])
here = repo / 'scripts/fex-x64'
series = runpy.run_path(str(here / 'controller-series.py'))
pin, = re.findall(r'^WINE_COMMIT=([0-9a-f]{40})$', (repo/'finewine-sources.lock').read_text(), re.M)

def git(where, *args):
    return subprocess.check_output(['/usr/bin/git', '-C', where, *args])

def replace(text, old, new):
    if text.count(old) != 1:
        sys.exit(f'stage-controllers: review changed source at {old[:90]}')
    return text.replace(old, new)

def isolate(text, first, last):
    begin = text.index(first)
    return text[begin:text.index(last, begin)]

bus = work/'dlls/winebus.sys'
bus.mkdir(parents=True)
for name in ('dlls/winebus.sys/bus_iohid.c','dlls/winebus.sys/psh_hid_macros.h',
             'dlls/winebus.sys/pop_hid_macros.h','include/hidusage.h'):
    path = work/name
    path.parent.mkdir(exist_ok=True, parents=True)
    path.write_bytes(git(source, 'show', f'{pin}:{name}'))
if sha256((bus/'bus_iohid.c').read_bytes()).hexdigest() != '60e79906d47c44cf08746146e724a3d6041847a3f9943b3fc0fde34ce33b9654':
    sys.exit('stage-controllers: review the pinned Wine IOHID bus')
for number in ('0084', '0085', '0087', '0088'):
    patch, = (repo/'patches/runtime').glob(number+'-*.patch')
    series['reviewed'](patch)
    git(work,'apply','--include=dlls/winebus.sys/bus_iohid.c','--include=dlls/winebus.sys/dualshock4.h','--include=include/wine/dualsense_pad.h',patch)

# The real IOHID callbacks, USB and Bluetooth translators, descriptor augmentation,
# triggers, firmware detection, rumble and DS4 code stay in the original patches.
# WSD owns lifetime, the fixed set of report operations and the private IPC pair.
s = (bus/'bus_iohid.c').read_text()
body = isolate(s, '#include "dualshock4.h"', 'static inline struct iohid_device *impl_from_unix_device')
body += isolate(s,'static void CFStringToWSTR(', 'static void iohid_device_set_feature_report(')
body += isolate(s,'static io_service_t get_parent_class_object(', 'static void handle_DeviceMatchingCallback(')
body += isolate(s,'static void handle_DeviceMatchingCallback(', '    if (IOHIDDeviceConformsTo(')
body += isolate(s,'    impl->bt = bt_wired ?', '    bus_event_queue_device_created(')
body = replace(body,'    if (IOHIDDeviceOpen(IOHIDDevice, 0) != kIOReturnSuccess)', '''    if (desc.vid != SONY_VID || (desc.pid != DUALSENSE_PID && desc.pid != DS_EDGE_PID) ||
        (desc.bus_type != BUS_TYPE_USB && desc.bus_type != BUS_TYPE_BLUETOOTH)) return;
    if (!(impl = fw_reserve(IOHIDDevice))) return;
    if (IOHIDDeviceOpen(IOHIDDevice, 0) != kIOReturnSuccess)''')
body = replace(body, '        ERR("Failed to open HID device', '        fw_discard(impl);\n        ERR("Failed to open HID device')
body += '''    fw_announce(impl, &desc);
}
'''
# No Bluetooth audio endpoint is advertised by wineobeliskaudio; disable its
# side socket and keep only the shared Bluetooth control writer.
body = replace(body, '    if (impl->bt) impl->bt->no_haptics = as_ds4;', '''    if (bt_wired && !impl->bt) { fw_discard(impl); return; }
    if (impl->bt) impl->bt->no_haptics = TRUE;''')
body = replace(body,'    impl->buffer = malloc(length);', '''    if (!length || length > 4096 || !(impl->buffer = malloc(length))) return STATUS_UNSUCCESSFUL;''')
body = replace(body,'    const BYTE *base = CFDataGetBytePtr(data);', '''    if (!data || CFGetTypeID(data) != CFDataGetTypeID() || CFDataGetLength(data) <= 0 ||
        CFDataGetLength(data) > FW_PAD_MAX_DESCRIPTOR) return STATUS_UNSUCCESSFUL;
    const BYTE *base = CFDataGetBytePtr(data);''')
body = body.replace('    pthread_mutex_lock(&iohid_cs);\n    list_remove(&impl->unix_device.entry);\n    pthread_mutex_unlock(&iohid_cs);', '')
body = replace(body,'    IOHIDDeviceRegisterInputReportCallback(impl->device, NULL, 0, NULL, NULL);',
               '    IOHIDDeviceRegisterInputReportCallback(impl->device, impl->buffer, 0, NULL, NULL);')
body = body.replace('    struct unix_device *iface = (struct unix_device *)context;', '''    if (result != kIOReturnSuccess || !report || report_length <= 0 || report_length > FW_PAD_MAX_REPORT) return;
    struct unix_device *iface = (struct unix_device *)context;''')
body = body.replace('bus_event_queue_input_report(&event_queue, iface, ', 'fw_input(iface, ')
# WSD is not Wine; it must not use ~/.wine or a host game folder for markers.
pad = (work/'include/wine/dualsense_pad.h').read_text()
pad = pad.replace(isolate(pad,'static MGF_UNUSED int mgf_pad_dir(', '/* The settings,'), '''static int mgf_pad_dir(char *dir, size_t size, int create) { return 0; }

''')
pad = pad[:pad.index('/* What the modules have to say')] + '''static void mgf_pad_vlog(const char *format, va_list args) {}
#endif
'''
body = replace(body,'#include "wine/dualsense_pad.h"',pad)
body = replace(body,'#include "dualshock4.h"',(bus/'dualshock4.h').read_text())
for prefix in ('psh', 'pop'):
    macros = (bus/f'{prefix}_hid_macros.h').read_text().replace('#include <hidusage.h>',(work/'include/hidusage.h').read_text())
    body = replace(body, f'#include "{prefix}_hid_macros.h"',macros)
body = '/* SPDX-License-Identifier: LGPL-2.1-or-later */\n' + s[:s.index('#if 0')] + body
(work/'dualsense-translator.inc').write_text(body)
(work/'dualsense-notices.txt').write_text(s[:s.index('#if 0')] + (bus/'dualshock4.h').read_text().split('/* Some games')[0])
for name in ('dualsense-wire.h','dualsense-host.c'):
    path = here/name
    if path.is_symlink() or not path.is_file():sys.exit('stage-controllers: missing '+name)
    shutil.copyfile(path,work/name)
wsd_text = (wsd/'wsd.m').read_text()
wsd_text = replace(wsd_text,'    int ls = make_listener(dir, path, sizeof(path));', '''#ifdef FW_DUALSENSE
    extern int fw_dualsense_start(const char *);
    if (!fw_dualsense_start(dir)) return 1;
#endif
    int ls = make_listener(dir, path, sizeof(path));''')
build = replace((wsd/'build.sh').read_text(), '"$S/wsd.m" "$S/FineWineMacHost.m"',
                '-DFW_DUALSENSE=1 "$S/wsd.m" "$S/FineWineMacHost.m" "$S/dualsense-host.c"')
for name in ('dualsense-translator.inc','dualsense-notices.txt','dualsense-wire.h','dualsense-host.c'):
    (work/name).replace(wsd/name)
(wsd/'wsd.m').write_text(wsd_text)
(wsd/'build.sh').write_text(build)
PY
