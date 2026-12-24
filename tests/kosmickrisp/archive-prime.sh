#!/usr/bin/env bash
# Run with the patched Mesa source tree; no game data or shader cache required.
set -euo pipefail
mesa=${1:?usage: archive-prime.sh patched-mesa-source}
kk=$mesa/src/kosmickrisp
work=$(mktemp -d "${TMPDIR:-/tmp}/kk-prime.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/tmp"
# Lower only the test logger's threshold. Do not assume how fast the GPU is.
clang -O2 -Wall -Werror -fblocks -DFW_SLOW_METAL_NS=1 \
  -I"$kk/bridge" -I"$mesa/src" -I"$mesa/include" -I"$kk" \
  "$(dirname "$0")/pipeline-archive.m" "$kk/bridge/mtl_compiler.m" \
  -framework Metal -framework Foundation -lz -o "$work/archive"
run() {
  env -i HOME="$work/home" TMPDIR="$work/tmp/" FW_KK_COMPILE_STATS="$1" \
    FW_KK_PRIME_ARCHIVES="$2" "$work/archive" "$3" "$work/$4" 0 2>"$work/$4.log" || {
    cat "$work/$4.log" >&2
    exit 1
  }
}
run 0 1 seed seed
if grep -Eq 'FineWine (archive prime|slow Metal):' "$work/seed.log"; then exit 1; fi
for mode in 0 1; do
  cp -R "$work/seed" "$work/run$mode"
  run 1 "$mode" prime "run$mode"
  log="$work/run$mode.log"
  # Two prime requests, one non-capturing lookup at most. The GPU readback
  # and absence of extra archive writes are checked by pipeline-archive.m.
  test "$(grep -c 'FineWine archive prime:' "$log" || :)" -eq "$mode"
  if test "$mode" = 1; then grep -q 'archive prime: .*archives=1 ok=1' "$log"; fi
  grep -q 'stage=archive ok=1 .*candidate=1' "$log"
  grep -q 'stage=render ok=1 .*history=functions candidate=0' "$log"
  grep -q 'stage=compute ok=1 .*history=unseen candidate=0' "$log"
  awk '/FineWine slow Metal:/ {
    for (i = 1; i <= NF; i++) if ($i ~ /^uptime_us=/) {
      split($i, t, "[=/]"); if (t[2] + 0 <= 0 || t[3] + 0 < t[2] + 0) exit 1; n++
    }
  } END { if (!n) exit 1 }' "$log"
done
printf 'archive prime: once, clean replay, changed format, new kernel and timing: ok\n'
