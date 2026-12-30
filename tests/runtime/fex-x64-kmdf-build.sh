#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Offline: build a new C: overlay only. The runner's INF supplies Wdf01000.sys.
# WDF_SRC=... LLVM_MINGW=... fex-x64-kmdf-build.sh WINE_SRC WINE_OBJ OUTPUT_NEW_DIR
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
unset CDPATH CPATH C_INCLUDE_PATH LIBRARY_PATH SDKROOT
fail() { echo "fex-x64-kmdf-build: $*" >&2; exit 1; }
[[ $# = 3 && -n $1 && -n $2 && -n $3 ]] || fail 'usage: fex-x64-kmdf-build.sh WINE_SRC WINE_OBJ OUTPUT_NEW_DIR'
: "${WDF_SRC:?set WDF_SRC to the locked Microsoft WDF checkout}"
: "${LLVM_MINGW:?set LLVM_MINGW to the native LLVM-MinGW root}"
[[ $(uname -sm) = 'Darwin arm64' ]] || fail 'requires native Apple Silicon macOS'
here=$(cd -P -- "$(dirname "$0")" && pwd)
REPO=$(cd "$here/../.." && pwd)
src=$(cd -P -- "$1" && pwd)
obj=$(cd -P -- "$2" && pwd)
wdf=$(cd -P -- "$WDF_SRC" && pwd)
tools=$(cd -P -- "$LLVM_MINGW/bin" && pwd)
parent=$(cd -P -- "$(dirname -- "$3")" && pwd)
out=$parent/$(basename -- "$3")
[[ ! -e $out && ! -L $out ]] || fail "output already exists: $out"
for input in "$src" "$obj" "$wdf" "${tools%/bin}"; do
    [[ $out != "$input"/* ]] || fail "output inside input: $input"
done
[[ -f $src/include/wine/wdf.h && -f $obj/include/config.h ]] || fail 'need patched Wine source and configured Wine objects'
for tool in clang ld.lld; do lipo -verify_arch arm64 "$tools/$tool" || fail "need native $tool"; done

# Never substitute MinGW's own kernel imports or manufacture a loader .def.
implib() {
    local target="dlls/$1/x86_64-windows/lib${2:-$1}.a"
    [[ -f $obj/$target && -s $obj/$target ]] || fail "missing Wine import library; run make -C \"$obj\" $target"
    echo "$obj/$target"
}
wdfldr=$(implib wdfldr.sys wdfldr)
kernel=$(implib ntoskrnl.exe ntoskrnl)
console=()
for dll in advapi32 kernel32 ucrtbase; do console+=("$(implib "$dll")"); done

work=$(mktemp -d "$parent/.kmdf-x64.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
export HOME="$work" TMPDIR="$work" CLANG_MODULE_CACHE_PATH="$work/modules"
cd "$work"
# Read the pinned objects, not the mutable working tree or inherited Git settings.
unset KMDF_WDF_COMMIT FINEWINE_LOCK_FILE
. "$REPO/scripts/lib/sources-lock.sh"
lock_load
git_wdf() {
    env -i PATH="$PATH" HOME="$work" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 GIT_ALLOW_PROTOCOL= GIT_OPTIONAL_LOCKS=0 \
        git -C "$wdf" -c core.hooksPath=/dev/null "$@"
}
[[ -e $wdf/.git && $(git_wdf rev-parse --verify HEAD) = "${KMDF_WDF_COMMIT:?}" ]] || fail 'WDF_SRC is not at KMDF_WDF_COMMIT'
public=src/publicinc/wdf/kmdf
git_wdf archive --format=tar "$KMDF_WDF_COMMIT" "$public/1.15" "$public/1.33" | bsdtar -xf - -C "$work"

drivers=$work/c/windows/system32/drivers
mkdir -p "$drivers"
cc=("$tools/clang" --target=x86_64-w64-windows-gnu --no-default-config -fuse-ld=lld
    -O2 -Wall -Wextra -Werror -Wl,--no-insert-timestamp,--threads=1)
observer() {
    local name=$1; shift
    "${cc[@]}" -rtlib=compiler-rt -mconsole -D_WIN32_WINNT=0x0a00 "$@" "$here/driver-$name.c" \
        "${console[@]}" -o "$work/c/$name.exe"
}
observer wdf-host -DKMDF_EXPECT_HOST=IMAGE_FILE_MACHINE_AMD64
observer modules

resource=$("$tools/clang" -print-resource-dir)
driver() {
    local name=$1 source=$2 version=$3; shift 3
    "${cc[@]}" -nostdinc -nostdlib -fno-stack-protector -Wl,--subsystem,native,--entry,DriverEntry \
        -isystem "$resource/include" -isystem "$src/include" \
        -isystem "$src/include/msvcrt" -isystem "$obj/include" -isystem "$work/$public/$version" \
        "$@" "$here/driver-kmdf-$source.c" "$wdfldr" "$kernel" -o "$drivers/$name.sys"
}
driver FineWineKmdfRequests client 1.15 -DNTDDI_VERSION=0x0a000000 -DKMDF_REQUEST_TIMEOUT -DKMDF_REQUEST_SEND
driver FineWineBind133 bind133 1.33 -DNTDDI_VERSION=0x0a00000c -DKMDF_VERSION_MINOR=33 -DKMDF_MINIMUM_VERSION_REQUIRED=33

# Check for hybrid metadata as well as Machine, then publish without replacing a racing output.
/usr/bin/python3 -IB - "$REPO/scripts/fex-x64" "$work/c" "$out" <<'PY'
import runpy, struct, sys
from pathlib import Path
scripts, tree, output = map(Path, sys.argv[1:])
pe = runpy.run_path(str(scripts / 'verify-images.py'))['pe']
drivers = tree / 'windows/system32/drivers'
for path in (tree / 'wdf-host.exe', tree / 'modules.exe', drivers / 'FineWineKmdfRequests.sys', drivers / 'FineWineBind133.sys'):
    data = path.read_bytes()
    pe(data)
    opt = struct.unpack_from('<I', data, 60)[0] + 24
    if struct.unpack_from('<H', data, opt + 68)[0] != (1 if path.suffix == '.sys' else 3):
        sys.exit(f'wrong PE subsystem: {path.name}')
runpy.run_path(str(scripts / 'prepare-display.py'))['publish'](tree, output)
PY
