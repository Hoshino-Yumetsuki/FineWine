/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private extension to wsd_protocol.h. A slot is meaningful only on its
 * owner's socket. A fresh cookie names one generation of a Wine root HWND.
 * Buffer IDs and acknowledgements always belong to the presenting socket.
 */
#ifndef FINEWINE_SURFACE_H
#define FINEWINE_SURFACE_H

enum { FW_WSD_EXPORT = 0x46570001, FW_WSD_CHILD };
enum { FW_CHILD_PRESENT = 1, FW_CHILD_LAYOUT, FW_CHILD_DETACH };

struct fw_surface {
    uint64_t cookie;
    uint32_t root, slot;
};

struct fw_child {
    struct fw_surface target;
    struct wsd_present_region region; /* window_id is the full child HWND, never a slot */
    uint32_t op, visible;
};

_Static_assert(sizeof(struct fw_surface) == 16, "surface identity ABI");
_Static_assert(sizeof(struct fw_child) == 64, "child plane ABI");
#endif
