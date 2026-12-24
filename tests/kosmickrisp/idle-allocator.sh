#!/bin/sh
# Run the actual pressure admission and free-stack sweep with a stalled
# disposal on libdispatch. No memory pressure, display or driver required.
set -eu
src=${1:?expected patched Mesa source directory}/src/kosmickrisp/vulkan
tmp=$(mktemp -d)
trap 'rm -f "$tmp/trim.inc" "$tmp/trim"; rmdir "$tmp"' EXIT
awk '
/^struct kk_trim_job \{/ { copy=1; jobs++ }
/^kk_cmd_pool_(finish_trim|defer_release|sweep_allocators|get_allocator)\(/ ||
/^kk_set_drawable_present_duration\(/ { print prev; copy=1; n++ }
copy { print; if (/^}/) copy=0 }
{ prev=$0 }
END { if (copy || jobs != 1 || n != 5) exit 1 }
' "$src/kk_wsi.c" "$src/kk_cmd_pool.c" > "$tmp/trim.inc"
${CC:-cc} -std=c11 -Wall -Werror -fsanitize="${SANITIZE:-address,undefined}" \
    -I"$tmp" "$(dirname "$0")/idle-allocator.c" -o "$tmp/trim"
"$tmp/trim"
