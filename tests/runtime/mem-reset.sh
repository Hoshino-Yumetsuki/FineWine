#!/usr/bin/env bash
# mem-reset.sh — does MEM_RESET give memory back to macOS? (runtime patch 0168, mem-reset.c)
#
# Runs mem-reset.exe with FINEWINE_ZERO_PAGES=1, as FineWine does by default, and with 0. The
# footprint is read from outside: the call answers success even when it frees nothing.
# Prints one line per mode; exit status 0 only if both pass. Uses the caller's WINEPREFIX.
#
# Usage: tests/runtime/mem-reset.sh <runtime folder> <mem-reset.exe>
set -euo pipefail
[ $# = 2 ] && [ -x "$1/bin/wine" ] && [ -f "$2" ] || { echo "usage: $0 <runtime folder> <mem-reset.exe>" >&2; exit 2; }
[ -n "${WINEPREFIX:-}" ] || { echo "set WINEPREFIX" >&2; exit 2; }
WINE="$1/bin/wine"; EXE="$2"; failed=0
DIR="$(mktemp -d)"; pid=""; watch=""
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null || true; [ -z "$watch" ] || kill "$watch" 2>/dev/null || true; rm -rf "$DIR"' EXIT

footprint_mb(){  # of the process $1, in whole MB
  footprint -f bytes "$1" 2>/dev/null | sed -n 's/.*Footprint: \([0-9][0-9]*\) B.*/\1/p' | head -n 1 | awk '{ printf "%d", $1 / 1048576 }'
}

for zero in 1 0; do
  kept="$(FINEWINE_ZERO_PAGES=$zero "$WINE" "$EXE" </dev/null 2>/dev/null | tr -d '\r' | tail -n 1)" || true
  rm -f "$DIR/in" "$DIR/out"; mkfifo "$DIR/in" "$DIR/out"
  FINEWINE_ZERO_PAGES=$zero "$WINE" "$EXE" hold <"$DIR/in" >"$DIR/out" 2>/dev/null & pid=$!
  ( sleep 30; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 & watch=$!
  exec 3>"$DIR/in" 4<"$DIR/out"
  seen=""
  for stage in dirty reset rewritten; do
    read -r line <&4 || line=""
    [ "${line%$'\r'}" = "$stage" ] || break
    seen="$seen $(footprint_mb "$pid")"
    echo >&3
  done
  read -r held <&4 || held=""
  exec 3>&- 4<&-
  wait "$pid" 2>/dev/null || true; pid=""
  kill "$watch" 2>/dev/null || true; wait "$watch" 2>/dev/null || true; watch=""
  set -- $seen
  # 256 MB are written, so at least 200 must go with the reset and come back when written again
  if [ $# = 3 ] && [ $(($1 - $2)) -ge 200 ] && [ $(($3 - $2)) -ge 200 ] && [ "$kept" = "mem-reset: ok" ] \
     && [ "${held%$'\r'}" = "mem-reset: ok" ]; then
    echo "ok zero-pages=$zero: footprint $1 -> $2 -> $3 MB"
  else
    echo "FAILED zero-pages=$zero: footprint (written, reset, rewritten):${seen:- none}; program said '$kept', '${held%$'\r'}'"; failed=1
  fi
done
exit $failed
