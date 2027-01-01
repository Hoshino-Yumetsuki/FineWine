/* SPDX-License-Identifier: LGPL-2.1-or-later
 * This is an offline driver-transport test. Only run via fex-x64-gamma.py,
 * which substitutes a socket sink for WSD. Never set a hardware ramp. */
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "gamma:%d: %s failed (%lu)\n", \
                          __LINE__, #test, GetLastError()); return 1; } } while (0)

int main(int argc, char **argv)
{
    WORD ramp[3][256], actual[3][256], invalid[3][256] = {0};
    if (argc != 2 || strcmp(argv[1], "--socket-sink-only") || !GetModuleHandleW(L"ntdll.dll")) return 2;
    HDC dc = GetDC(NULL);
    CHECK(dc && GetModuleHandleW(L"wineobelisk.drv"));
    for (int color = 0; color < 3; ++color)
        for (int i = 0; i < 256; ++i) ramp[color][i] = (WORD)((250 - color) * i);
    CHECK(GetDeviceGammaRamp(dc, actual));
    CHECK(SetDeviceGammaRamp(dc, ramp));
    CHECK(!SetDeviceGammaRamp(dc, invalid));
    CHECK(GetDeviceGammaRamp(dc, actual) && !memcmp(actual, ramp, sizeof(ramp)));
    for (int color = 0; color < 3; ++color)
        for (int i = 0; i < 256; ++i) ramp[color][i] = (WORD)(257 * i);
    CHECK(SetDeviceGammaRamp(dc, ramp));
    CHECK(GetDeviceGammaRamp(dc, actual) && !memcmp(actual, ramp, sizeof(ramp)));
    CHECK(ReleaseDC(NULL, dc));
    puts("Win32 gamma: PASS");
    return 0;
}
