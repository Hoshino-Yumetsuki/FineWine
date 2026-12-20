#!/usr/bin/env bash
# Run just the vkd3d-proton disk-cache check, on KosmicKrisp and without a game.
# Usage: bash tests/runtime/vkd3d-shader-cache.sh RUNTIME TEST_PREFIX MINGW [VKD3D_DLL_PATH]
# TEST_PREFIX must be an inactive test prefix. The probe runs only in a clone.
set -euo pipefail

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
  echo "usage: bash $0 RUNTIME TEST_PREFIX MINGW [VKD3D_DLL_PATH]" >&2
  exit 2
fi
RT="$(cd "$1" && pwd)"
PREFIX="$(cd "$2" && pwd)"
MINGW="$(cd "$3" && pwd)"
DLLS="$(cd "${4:-$RT/lib/vkd3d-proton}" && pwd)"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$REPO/build"
WORK="$(mktemp -d "$REPO/build/vkd3d-cache-test.XXXXXX")"
/bin/cp -cR "$PREFIX" "$WORK/pfx"
mkdir -p "$WORK/home" "$WORK/tmp" "$WORK/ascii" "$WORK/中文 着色器"
cd "$WORK"

run() {
  /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$WORK/home" TMPDIR="$WORK/tmp/" \
    XDG_CACHE_HOME="$WORK/home/.cache" WINEPREFIX="$WORK/pfx" WINEDEBUG=-all "$@"
}
cleanup() {
  local status=$?
  run "$RT/bin/wineserver" -k 2>/dev/null || :
  run "$RT/bin/wineserver" -w 2>/dev/null || :
  if [ "$status" = 0 ]; then
    rm -rf "$WORK"
  else
    printf 'Probe logs and caches: %s\n' "$WORK" >&2
  fi
}
trap cleanup EXIT

exe='cache-probe-游戏.exe'
"$MINGW/bin/x86_64-w64-mingw32-clang" -O1 "$REPO/tests/runtime/d3d12-dxil-draw.c" \
  -o "$exe" -ld3d12 -ldxgi -ldxguid -luuid
archive="vkd3d-proton.$exe.cache"
unicode="$WORK/中文 着色器"
windows="Z:$(printf '%s' "$unicode" | tr / '\\')"

probe() {
  local label="$1" cache="$2"
  run FINEWINE_GAME_PRESENCE=0 FINEWINE_VULKAN_DRIVER=kosmickrisp WINEDLLPATH="$DLLS" \
    VKD3D_DEBUG=info VKD3D_SHADER_CACHE_PATH="$cache" FW_KK_PIPELINE_ARCHIVE_DIR=0 \
    /usr/bin/perl -e 'alarm 45; exec @ARGV or die $!' "$RT/bin/wine" "$WORK/$exe" \
    >"$label.log" 2>&1 </dev/null
  grep -aq 'finewine: Vulkan driver: KosmicKrisp' "$label.log"
  grep -aq 'vkd3d-proton - build:' "$label.log"
  grep -aq '^d3d12-dxil-draw: ok' "$label.log"
}

# Check the host spelling of both the directory and executable, then reopen the
# same cache through Wine's Z: spelling. The first startup promotes .write.
probe cold "$unicode"
test -s "$unicode/$archive.write"
probe reopen "$windows"
grep -aq 'Promoting write cache to read cache' reopen.log
grep -aq 'Parsing stream archive took' reopen.log
test -s "$unicode/$archive"
test ! -e "$unicode/$archive.write"

# Feed back the actual write archive to exercise the merge path. Duplicate
# entries must not grow the read archive or leave either temporary file behind.
cp "$unicode/$archive" "$unicode/$archive.write"
size=$(stat -f %z "$unicode/$archive")
probe merge "$windows"
grep -aEq 'Done merging shader caches, existing entries: [1-9][0-9]*, new entries: 0\.' merge.log
grep -aq 'Successfully replaced shader cache with merged cache' merge.log
grep -aq 'Parsing stream archive took' merge.log
test "$(stat -f %z "$unicode/$archive")" = "$size"
test ! -e "$unicode/$archive.write"
test ! -e "$unicode/$archive.merge"

# ASCII paths remain usable. A value of 0 disables the entire disk cache,
# including the working-directory fallback even though the same PSOs run.
probe ascii "$WORK/ascii"
test -s "$WORK/ascii/$archive.write"
probe disabled 0
grep -aq 'Shader cache is explicitly disabled' disabled.log
if grep -aq 'Attempting to load disk cache' disabled.log ||
   compgen -G 'vkd3d-proton*.cache*' >/dev/null; then
  echo 'vkd3d-shader-cache: cache active despite VKD3D_SHADER_CACHE_PATH=0' >&2
  exit 1
fi

echo 'vkd3d-shader-cache: Unicode write, reopen, merge and reload; ASCII write; disabled: ok'
