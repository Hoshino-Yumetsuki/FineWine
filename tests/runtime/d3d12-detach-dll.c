/* SPDX-License-Identifier: LGPL-2.1-or-later
 * x86_64-w64-mingw32-gcc -O2 -shared -nostdlib -Wl,--entry,DllMain \
 *     d3d12-detach-dll.c -o detach-dll.dll -lkernel32
 * Test only: exercise the final application Release during process teardown.
 * Link with DllMain as the PE entry point, without CRT startup. */
#define COBJMACROS
#include <windows.h>
#include <dxgi1_2.h>

static IDXGISwapChain1 *chain;
static HANDLE marker;
static BOOL require_final;

__declspec(dllexport) void WINAPI RetainForDetach(IDXGISwapChain1 *owned, HANDLE output, BOOL last)
{
    chain = owned;
    marker = output;
    require_final = last;
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    (void)instance;
    if (reason == DLL_PROCESS_DETACH && reserved && chain)
    {
        static const char returned[] = "detach: Release returned\n";
        static const char nonfinal[] = "detach: Release not final\n";
        DWORD written;
        ULONG refs = IDXGISwapChain1_Release(chain);
        if (require_final && refs)
            WriteFile(marker, nonfinal, sizeof(nonfinal) - 1, &written, NULL);
        else
            WriteFile(marker, returned, sizeof(returned) - 1, &written, NULL);
    }
    return TRUE;
}
