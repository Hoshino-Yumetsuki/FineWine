/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen AppKit parts. Only dimensions and appearance cross the socket;
 * Wine owns the DIB, text, focus, hit testing and the per-process cache. */
#ifndef FINEWINE_CONTROL_H
#define FINEWINE_CONTROL_H
#include <stdint.h>

#define FW_WSD_CAP_CONTROL 0x80u
#define FW_WSD_DRAW_CONTROL 0x46570080u
#define FW_WSD_CONTROL_PIXELS 0x46570081u
#define FW_CONTROL_MAX_BYTES (2u * 1024u * 1024u)

struct fw_control_request {
    uint64_t token;
    uint32_t width, height, kind, state, scale, reserved;
};
/* Contiguous premultiplied BGRA rows from the top. Zero total rejects a request. */
struct fw_control_part { uint64_t token; uint32_t offset, total; };
_Static_assert(sizeof(struct fw_control_request) == 32, "control request ABI");
_Static_assert(sizeof(struct fw_control_part) == 16, "control reply ABI");

static inline uint32_t fw_control_size(const struct fw_control_request *r)
{
    if (!r->width || !r->height || r->width > 4096 || r->height > 4096 ||
        r->width * r->height > FW_CONTROL_MAX_BYTES / 4 || !r->kind || r->kind > 20 ||
        (r->state & ~0x6f1ffu) || r->scale < 50 || r->scale > 800 || r->reserved) return 0;
    return r->width * r->height * 4;
}
#endif
