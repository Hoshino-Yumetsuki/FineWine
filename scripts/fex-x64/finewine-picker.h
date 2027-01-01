/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private WSD extension for the supported Wine 0109 pickers. No pointers,
 * descriptors, unbounded strings or palette buffers cross the display connection.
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

/* Versions are negotiated independently: never send a font to an RGB-only host.
 * Both calls use the same state machine but have separate token namespaces. */
#define FW_WSD_CAP_FONT   0x100u
#define FW_WSD_FONT_BEGIN 0x46570090u /* fw_font_request */
#define FW_WSD_FONT_END   0x46570091u /* fw_color_key; idempotent, no reply */
#define FW_WSD_FONT_EVENT 0x46570092u /* fw_font_event */
#define FW_FONT_TIMEOUT_MS FW_COLOR_TIMEOUT_MS
#define FW_FONT_FAILED     FW_COLOR_FAILED
#define FW_FONT_SHOWN      FW_COLOR_SHOWN
#define FW_FONT_CANCELLED  FW_COLOR_CANCELLED
#define FW_FONT_CHOSEN     FW_COLOR_CHOSEN

struct fw_font_value {
    uint32_t size, weight, italic; /* tenths of a point, Windows weight, 0 or 1 */
    uint16_t face[32]; /* NUL-terminated UTF-16; empty for the default request */
};
struct fw_font_request {
    uint64_t token;
    uint32_t owner, min_size, max_size; /* whole points; 0/0 if unconstrained */
    struct fw_font_value font;
};
struct fw_font_event {
    uint64_t token;
    uint32_t status;
    struct fw_font_value font; /* zero unless CHOSEN */
};
_Static_assert(sizeof(struct fw_font_value) == 76, "font value ABI");
_Static_assert(sizeof(struct fw_font_request) == 96, "font request ABI");
_Static_assert(sizeof(struct fw_font_event) == 88, "font event ABI");
#endif
