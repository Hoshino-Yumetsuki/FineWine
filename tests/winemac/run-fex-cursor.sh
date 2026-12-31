#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Usage: run-fex-cursor.sh /prepared/wsd /prepared/wine
# Compile just the policy, actual WSD handlers, and Wine request producers.
# No NSApplication, AppKit, Wine, WSD, event taps or real mouse operations.
set -eu
host=${1:?pass the prepared wsd directory}/wsd.m
wine=${2:?pass the prepared Wine tree}/dlls/wineobelisk.drv
here=$(cd -P "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/fex-cursor.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="$work/modules"

awk '/^static WsdWindow \*g_cursor_owner;/{p=1} /^static BOOL cursor_can_warp\(/{last=1}
     p{print} last && /^}$/{exit}' "$host" > "$work/policy.inc"
awk '/^#define NEED\(T\)/{print}
     /^  case WSD_(CURSOR_VISIBLE|CURSOR_CLIP|RELATIVE_MOUSE|CURSOR_WARP|CURSOR_SET):/{p=1}
     p{print} /^  }$/{p=0}' "$host" > "$work/requests.inc"
awk '/^- \(void\)motion:/{p=1} /^- \(void\)scrollWheel:/{p=0} p' "$host" > "$work/motion.inc"
awk '/^- \(void\)(windowDidBecomeKey|windowDidResignKey|checkStalled|frameShownAt|windowWillMiniaturize|windowDidMiniaturize):/{p=1}
     /^- \(BOOL\)shown /{p=1} p{print} /^}$/{p=0}' "$host" > "$work/window.inc"
grep -q 'NSTrackingMouseEnteredAndExited' "$host"
grep -q 'NSTrackingEnabledDuringMouseDrag' "$host"
if grep -Eq 'g_cursor_hide_wanted|\[NSCursor (hide|unhide)\]' "$host"; then
    echo 'Unexpected process-global cursor hide' >&2
    exit 1
fi
/usr/bin/clang -std=gnu17 -fobjc-arc -Wall -Werror -O2 -I "$work" -I "${host%/*}" \
    "$here/fex-cursor.m" -framework Foundation -o "$work/host"
"$work/host"

awk '/^#define NB_BUFFERS /{print}
     /^struct obelisk_(cursor|buffer|win)$/{p=1} p{print} /^};$/{p=0}' "$wine/obelisk.c" > "$work/types.inc"
awk '/^static UINT win_id\(/{print}
     /^static struct obelisk_win \*(get_win|alloc_win)\(/{p=1}
     /^static void (destroy_win|warp_after_relative|OBELISK_SetCursor)\(/{p=1}
     /^static BOOL (update_relative_mouse|warp_cursor|OBELISK_SetCursorPos|OBELISK_ClipCursor)\(/{p=1}
     p{print} /^}$/{p=0}' "$wine/obelisk.c" > "$work/driver.inc"
/usr/bin/clang -std=gnu17 -Wall -Werror -O2 -I "$work" -I "$wine" \
    "$here/fex-cursor-bindings.c" -o "$work/guest"
"$work/guest"
