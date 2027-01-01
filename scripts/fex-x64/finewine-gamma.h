/* SPDX-License-Identifier: LGPL-2.1-or-later
 * One Win32 gamma ramp per display connection. No pointers, handles or host display ID.
 * The check in win32u/dc.c precedes the driver callback. An identity table resets it. */
#ifndef FINEWINE_GAMMA_H
#define FINEWINE_GAMMA_H
#include <stdint.h>

#define FW_WSD_CAP_GAMMA 0x1000u
#define FW_WSD_GAMMA 0x465700d0u
struct fw_gamma { uint16_t channel[3][256]; };
_Static_assert(sizeof(struct fw_gamma) == 1536, "gamma table ABI");

#endif
