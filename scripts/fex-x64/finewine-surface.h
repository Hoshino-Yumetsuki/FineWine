/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private extension to wsd_protocol.h. A slot is meaningful only on its
 * owner's socket. A fresh cookie names one generation of a Wine root HWND.
 * Buffer IDs and acknowledgements always belong to the presenting socket.
 */
#ifndef FINEWINE_SURFACE_H
#define FINEWINE_SURFACE_H

/* Negotiated v1 tail of SET_FRAME / EV_FRAME. A per-connection sequence
 * names the most recent SET_FRAME already processed by this window. Older
 * peers use the unchanged 24-byte message in both directions. */
#define FW_WSD_CAP_FRAME_ORDER 0x2000u
struct fw_frame_order { uint64_t serial; };
_Static_assert(sizeof(struct fw_frame_order) == 8, "frame order ABI");

/* Private high bits of wsd_window_create.style / WSD_WINDOW_SET_STYLE.
 * The low WSD_STYLE_* bits and all on-wire structure sizes are unchanged.
 * Layered GDI buffers are premultiplied BGRA. Opacity scales the entire
 * window, including any child presentation plane, exactly once. */
#define FW_WSD_APPWINDOW     (1u << 7)  /* keep a separate switcher entry */
#define FW_WSD_LAYERED       (1u << 8)
#define FW_WSD_SRC_ALPHA     (1u << 9)  /* 0192: validated AC_SRC_ALPHA */
#define FW_WSD_COLOR_KEY     (1u << 10) /* GDI plane only */
#define FW_WSD_ALPHA_SHIFT   16
#define FW_WSD_ALPHA_MASK    (0xffu << FW_WSD_ALPHA_SHIFT)

/* PASTE_IMPORTED echoes only the successfully imported key's uint64_t time_ns. */
enum { FW_WSD_EXPORT = 0x46570001, FW_WSD_CHILD, FW_WSD_OWNER, FW_WSD_PASTE_IMPORTED };
enum { FW_CHILD_PRESENT = 1, FW_CHILD_LAYOUT, FW_CHILD_DETACH };

struct fw_surface {
    uint64_t cookie;
    uint32_t root, slot;
};

/* The popup belongs to the sending connection. Only an exported owner
 * generation may be attached; an empty target explicitly unlinks it. */
struct fw_owner {
    struct fw_surface target;
    uint32_t window_id, reserved;
};

struct fw_child {
    struct fw_surface target;
    struct wsd_present_region region; /* window_id is the full child HWND, never a slot */
    uint32_t op, visible;
};

_Static_assert(sizeof(struct fw_surface) == 16, "surface identity ABI");
_Static_assert(sizeof(struct fw_owner) == 24, "window owner ABI");
_Static_assert(sizeof(struct fw_child) == 64, "child plane ABI");
#endif
