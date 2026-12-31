#!/bin/sh
# Usage: tests/kosmickrisp/run-submit-reuse.sh /path/to/patched/mesa
set -eu
src=${1:?expected patched Mesa source directory}/src
kk=$src/kosmickrisp/vulkan
work=$(mktemp -d)
trap 'rm -f "$work/submit.inc" "$work/test"; rmdir "$work"' EXIT
awk '
/^#define KK_(CMD_POOL_BO_(BASE|MAX)|DEVICE_BO_EXTRA) / { print }
/^kk_cmd_pool_(cache_bo|unlink_bo|destroy_bos|alloc_bo|free_bo_list|sweep_uploads)\(/ ||
/^kk_device_((add|remove)_(heap|buffer)_(to|from)_residency_set|make_resources_resident)\(/ { print prev; copy=1; count++ }
copy { print; if (/^}/) copy=0 }
{ prev=$0 }
END { if (count != 11 || copy) exit 1 }
' "$kk/kk_cmd_pool.h" "$kk/kk_cmd_pool.c" "$kk/kk_device.c" > "$work/submit.inc"
${CC:-cc} -std=c11 -pthread -Wall -Werror -fsanitize=address,undefined \
  -I"$work" -I"$src" -I"$src/../include" "$(dirname "$0")/submit-reuse.c" -o "$work/test"
"$work/test"
