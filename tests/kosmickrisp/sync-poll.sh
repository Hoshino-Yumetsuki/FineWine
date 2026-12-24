#!/bin/sh
# Run the CPU regression, optionally followed by a real Metal A/B benchmark.
# Usage: tests/kosmickrisp/sync-poll.sh /path/to/patched/mesa [--metal]
# Extract kk_timeline_wait; reverse 0069 only on a private copy for the A/B.
# CC selects the compiler. TMPDIR selects the temporary work directory.
set -eu
here=$(dirname "$0")
kk=${1:?expected a patched Mesa tree}/src/kosmickrisp
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

extract_wait() {
    awk '
    /^kk_timeline_wait\(/ { print prev; copy=1 }
    copy { print; if (/^}/) { done=1; exit } }
    { prev=$0 }
    END { if (!done) exit 1 }
    ' "$1"
}

extract_wait "$kk/vulkan/kk_sync.c" > "$work/after.inc"
"${CC:-cc}" -std=c11 -Wall -Werror -I"$work" -I"$kk/bridge" \
    "$here/sync-poll.c" -o "$work/test"
"$work/test"
case ${2:-} in
    '') exit 0 ;;
    --metal) ;;
    *) printf 'unknown option: %s\n' "$2" >&2; exit 2 ;;
esac

cp "$kk/vulkan/kk_sync.c" "$work/kk_sync.c"
patch -s -f -R -d "$work" -p4 < "$here/../../patches/kosmickrisp/0069-kk-poll-pending-events-after-the-deadline.patch"
extract_wait "$work/kk_sync.c" > "$work/before.inc"
"${CC:-cc}" -O2 -Wall -Werror -I"$work" -I"$kk/bridge" -x objective-c \
    "$here/sync-poll.c" "$kk/bridge/mtl_sync.m" -framework Metal -framework Foundation \
    -o "$work/metal"
"$work/metal"
