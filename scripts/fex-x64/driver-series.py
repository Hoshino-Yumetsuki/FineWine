# SPDX-License-Identifier: LGPL-2.1-or-later
"""WDM/SCM diffs for Wine 12.0-rc1 (42c95e676ec8). The shared queue owns staging and order."""

import hashlib
from pathlib import Path
import re


# The shared application selection supplies 0241 (ConfigMgr) before 0242.
SERIES = ('0197', '0214', '0218', '0232', '0242', '0250', '0252', '0263', '0270')

# Pin only transformed diffs, excluding their mail headers. Each pair replaces
# complete context lines; no hunk header, addition or deletion is rewritten.
_REBASE = {
    # The original driver's last reference still calls free_driver_object().
    # No separate registry_path, service_type or stop_status on this baseline.
    '0214': ('cdc8f7ebb273c35101e66606e183edb64300230fa69b683f04216b8db504e9ce', (
        ('     return status ? status : stop_status;', '     return status;'),
        ('     RtlFreeUnicodeString( &driver->registry_path );', '     free_kernel_object( driver );'),
        ('     UNICODE_STRING registry_path;\n     SERVICE_STATUS_HANDLE service_handle;\n     DWORD service_type;',
         '     SERVICE_STATUS_HANDLE service_handle;\n     struct wine_rb_entry entry;\n     struct list root_pnp_devices;'),
    )),
    # 0197 supplies KTHREAD.teb, but not 0217's processor APIs or affinity rename.
    '0218': ('4df58ef2cc36299c636f789fbb3725f0b6f7a5b2557d9ee70a4387e963b86234', (
        (' ULONG     WINAPI KeGetCurrentProcessorNumberEx(PROCESSOR_NUMBER*);',
         ' PKTHREAD  WINAPI KeGetCurrentThread(void);'),
        (' BOOLEAN   WINAPI KeInsertDeviceQueue(KDEVICE_QUEUE*,KDEVICE_QUEUE_ENTRY*);\n'
         ' ULONG_PTR WINAPI KeIpiGenericCall(PKIPI_BROADCAST_WORKER,ULONG_PTR);',
         ' void      WINAPI KeInitializeTimer(KTIMER*);\n'
         ' BOOLEAN   WINAPI KeInsertDeviceQueue(KDEVICE_QUEUE*,KDEVICE_QUEUE_ENTRY*);'),
        (' KAFFINITY WINAPI KeQueryGroupAffinity(USHORT);', ' void      WINAPI KeQuerySystemTime(LARGE_INTEGER*);'),
        ('     KAFFINITY system_affinity;', '     KAFFINITY user_affinity;'),
    )),
    # Only the function following the removed IoGetDeviceInterfaces stub differs.
    '0242': ('ce7e9b23c2b4a74d7b441430d99067456cab8253fd2b15e0fb5ae41e236aaf4a', (
        (' static void wait_for_irp( KEVENT *event )\n {',
         ' /***********************************************************************\n'
         '  *           IoGetDeviceObjectPointer   (NTOSKRNL.EXE.@)'),
    )),
    # Append the public push locks to the actual Wine 12 spec tail. Replace
    # three absent timer/mutex declarations with three adjacent resource APIs.
    # 0252 then matches the new tail without any adaptation.
    '0250': ('946e1c572aa06fd88872eeb07cfb5b4a4f8b9aad0a5216179b2f936052e7c662', (
        (' @ stdcall IoWMIDeviceObjectToProviderId(ptr)\n @ stdcall IoUnregisterPlugPlayNotificationEx(ptr)\n'
         ' @ stdcall -arch=arm64 PsGetProcessWow64Process(ptr)',
         ' \n @ cdecl wine_ntoskrnl_main_loop(long)\n @ cdecl wine_enumerate_root_devices(wstr)'),
        (' void      WINAPI ExQueryTimerResolution(ULONG*,ULONG*,ULONG*);',
         ' BOOLEAN   WINAPI ExIsResourceAcquiredExclusiveLite(ERESOURCE*);\n'
         ' ULONG     WINAPI ExIsResourceAcquiredSharedLite(ERESOURCE*);\n'
         ' void *    WINAPI ExRegisterCallback(PCALLBACK_OBJECT,PCALLBACK_FUNCTION,void*);'),
        (' BOOLEAN   WINAPI ExSetTimer(PEX_TIMER,LONGLONG,LONGLONG,PEXT_SET_PARAMETERS);\n'
         ' ULONG     WINAPI ExSetTimerResolution(ULONG,BOOLEAN);', ' ULONG     WINAPI ExSetTimerResolution(ULONG,BOOLEAN);'),
        (' BOOLEAN FASTCALL ExTryToAcquireFastMutex(FAST_MUTEX*);\n void      WINAPI ExUnregisterCallback(void*);',
         ' void      WINAPI ExUnregisterCallback(void*);'),
    )),
}


def read_patch(patches: Path, number: str) -> tuple[str, str]:
    """Return the original filename and git diff without modifying either tree."""
    if number not in SERIES:
        raise ValueError(f'not a shared driver patch: {number}')
    matches = list(patches.glob(f'{number}-*.patch'))
    if len(matches) != 1 or matches[0].is_symlink() or not matches[0].is_file():
        raise ValueError(f'expected one regular {number} patch in {patches}')
    path = matches[0]
    data = path.read_bytes()
    start = re.search(rb'^diff --git a/', data, re.MULTILINE)
    if not start:
        raise ValueError(f'no git diff in {path.name}')
    body = data[start.start():]
    diff = body.decode('utf-8')
    if number in _REBASE:
        digest, contexts = _REBASE[number]
        if hashlib.sha256(body).hexdigest() != digest:
            raise ValueError(f'unreviewed {number} diff: {path.name}')
        for old, new in contexts:
            anchor = f'\n{old}\n'
            if diff.count(anchor) != 1:
                raise ValueError(f'expected one {number} context: {old}')
            diff = diff.replace(anchor, f'\n{new}\n')
    return path.name, diff
