/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Only run in the disposable x64 fixture with the paired synthetic device. */
#include <windows.h>
#include <xinput.h>
#include <stdio.h>

int main(void)
{
    XINPUT_STATE state = {0};
    XINPUT_VIBRATION vibration = {.wLeftMotorSpeed=0x9300, .wRightMotorSpeed=0x5500};
    DWORD status = ERROR_DEVICE_NOT_CONNECTED;
    for (int i = 0; i < 100; ++i)
    {
        status = XInputGetState(0, &state);
        if (!status && state.Gamepad.bLeftTrigger == 0x44 && state.Gamepad.bRightTrigger == 0x82)
        {
            status = XInputSetState(0, &vibration);
            if (status) return 3;
            /* XInput sends output reports on a separate thread. */
            Sleep(300);
            puts("PASS XInput sample LT=68 RT=130 and vibration queued");
            return 0;
        }
        Sleep(100);
    }
    fprintf(stderr, "XInput timeout: result=%lu lt=%u rt=%u\n", status,
            state.Gamepad.bLeftTrigger, state.Gamepad.bRightTrigger);
    return 2;
}
