/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Native alerts use the existing progress token/event framing. The payload
 * following fw_progress is the inline UTF-16 model from Wine patch 0103.
 */
#ifndef FINEWINE_ALERT_H
#define FINEWINE_ALERT_H
#include "finewine-progress.h"

#define FW_WSD_CAP_ALERT 0x4u
#define FW_WSD_ALERT_BEGIN 0x46570030u
#define FW_WSD_ALERT_END   0x46570031u
#define FW_WSD_ALERT_EVENT 0x46570032u
#define FW_ALERT_FAILED 0u
#define FW_ALERT_SHOWN 1u
#define FW_ALERT_ANSWERED 2u /* plus the zero-based index, in request order */

#define MACDRV_ALERT_MAX_BUTTONS 4
#define MACDRV_ALERT_ICON_NONE 0
#define MACDRV_ALERT_ICON_INFO 1
#define MACDRV_ALERT_ICON_WARNING 2
#define MACDRV_ALERT_ICON_STOP 3
#define MACDRV_ALERT_ICON_QUESTION 4
struct macdrv_alert_request {
    uint32_t size, owner, icon, title, text, button_count, cancel_button;
    uint32_t buttons[MACDRV_ALERT_MAX_BUTTONS];
};
_Static_assert(sizeof(struct macdrv_alert_request) == 44, "alert request ABI");
#endif
