#!/usr/bin/env bash
# build-steamcheck.sh <llvm-mingw> <out dir>: steamcheck64.exe and steamcheck32.exe (test/steamcheck.c).
set -euo pipefail
T="${1:?llvm-mingw}"; OUT="${2:?out dir}"; HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$OUT"
"$T/bin/x86_64-w64-mingw32-clang" -O2 -Wall -o "$OUT/steamcheck64.exe" "$HERE/steamcheck.c" -ladvapi32 -s
"$T/bin/i686-w64-mingw32-clang" -O2 -Wall -o "$OUT/steamcheck32.exe" "$HERE/steamcheck.c" -ladvapi32 -s
ls -l "$OUT"
