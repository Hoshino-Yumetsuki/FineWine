#!/usr/bin/env bash
# disk-cache.sh <shader-activity> <KosmicKrisp dylib> [compatible rebuild]
# Each invocation starts without a device cache, application cache or Metal archive.
set -euo pipefail
probe=$1
writer=$2
reader=${3:-$writer}
work=$(mktemp -d "${TMPDIR:-/tmp}/kk-disk-cache.XXXXXX")
trap 'rm -rf "$work"' EXIT

run() {
  local lib=$1 expected=$2
  shift 2
  env -i HOME="$work" MESA_SHADER_CACHE_DIR="$work" FW_KK_PIPELINE_ARCHIVE_DIR=0 \
    "$@" "$probe" "$lib" kk "$expected"
}

run "$writer" cold
run "$reader" warm FW_KK_COMPILE_STATS=1
run "$reader" cold FW_KK_DISK_CACHE=0
run "$reader" cold FW_KK_UNROLL_LIMIT=128
run "$reader" warm FW_KK_UNROLL_LIMIT=128
run "$reader" cold FW_KK_CUSTOM_BORDER_LIMIT=17
run "$reader" cold FW_KK_NULL_TEXTURES=0
run "$reader" cold FW_KK_PACK_MSL=0
run "$reader" cold MESA_KK_DEBUG=force_robustness
run "$reader" cold MESA_KK_DISABLE_WORKAROUNDS=21
run "$reader" warm
