/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private, opt-in v1 tail, not a change to wsd_protocol.h. The first HELLO
 * keeps its existing layout and size. Only after seeing CAP_MODES
 * may a client repeat HELLO with {CAP_QUERY, MODES_V1}. That reply (after
 * caps) and subsequent EV_DISPLAYs (after the base) carry a complete list
 * or no tail. Zero items / no tail discards any previous catalogue. */
#ifndef FINEWINE_MODES_H
#define FINEWINE_MODES_H

#define FW_WSD_CAP_MODES 0x4000u
#define FW_WSD_MODES_V1 0x46574d31u
#define FW_MODE_INTERLACED 1u
struct fw_mode { uint16_t width, height, hz, flags; }; /* 32 bpp, guest pixels */
struct fw_mode_list { uint32_t tag, count; };
#define FW_MODE_LIMIT ((WSD_MAX_PAYLOAD - sizeof(struct wsd_hello_reply) - sizeof(uint32_t) \
                        - sizeof(struct fw_mode_list)) / sizeof(struct fw_mode))
_Static_assert(sizeof(struct fw_mode) == 8 && sizeof(struct fw_mode_list) == 8, "mode list ABI");

#endif
