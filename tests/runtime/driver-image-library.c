/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Ordinary ARM64 PE DLL for driver-image-notify.c. No driver or IPC imports.
 */
#include <windows.h>

__declspec(dllexport) DWORD WINAPI OrchardImageProbe(void)
{
    return 0x4f524348;
}
