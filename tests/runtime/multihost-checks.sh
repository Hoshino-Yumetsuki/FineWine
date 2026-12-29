#!/usr/bin/env bash
# Standalone ARM64 SCM regression; never use the caller's Wine prefix.
# Usage: bash tests/runtime/multihost-checks.sh RUNTIME PATCHED_WINE_SOURCE WINE_BUILD
set -euo pipefail
unset CDPATH
rt=$(cd "${1:?missing runtime}" && pwd -P)
src=$(cd "${2:?missing Wine source}" && pwd -P)
obj=$(cd "${3:?missing Wine build}" && pwd -P)
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
mkdir -p "$repo/build"
work=$(mktemp -d "$repo/build/multihost.XXXXXXXX")
export HOME="$work" TMPDIR="$work" WINEPREFIX="$work/pfx"
run() {
    local tool=$1; shift
    perl -e 'alarm 45; exec @ARGV or die $!' /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$HOME" TMPDIR="$TMPDIR" DYLD_FALLBACK_LIBRARY_PATH="$rt/lib" MVK_CONFIG_LOG_LEVEL=1 \
        WINEPREFIX="$WINEPREFIX" WINESERVER="$rt/bin/wineserver" WINEDEBUG=-all \
        FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0 \
        WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d' \
        "$rt/bin/$tool" "$@" </dev/null
}
cleanup() {
    if [ -d "$WINEPREFIX" ]; then
        if ! run wineserver -k 2>/dev/null || ! run wineserver -w; then
            run wineserver -k9 2>/dev/null || :
            run wineserver -w || return 1
        fi
    fi
    rm -rf "$work"
}
trap cleanup EXIT
cd "$work"
cc=("$rt/bin/winegcc" -b aarch64-windows -I"$src/include" -I"$src/include/msvcrt" -I"$obj/include"
    -L"$rt/lib/wine/aarch64-windows" -O2)
"${cc[@]}" -nodefaultlibs -nostartfiles -Wl,--subsystem,native -shared -o OrchardMulti.dll \
    -DDRIVER_MULTIHOST_KERNEL "$here/driver-multihost.c" -lntoskrnl -lwinecrt0
"${cc[@]}" -mconsole -o multihost.exe "$here/driver-multihost.c" -ladvapi32

run wine wineboot --init
run wineserver -w
cp OrchardMulti.dll "$WINEPREFIX/drive_c/windows/system32/drivers/OrchardMulti.sys"
run wine "$work/multihost.exe"
[ ! -e "$WINEPREFIX/.finewine-apps" ] && [ ! -L "$WINEPREFIX/.finewine-apps" ] || {
    echo 'Unexpected per-program bundles in the multihost test prefix' >&2
    exit 1
}
