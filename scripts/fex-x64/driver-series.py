# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project the shared Wine driver series onto a plain AMD64 build.

The implementation belongs to the original patches. Here we only select
prerequisites, drop references to features not built for this ABI and
re-anchor context. Each substitution must match exactly, before git apply.
"""

from pathlib import Path


# The native series provides a few generic prerequisite changes before the
# runtime queue. 0010 and the selected parts of 0012 are intermediate inputs,
# not providers: the series below must replace them before configuration.
BASE = {
    'ARM/stage2-dwproton/ace-core': ('0003', '0005', '0006', '0015', '0017'),
    'ARM/stage1-macos': ('0010', '0011', '0012', '0014'),
}
# This block has a common server ABI. Exclude the Mach transport and the
# WoW64-only redirection changes. Application patches in the same interval
# are selected by the application profile, not a second time here.
SERIES = tuple(f'{n:04}' for n in range(197, 285) if n not in (
    205, 222, 223, 234, 236, 240, 241, 251, 256, 268, 269, 274, 275, 276, 282)) + ('0295',)
EXCLUDE = {'0198': 'dlls/ntdll/unix/server.c', '0199': 'dlls/wow64/virtual.c'}
REBASE = {'0199', '0204', '0208', '0226', '0228', '0246', '0247', '0262', '0277', '0278', '0280', '0283'}


def required(path):
    return (path.parent.name == 'runtime' and path.name[:4] in REBASE or
            path.parent.name == 'stage1-macos' and path.name.startswith('0012-'))


def adapt(path: Path):
    """Return a patch for git apply --recount, without context fuzz or rejects."""
    if not required(path):
        raise ValueError(f'not an adapted patch: {path.name}')
    number = path.name[:4]
    text = path.read_text()

    def replace(old, new, count=1):
        nonlocal text
        if text.count(old) != count:
            raise ValueError(f'{path.name}: expected {count} occurrences of {old!r}')
        text = text.replace(old, new)

    def omit(begin, end):
        nonlocal text
        if text.count(begin) != 1:
            raise ValueError(f'{path.name}: expected one {begin!r}')
        start = text.index(begin)
        stop = text.index(end, start + len(begin))
        text = text[:start] + text[stop:]

    query = 'NTSTATUS WINAPI SeQueryInformationToken( void *token, TOKEN_INFORMATION_CLASS class, void **info )\n'
    if number == '0012':
        # Keep the declaration and preimage replaced by 0295. Exclude the
        # unrelated zero-argument security descriptor stub and its spec hunk.
        omit('+NTSTATUS WINAPI SeCaptureSecurityDescriptor(', '+' + query)
        start = text.rindex('@@ -', 0, text.index('+@ stdcall SeCaptureSecurityDescriptor()'))
        text = text[:start] + text[text.index('@@ -', start + 1):]
    elif number in ('0204', '0228'):
        old = ' NTSTATUS WINAPI SeCaptureSecurityDescriptor(void)\n'
        if number == '0204':
            old += ' {\n     FIXME( "stub\\n" );\n'
        replace(old, ' ' + query)
    elif number == '0199':
        # No Mac memory logger around the unmap. Keep the actual view locks.
        for sign in '+-':
            replace(sign + '        if (memtrace_on()) memtrace_event( MT_UNMAP, view->base, view->size, 0, 0 );\n', '')
        replace('     }\n }\n \n+\n+/* virtual_mutex must be held by the caller. */',
                ' }\n \n+\n+/* virtual_mutex must be held by the caller. */')
    elif number == '0208':
        # hidclass has no platform-specific XInput interface here.
        replace('             if (pdo->is_xinput) IoSetDeviceInterfaceState( &pdo->xinput_link_name, FALSE );',
                '             if (pdo->is_keyboard) IoSetDeviceInterfaceState( &pdo->keyboard_link_name, FALSE );')
    elif number in ('0226', '0246'):
        replace(' #if defined(__i386__) || defined(__x86_64__) || defined(__aarch64__)',
                ' #if defined(__i386__) || defined(__x86_64__)')
    elif number == '0247':
        replace('  *           MmCopyMemory    (NTOSKRNL.@)', '  *           MmCopyVirtualMemory    (NTOSKRNL.@)')
    elif number == '0262':
        replace(' #endif\n \n static NTSTATUS find_file_in_dir(', '  */\n static NTSTATUS find_file_in_dir(')
    elif number in ('0277', '0278', '0280'):
        # This build has no callback-disabling setting. Always register and
        # dispatch the real events, with the original object type checks.
        guard = '    if (!ace_callbacks_enabled()) return'
        if number == '0277':
            replace('-' + guard + ';\n', '', 2)
            replace('+' + guard + ' STATUS_SUCCESS;\n', '')
        elif number == '0278':
            replace('-' + guard + ' STATUS_SUCCESS;\n', '')
            replace('+            else if (ace_callbacks_enabled()) mask |=', '+            else mask |=')
        else:
            replace('     return enabled;\n }\n \n-/* Invoke the registered',
                    '     return status;\n }\n \n-/* Invoke the registered')
            replace('-' + guard + ';\n', '', 2)
            replace('if ((type && type != PsProcessType && type != PsThreadType) || !ace_callbacks_enabled())',
                    'if (type && type != PsProcessType && type != PsThreadType)')
    return text


def verify(src):
    kernel = (src / 'dlls/ntoskrnl.exe/ntoskrnl.c').read_text()
    instr = (src / 'dlls/ntoskrnl.exe/instr.c').read_text()
    spec = (src / 'dlls/ntoskrnl.exe/ntoskrnl.exe.spec').read_text()
    loader = (src / 'dlls/wdfldr.sys/main.c').read_text()
    if ('call_driver_init( driver_object, keyname, driver_object->DriverInit )' not in kernel or
            '0xFFFF800000000000' not in kernel or
            'driver_object->DriverInit( driver_object, keyname )' not in kernel or
            'context->Rip &= 0x00007FFFFFFFFFFF' not in instr or
            any(s not in kernel for s in ('NTSTATUS WINAPI ZwOpenProcess(', '__ASM_GLOBAL_FUNC( PsGetContextThread,',
                                          'thread->process = PsInitialSystemProcess;')) or
            '@ stdcall -private ZwOpenProcess(ptr long ptr ptr)\n' not in spec or
            '@ stdcall SeQueryInformationToken(ptr long ptr)\n' not in spec or
            'NTSTATUS WINAPI SeQueryInformationToken( PACCESS_TOKEN token,' not in kernel or
            any(s in kernel for s in ('ace_callbacks_enabled(', 'SeCaptureSecurityDescriptor(void)')) or
            '__wine_wdf_bind(' not in loader or 'wdf_function_stub' in loader):
        raise ValueError('incomplete WDM/WDF patch application or unexpected driver policy')
