/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD extensions. No process handles or Mac object pointers cross the socket.
 * A root is identified by the exact cookie/slot/HWND on its own connection. */
#ifndef FINEWINE_SHELL_H
#define FINEWINE_SHELL_H
#include <stdint.h>
#define FW_WSD_CAP_SHELL       0x200u
#define FW_WSD_CAP_LIVE        0x400u
#define FW_WSD_BADGE           0x465700a0u /* one fd, same BGRA contract as the tray */
#define FW_WSD_BADGE_CLEAR     0x465700a1u
#define FW_WSD_BALLOON         0x465700a2u
#define FW_WSD_BALLOON_EVENT   0x465700a3u
#define FW_WSD_LIVE            0x465700b0u
#define FW_WSD_LIVE_RECEIPT    0x465700b1u
#define FW_LIVE_LIMIT          256u
#define FW_BALLOON_SHOWN       1u
#define FW_BALLOON_CLICK       2u
struct fw_badge {
    uint64_t cookie;
    uint32_t owner, slot, width, height;
};
struct fw_balloon {
    uint64_t token;
    uint32_t sound, reserved;
    uint16_t title[64], body[256];
};
struct fw_balloon_event { uint64_t token; uint32_t action, reserved; };
/* Byte-for-byte runtime 0110 macdrv_live_control_params. */
struct fw_live_data {
    uint32_t hwnd, kind, state;
    int32_t value, low, high;
    uint32_t ticks;
    uint16_t title[128];
};
struct fw_live {
    uint64_t serial, cookie;
    uint32_t owner, slot;
    int32_t x, y, width, height;
    struct fw_live_data control;
    uint32_t reserved;
};
struct fw_live_receipt { uint64_t serial, accepted; };
_Static_assert(sizeof(struct fw_badge) == 24, "Dock badge ABI");
_Static_assert(sizeof(struct fw_balloon) == 656, "notification ABI");
_Static_assert(sizeof(struct fw_balloon_event) == 16, "notification event ABI");
_Static_assert(sizeof(struct fw_live_data) == 284, "0110 control ABI");
_Static_assert(sizeof(struct fw_live) == 328, "live control ABI");
_Static_assert(sizeof(struct fw_live_receipt) == 16, "live control receipt ABI");
#endif
