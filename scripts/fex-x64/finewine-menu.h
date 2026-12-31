/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private menu extension to WSD. No HWND, HMENU, item pointer, command id
 * or address supplied by a peer is ever executed. Actions select an ordinal
 * in the guest's own immutable snapshot on the originating connection. */
#ifndef FINEWINE_MENU_H
#define FINEWINE_MENU_H

#include <stdint.h>
#include "finewine-surface.h"

#define FW_WSD_CAP_MENU 1u
#define FW_WSD_CAP_QUERY 0x46574331u /* optional word following wsd_hello */
#define FW_MENU_MAX_ITEMS 4000u
#define FW_MENU_MAX_DEPTH 6u
/* OPEN and CLOSE use a per-open ticket so a late reply cannot populate a
 * second opening of the same menu in the very same bar snapshot. */
#define FW_MENU_ORDINAL_MASK 0xfffu
_Static_assert(FW_MENU_MAX_ITEMS <= FW_MENU_ORDINAL_MASK, "menu ordinal bits");
#define FW_MENU_MAX_BYTES (2u * 1024u * 1024u)

enum {
    FW_MENU_BAR = 0x46570010, FW_MENU_SUB, FW_MENU_POPUP, FW_MENU_END,
    FW_MENU_OPEN, FW_MENU_CLOSE, FW_MENU_COMMAND, FW_MENU_HIGHLIGHT, FW_MENU_DONE, FW_MENU_READY
};

/* BAR/SUB/POPUP: contiguous fragments. Only an entire tree is published.
 * The serial names a snapshot, not a reusable WSD slot. POPUP coordinates
 * are Wine desktop pixels; the host applies the same scale as input. */
struct fw_menu_part {
    struct fw_surface window;
    uint32_t serial, offset, bytes, count;
    uint32_t dpi, flags;
    int32_t x, y, left, top, right, bottom;
};

/* Depth-first. Each record is followed by label and shortcut UTF-16 units,
 * padding to four bytes, BGRA icon pixels and then its child records. */
struct fw_menu_item {
    uint32_t flags, children, text, shortcut, width, height;
};

/* OPEN: ticket | item within BAR. CLOSE: matching OPEN. COMMAND: 1-based ordinal
 * within BAR or SUB. HIGHLIGHT/DONE: ordinal within POPUP, zero for none.
 * READY: tracking started. Only the wait for this acknowledgement is bounded.
 * END: the guest dismissed the popup, including WM_CANCELMODE. */
struct fw_menu_action {
    struct fw_surface window;
    uint32_t serial, index;
};

_Static_assert(sizeof(struct fw_menu_part) == 64, "menu fragment ABI");
_Static_assert(sizeof(struct fw_menu_item) == 24, "menu item ABI");
_Static_assert(sizeof(struct fw_menu_action) == 24, "menu action ABI");
#endif
