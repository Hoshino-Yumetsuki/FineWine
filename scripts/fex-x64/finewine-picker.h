/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private WSD extension for the RGB subset of Wine 0109. No pointers,
 * descriptors, strings or palette buffers cross the display connection.
 */
#ifndef FINEWINE_PICKER_H
#define FINEWINE_PICKER_H
#include <stdint.h>

#define FW_WSD_CAP_COLOR   0x10u
#define FW_WSD_COLOR_BEGIN 0x46570050u /* fw_color_request */
#define FW_WSD_COLOR_END   0x46570051u /* fw_color_key; idempotent, no reply */
#define FW_WSD_COLOR_EVENT 0x46570052u /* fw_color_event */
#define FW_COLOR_TIMEOUT_MS 3000u      /* presentation only, not the user's choice */

#define FW_COLOR_FAILED    0u /* refused before presentation; try the Wine dialog */
#define FW_COLOR_SHOWN     1u
#define FW_COLOR_CANCELLED 2u
#define FW_COLOR_CHOSEN    3u /* only after SHOWN and explicit OK */

struct fw_color_key { uint64_t token; };
struct fw_color_request {
    uint64_t token; /* fresh, nonzero, scoped to this connection */
    uint32_t owner, color; /* root HWND or zero; opaque sRGB COLORREF 0x00bbggrr */
};
struct fw_color_event {
    uint64_t token;
    uint32_t status, color; /* color is zero unless CHOSEN */
};
_Static_assert(sizeof(struct fw_color_key) == 8, "color key ABI");
_Static_assert(sizeof(struct fw_color_request) == 16, "color request ABI");
_Static_assert(sizeof(struct fw_color_event) == 16, "color event ABI");
#endif
