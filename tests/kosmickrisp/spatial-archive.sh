#!/usr/bin/env bash
# spatial-archive.sh <runtime> <x64 d3d12-clear.exe> [KosmicKrisp dylib]
# Requires a display where the test swapchain actually uses MetalFX spatial scaling.
set -euo pipefail
rt=$(cd "${1:?expected a runtime folder}" && pwd)
exe=${2:?expected the x64 d3d12-clear.exe}
[[ $exe = /* ]] || exe=$PWD/$exe
unset FINEWINE_VULKAN_DRIVER_PATH FINEWINE_METALFX_AUTO FINEWINE_RENDER_SCALE WINEDLLPATH
if [[ -n ${3:-} ]]; then
  driver=$3
  [[ $driver = /* ]] || driver=$PWD/$driver
  export FINEWINE_VULKAN_DRIVER_PATH=$driver
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/kk-spatial.XXXXXX")
export WINEPREFIX="$work/pfx" WINEDEBUG=fixme-all FINEWINE_GAME_PRESENCE=0
export FW_KK_PIPELINE_ARCHIVE_DIR="$work/archive" FW_KK_PIPELINE_ARCHIVE_MAX_MB=0
export MESA_SHADER_CACHE_DIR="$work/mesa" VKD3D_SHADER_CACHE_PATH="$work/vkd3d" DXMT_LOG_PATH="$work/dxmt"
trap 'rm -rf "$work"' EXIT
mkdir "$work"/{archive,mesa,vkd3d,dxmt}
cd "$work"
"$rt/bin/wine" wineboot --init >init.log 2>&1 || { tail -n 15 init.log >&2; exit 1; }
export FINEWINE_VULKAN_DRIVER=kosmickrisp WINEDLLPATH="$rt/lib/vkd3d-proton:$rt/lib/dxmt" VKD3D_DEBUG=info
for run in cold warm; do
  log=$run.log
  "$rt/bin/wine" "$exe" >"$log" 2>&1 || { tail -n 15 "$log" >&2; exit 1; }
  for marker in 'Vulkan driver: KosmicKrisp' 'vkd3d-proton - build:' 'MetalFX upscales the swapchain' 'd3d12-clear: ok'; do
    grep -aqF "$marker" "$log" || { echo "$run: missing $marker" >&2; exit 1; }
  done
  # A disabled or unreadable cache must not pass by producing two empty lists.
  shasum -a 256 archive/*.mtl4archive >"$run.files"
done
grep -aEq ', [1-9][0-9]* archives read' warm.log || { echo 'warm: no archive loaded' >&2; exit 1; }
if ! cmp -s cold.files warm.files; then
  echo 'spatial-archive: warm presentation changed the archive' >&2
  diff -u cold.files warm.files >&2 || true
  exit 1
fi
echo 'spatial-archive: ok'
