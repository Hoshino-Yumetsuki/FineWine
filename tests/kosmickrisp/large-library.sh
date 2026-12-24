#!/usr/bin/env bash
# Run with the patched Mesa source tree. Uses only synthetic kernels.
set -euo pipefail
mesa=${1:?usage: large-library.sh patched-mesa-source}
kk=$mesa/src/kosmickrisp
work=$(mktemp -d "${TMPDIR:-/tmp}/kk-libs.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/tmp"
flags=()
if [[ -n ${SANITIZE:-} ]]; then flags+=("-fsanitize=$SANITIZE"); fi
clang -O2 -Wall -Werror -fblocks -DFW_SLOW_METAL_NS=1 ${flags[@]+"${flags[@]}"} \
  -I"$kk/bridge" -I"$mesa/src" -I"$mesa/include" -I"$kk" \
  "$(dirname "$0")/large-library.m" "$kk/bridge/mtl_compiler.m" \
  -framework Metal -framework Foundation -lz -o "$work/test"
for mode in 0 1; do
  env -i HOME="$work/home" TMPDIR="$work/tmp/" FW_KK_COMPILE_STATS=1 FW_KK_HOT_CACHE="$mode" \
    FW_KK_PIPELINE_ARCHIVE_DIR="$work/archive" "$work/test" 2>"$work/log" || {
    cat "$work/log" >&2
    exit 1
  }
  grep -q 'stage=library ok=1 .*history=unseen .*source_bytes=524288' "$work/log"
  grep -q 'stage=library ok=1 .*history=library .*source_bytes=524288' "$work/log"
  python3 -I - "$work/log" <<'PY'
import re, sys
with open(sys.argv[1]) as log:
    calls = [line for line in log if 'FineWine slow Metal:' in line]
assert calls
for line in calls:
    start, end = map(int, re.search(r'uptime_us=(\d+)/(\d+)', line).groups())
    before, continuous, after = map(int, re.search(r'clock_us=(\d+)/(\d+)/(\d+)', line).groups())
    assert 0 < start <= end <= before <= after and continuous >= before
PY
done
