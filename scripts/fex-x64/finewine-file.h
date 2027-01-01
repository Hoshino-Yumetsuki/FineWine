/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Panel model shared with 0056. The staged filepanel.h is the original
 * header, not a second declaration of the filters or request layout.
 */
#ifndef FINEWINE_FILE_H
#define FINEWINE_FILE_H
#include <stdint.h>
#include "filepanel.h"
#define FW_WSD_CAP_FILE 0x8u
#define FW_WSD_FILE_BEGIN 0x46570040u /* fw_file + macdrv_file_panel_request, inline strings */
#define FW_WSD_FILE_END   0x46570041u /* fw_file */
#define FW_WSD_FILE_EVENT 0x46570042u /* fw_file_event + optional UTF-8 paths */
#define FW_FILE_FAILED    0u  /* cannot display, Wine may fall back */
#define FW_FILE_SHOWN     1u
#define FW_FILE_CANCELLED 2u
#define FW_FILE_CHOSEN    3u
#define FW_FILE_ROOT "/home/user/prefix/drive_c"
#define FW_FILE_DOWNLOADS FW_FILE_ROOT "/users/user/Downloads"
#define FW_FILE_TIMEOUT_MS 3000u
struct fw_file { uint64_t token; };
/* Paths are absolute GUEST Unix paths, each terminated by NUL, followed by
 * one additional NUL. Only CHOSEN carries a zero-based filter and paths. */
struct fw_file_event { uint64_t token; uint32_t status, filter; };
_Static_assert(sizeof(struct fw_file_event) == 16, "file panel response ABI");
_Static_assert(sizeof(struct macdrv_file_panel_request) == 48, "file panel request ABI");
#endif
