/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build the consumer and both DLLs for each width. Mark only the non-native
 * FW_PLUGIN build as a Wine builtin with winebuild.
 */
#ifdef FW_PLUGIN

/* The native seed has the requested width but no passing export. */
#if defined(FW_NATIVE)
#define PROBE FwFlatNative
#elif defined(__i386__)
#define PROBE FwFlat32
#elif defined(__x86_64__)
#define PROBE FwFlat64
#else
#error Build for i686 or x86_64
#endif

__declspec(dllexport) unsigned __cdecl PROBE(void)
{
    return 8 * sizeof(void *);
}

#else

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

typedef unsigned (__cdecl *probe_fn)(void);

int main(void)
{
    const unsigned bits = 8 * sizeof(void *);
    const char *symbol = bits == 32 ? "FwFlat32" : "FwFlat64";
    /* Wine opens a PE before it looks for a builtin replacement. Neither
     * the EXE directory nor the Windows search path supplies this image. */
    HMODULE dll = LoadLibraryW(bits == 32 ? L"C:\\fw-flat\\seed32\\fw_flatprobe.dll"
                                         : L"C:\\fw-flat\\seed64\\fw_flatprobe.dll");
    if (!dll)
    {
        printf("FW_FLAT PE%u FAIL LoadLibraryW=%lu\n", bits, GetLastError());
        return 2;
    }

    probe_fn probe = (probe_fn)(void *)GetProcAddress(dll, symbol);
    if (!probe)
    {
        DWORD error = GetLastError();
        if (GetProcAddress(dll, "FwFlatNative"))
            printf("FW_FLAT PE%u FAIL native seed loaded\n", bits);
        else
            printf("FW_FLAT PE%u FAIL GetProcAddress(%s)=%lu\n", bits, symbol, error);
        FreeLibrary(dll);
        return 3;
    }

    unsigned actual = probe();
    FreeLibrary(dll);
    printf("FW_FLAT PE%u %s %s=%u\n", bits, actual == bits ? "PASS" : "FAIL", symbol, actual);
    return actual == bits ? 0 : 4;
}

#endif
