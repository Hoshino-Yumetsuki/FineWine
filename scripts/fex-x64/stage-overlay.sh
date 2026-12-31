#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Stage the same Cocoa translation unit as winemac, without a Wine checkout.
# The caller stages FineWineShaderIPC.h and applies the WSD host patches.
set -euo pipefail
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
export LC_ALL=C
repo=$(cd -P -- "$(dirname -- "$0")/../.." && pwd)
wsd=$(cd -P -- "${1:?provide the exported wsd directory}" && pwd)
[[ -f "$wsd/wsd.m" ]] || { echo 'stage-overlay: expected wsd.m' >&2; exit 1; }
work=$(mktemp -d "$wsd/.overlay.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

# Keep git apply inside this scratch directory even in a nested build tree.
/usr/bin/git -C "$work" init -q --template=
source_file=dlls/winemac.drv/cocoa_shaderoverlay.m
# 0098, 0117, 0173, 0293 and any later edits, in patch_series order.
/usr/bin/grep -lF "+++ b/$source_file" "$repo"/patches/runtime/*.patch |
while IFS= read -r patch; do
    /usr/bin/git -C "$work" apply --include="$source_file" "$patch"
done
cp "$repo/runtime-extras/mac-host/FineWineShaderOverlay.h" "$work/"
mv -f "$work/$source_file" "$wsd/FineWineShaderOverlay.inc"
mv -f "$work/FineWineShaderOverlay.h" "$wsd/FineWineShaderOverlay.h"
