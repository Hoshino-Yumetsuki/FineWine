/* SPDX-License-Identifier: LGPL-2.1-or-later
 * FineWine progress panels: private extension to wsd_protocol.h. Normal
 * little-endian WSD frames, no descriptors. Both sides include this file.
 */
#ifndef FINEWINE_PROGRESS_H
#define FINEWINE_PROGRESS_H

#include <stdint.h>

/* Bit in the optional uint32_t immediately after wsd_hello_reply. */
#define FW_WSD_CAP_PROGRESS 0x2u
#define FW_PROGRESS_TIMEOUT_MS 1500u

enum {
    FW_WSD_PROGRESS_BEGIN  = 0x46570020, /* fw_progress + macdrv_progress_request + strings */
    FW_WSD_PROGRESS_UPDATE = 0x46570021, /* same; never creates a panel */
    FW_WSD_PROGRESS_END    = 0x46570022, /* fw_progress only, idempotent, no reply */
    FW_WSD_PROGRESS_EVENT  = 0x46570023  /* server to client: fw_progress_event */
};

/* Identity is (connection, nonzero token), never a window slot. BEGIN
 * allocates a fresh token. END and disconnect dispose of pending and visible
 * panels; queued updates and events for a disposed token are ignored. */
struct fw_progress {
    uint64_t token;
};

/* SHOWN acknowledges BEGIN only after presentation. FAILED signals refusal
 * or unexpected loss. CANCELLED is a single button press, not an END. Close
 * on failed delivery. The client sends END even if BEGIN timed out. */
enum { FW_PROGRESS_FAILED = 0, FW_PROGRESS_SHOWN = 1, FW_PROGRESS_CANCELLED = 2 };
struct fw_progress_event {
    uint64_t token;
    uint32_t status, reserved; /* reserved must be zero */
};

/* Runtime 0130 layout. size == wsd_hdr.len - sizeof(struct fw_progress).
 * A string is absent (0; unchanged on UPDATE), or an even byte offset >= 48
 * from this request to a NUL-terminated UTF-16LE string wholly within size.
 * owner is an advisory Wine HWND (0 for wineboot). No inline icon pixels. */
#define MACDRV_PROGRESS_INDETERMINATE 0x0001u
#define MACDRV_PROGRESS_CANCEL        0x0002u
#define MACDRV_PROGRESS_FINEWINE_ICON 0x0004u
#define MACDRV_PROGRESS_HIDDEN        0x0008u

struct macdrv_progress_request {
    uint32_t size, owner, flags;
    uint32_t title, text, detail, cancel;
    uint32_t value, max;
    uint32_t icon_width, icon_height, icon_bits; /* all zero */
};

_Static_assert(sizeof(struct fw_progress) == 8, "progress identity ABI");
_Static_assert(sizeof(struct fw_progress_event) == 16, "progress event ABI");
_Static_assert(sizeof(struct macdrv_progress_request) == 48, "progress request ABI");
#endif
