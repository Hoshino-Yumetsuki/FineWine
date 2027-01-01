/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private WSD extension: one complete ITaskbarList3 progress snapshot for
 * an exported root HWND on this connection. No reply or descriptors.
 */
#ifndef FINEWINE_DOCK_H
#define FINEWINE_DOCK_H
#include <stdint.h>

#define FW_WSD_CAP_DOCK      0x20u
#define FW_WSD_DOCK_PROGRESS 0x46570060u

struct fw_dock_progress {
    uint32_t owner; /* full Wine HWND (including generation), not a WSD slot */
    uint32_t state; /* raw TBPFLAG: none 0, indeterminate 1, normal 2, error 4, paused 8 */
    uint32_t value; /* 0..10000 */
};
_Static_assert(sizeof(struct fw_dock_progress) == 12, "Dock progress ABI");
#endif
