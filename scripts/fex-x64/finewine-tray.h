/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Explorer owns the HWND and callback. WSD only sees connection-local tokens,
 * optional top-down straight BGRA in one fd and a bounded UTF-16 tooltip. */
#ifndef FINEWINE_TRAY_H
#define FINEWINE_TRAY_H
#include <stdint.h>

#define FW_WSD_CAP_TRAY     0x40u
#define FW_WSD_TRAY_UPDATE  0x46570070u
#define FW_WSD_TRAY_IMAGE   0x46570071u /* update with one descriptor */
#define FW_WSD_TRAY_REMOVE  0x46570072u /* uint64_t token */
#define FW_WSD_TRAY_RECEIPT 0x46570073u /* only on add */
#define FW_WSD_TRAY_BUTTON  0x46570074u
#define FW_TRAY_LIMIT       32u
#define FW_TRAY_ADD         1u
#define FW_TRAY_HIDDEN      2u
#define FW_TRAY_TIP         4u
#define FW_TRAY_CLEAR       8u
struct fw_tray_update {
    uint64_t token;
    uint32_t flags, width, height, tip_len;
    uint16_t tip[128];
};
struct fw_tray_receipt { uint64_t token, accepted; };
struct fw_tray_button {
    uint64_t token;
    int32_t x, y; /* signed guest desktop pixels */
    uint32_t button, down, clicks, reserved;
};
_Static_assert(sizeof(struct fw_tray_update) == 280, "tray update ABI");
_Static_assert(sizeof(struct fw_tray_receipt) == 16, "tray receipt ABI");
_Static_assert(sizeof(struct fw_tray_button) == 32, "tray button ABI");
#endif
