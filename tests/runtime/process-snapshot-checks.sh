#!/usr/bin/env bash
# Usage: bash tests/runtime/process-snapshot-checks.sh RT SRC OBJ (clang + lld on PATH)
# One ARM64 build, two image names, one disposable C:-only prefix.
set +x
set -euo pipefail
unset CDPATH
umask 077
fail() { printf 'process-snapshot: %s\n' "$*" >&2; exit 1; }
[ "$#" -eq 3 ] || { echo 'usage: process-snapshot-checks.sh RT SRC OBJ' >&2; exit 2; }
rt=$(cd "$1" && pwd -P)
src=$(cd "$2" && pwd -P)
obj=$(cd "$3" && pwd -P)
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
work=$(mktemp -d "$repo/build/process-snapshot.XXXXXXXX")
export HOME="$work/home" TMPDIR="$work/tmp" WINEPREFIX="$work/pfx"
prefix_id=

check_identity() {
    [ -n "$prefix_id" ] && [ ! -L "$WINEPREFIX" ] &&
        [ "$(stat -f '%d:%i' "$WINEPREFIX" 2>/dev/null)" = "$prefix_id" ] || fail 'private prefix changed'
}
check_prefix() {
    check_identity
    [ -d "$WINEPREFIX/drive_c" ] && [ ! -L "$WINEPREFIX/drive_c" ] && [ ! -L "$WINEPREFIX/dosdevices" ] ||
        fail 'unexpected private drive layout'
    set -- "$WINEPREFIX"/dosdevices/[a-zA-Z]:
    [ "$#" -eq 1 ] && [ "$1" = "$WINEPREFIX/dosdevices/c:" ] && [ "$(readlink "$1")" = ../drive_c ] ||
        fail 'expected only the private C drive'
    [ ! -e "$WINEPREFIX/.finewine-apps" ] && [ ! -L "$WINEPREFIX/.finewine-apps" ] ||
        fail 'unexpected app integration'
}
run() {
    check_identity
    /usr/bin/perl -e 'alarm 45; exec @ARGV or die $!' /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$HOME" CFFIXED_USER_HOME="$HOME" TMPDIR="$TMPDIR/" DYLD_FALLBACK_LIBRARY_PATH="$rt/lib" \
        WINEPREFIX="$WINEPREFIX" WINESERVER="$rt/bin/wineserver" WINEDEBUG=-all MVK_CONFIG_LOG_LEVEL=1 \
        FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0 FINEWINE_BUNDLE_ICONS=0 \
        WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d' "$@" </dev/null 2>/dev/null
}
server() { run "$rt/bin/wineserver" "$@" >/dev/null; }
cleanup() {
    if [ -n "$prefix_id" ]; then
        if ! server -k || ! server -w; then
            server -k9 || :
            server -w || fail 'private server did not stop'
        fi
    fi
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$HOME" "$TMPDIR"
cd "$work"
"$rt/bin/winegcc" -b aarch64-windows --cc-cmd=clang -isystem "$src/include/msvcrt" \
    -isystem "$src/include" -isystem "$obj/include" -L"$rt/lib/wine/aarch64-windows" \
    -std=c11 -O2 -Wall -Wextra -Werror -mconsole -o probe.exe "$here/process-snapshot.c" -lntdll \
    >build.log 2>&1 || fail 'ARM64 build failed (requires clang and lld)'

# Create the DOS devices before wineboot to exclude the default host-root drive.
mkdir "$WINEPREFIX" "$WINEPREFIX/drive_c" "$WINEPREFIX/dosdevices"
prefix_id=$(stat -f '%d:%i' "$WINEPREFIX")
ln -s ../drive_c "$WINEPREFIX/dosdevices/c:"
cd "$WINEPREFIX/drive_c"
check_prefix
run "$rt/bin/wine" wineboot --init >/dev/null || fail 'wineboot failed'
server -w || fail 'wineboot shutdown failed'
[ -f "$WINEPREFIX/.update-timestamp" ] || fail 'incomplete prefix'
check_prefix
cp "$work/probe.exe" OrchardSnapshot.exe
cp "$work/probe.exe" OrchardSnapshotChild.exe
status=0
run FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" "$rt/bin/wine" 'C:\OrchardSnapshot.exe' >"$work/result" || status=$?
server -w || fail 'probe shutdown failed'
check_prefix
# Never relay Wine diagnostics, compiler command lines or raw snapshot bytes.
tr -d '\r' <"$work/result" | LC_ALL=C sed -En '/^process-snapshot: ([A-Za-z_, ()]|ARM64)+$/p' >"$work/summary"
cat "$work/summary"
[ "$status" -eq 0 ] && grep -Fq 'GetProcessInformation(ProcessMachineTypeInfo) ARM64' "$work/summary" &&
    grep -Fxq 'process-snapshot: passed' "$work/summary" || fail 'probe failed or incomplete'
