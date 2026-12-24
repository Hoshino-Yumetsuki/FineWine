#!/usr/bin/env bash
# Count ordinary submit/feedback locks and test idle wakeups without a driver build.
# Usage: bash tests/kosmickrisp/queue-idle.sh <patched-mesa> [--baseline]
# Use --baseline for patch 0066. Extract the real queue operations, compile
# against Mesa's atomics, then run the pthread test in TMPDIR (default /tmp).
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ( $# == 2 && $2 != --baseline ) ]]; then
    printf 'usage: %s <patched-mesa> [--baseline]\n' "$0" >&2
    exit 2
fi
mesa=$1
shift
tmp=$(mktemp -d "${TMPDIR:-/tmp}/kk-idle.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

awk '
/^kk_queue_wait_for_idle\(/ { print "void"; function_body = 1 }
/^(kk_queue_work_done_locked|commit_callback)\(/ { print "static void"; function_body = 1 }
function_body { print; if (/^}/) function_body = 0 }
/} else if \(kk_cmd_buffer_has_work\(cmd_buffer\)\) {/ {
    print "static void submit(struct kk_queue *queue) {"
    ordinary = 1; next
}
ordinary && /kk_queue_commit\(/ { print "}"; ordinary = 0 }
ordinary { print }
' "$mesa/src/kosmickrisp/vulkan/kk_queue.c" > "$tmp/queue.inc"

cc -std=c11 -O2 -Wall -Werror -pthread -DUSE_GCC_ATOMIC_BUILTINS \
    -I"$tmp" -I"$mesa/src" -I"$mesa/include" "$(dirname "$0")/queue-idle.c" \
    -o "$tmp/queue-idle"
"$tmp/queue-idle" "$@"
