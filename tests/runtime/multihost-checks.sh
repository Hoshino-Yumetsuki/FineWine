#!/usr/bin/env bash
# Standalone ARM64 SCM regressions; never use the caller's Wine prefix.
# Usage: bash tests/runtime/multihost-checks.sh RUNTIME PATCHED_WINE_SOURCE WINE_BUILD [--trace-service-api] [--notify-lifecycle] [--notify-image]
set -euo pipefail
unset CDPATH
usage() { echo 'usage: multihost-checks.sh RT SRC OBJ [--trace-service-api] [--notify-lifecycle] [--notify-image]' >&2; exit 2; }
[ "$#" -ge 3 ] || usage
trace_api=0
lifecycle=0
image=0
for opt in "${@:4}"; do
    case $opt in
        --trace-service-api) trace_api=1 ;;
        --notify-lifecycle) lifecycle=1 ;;
        --notify-image) image=1 ;;
        *) usage ;;
    esac
done
rt=$(cd "$1" && pwd -P)
src=$(cd "$2" && pwd -P)
obj=$(cd "$3" && pwd -P)
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
umask 077
mkdir -p "$repo/build"
work=$(mktemp -d "$repo/build/multihost.XXXXXXXX")
export HOME="$work/home" TMPDIR="$work/tmp" WINEPREFIX="$work/pfx"

fail() { printf 'multihost-checks: %s\n' "$*" >&2; exit 1; }
check_prefix() {
    [ -d "$WINEPREFIX/drive_c" ] && [ ! -L "$WINEPREFIX/drive_c" ] && [ ! -L "$WINEPREFIX/dosdevices" ] ||
        fail 'unexpected private drive layout'
    set -- "$WINEPREFIX"/dosdevices/[a-zA-Z]:
    [ "$#" -eq 1 ] && [ "$1" = "$WINEPREFIX/dosdevices/c:" ] && [ "$(readlink "$1")" = ../drive_c ] ||
        fail 'expected only the private C: drive'
    [ ! -e "$WINEPREFIX/.finewine-apps" ] && [ ! -L "$WINEPREFIX/.finewine-apps" ] ||
        fail 'unexpected .finewine-apps entry in the private prefix'
}
run() {
    # Check the directory identity even when stopping the server during cleanup.
    [ ! -L "$WINEPREFIX" ] && [ "$(stat -f '%d:%i' "$WINEPREFIX")" = "$prefix_id" ] ||
        fail 'private prefix changed'
    /usr/bin/perl -e 'alarm 45; exec @ARGV or die $!' /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$HOME" CFFIXED_USER_HOME="$HOME" TMPDIR="$TMPDIR/" DYLD_FALLBACK_LIBRARY_PATH="$rt/lib" \
        WINEPREFIX="$WINEPREFIX" WINESERVER="$rt/bin/wineserver" WINEDEBUG=-all MVK_CONFIG_LOG_LEVEL=1 \
        FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0 FINEWINE_BUNDLE_ICONS=0 \
        WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d' "$@" </dev/null
}
server() { run "$rt/bin/wineserver" "$@"; }
cleanup() {
    if [ -n "${prefix_id:-}" ]; then
        if ! server -k 2>/dev/null || ! server -w; then
            server -k9 2>/dev/null || :
            server -w || return 1
        fi
    fi
    rm -rf "$work"
}
prefix_id=
trap cleanup EXIT
mkdir "$HOME" "$TMPDIR"
cd "$work"
cc=("$rt/bin/winegcc" -b aarch64-windows --cc-cmd=clang -isystem "$src/include/msvcrt"
    -isystem "$src/include" -isystem "$obj/include" -L"$rt/lib/wine/aarch64-windows"
    -std=c11 -O2 -Wall -Wextra -Werror)
driver() {
    "${cc[@]}" -nodefaultlibs -nostartfiles -Wl,--subsystem,native -shared -o "$1.dll" \
        -D"$2" "$here/$3.c" -lntoskrnl -lwinecrt0
}
driver OrchardMulti DRIVER_MULTIHOST_KERNEL driver-multihost
driver OrchardConfig SERVICE_CONFIGURATION_KERNEL service-configuration
"${cc[@]}" -mconsole -o multihost.exe "$here/driver-multihost.c" -ladvapi32
"${cc[@]}" -mconsole -o service-configuration.exe "$here/service-configuration.c" -ladvapi32

if [ "$lifecycle" -eq 1 ]; then
    driver OrchardNotify DRIVER_NOTIFY_LIFECYCLE_KERNEL driver-notify-lifecycle
    driver Reentry DRIVER_NOTIFY_REENTRY_DRIVER driver-notify-reentry
    "${cc[@]}" -mconsole -o driver-notify-reentry.exe -DDRIVER_NOTIFY_REENTRY_CONTROLLER \
        "$here/driver-notify-reentry.c" -ladvapi32
    "${cc[@]}" -mconsole -o notify-lifecycle.exe "$here/driver-notify-lifecycle.c" -ladvapi32
fi

if [ "$image" -eq 1 ]; then
    driver OrchardImage DRIVER_IMAGE_NOTIFY_KERNEL driver-image-notify
    "${cc[@]}" -shared -o OrchardImageTest.dll "$here/driver-image-library.c"
    "${cc[@]}" -mconsole -o image-notify.exe "$here/driver-image-notify.c" -ladvapi32
fi

# Pre-create dosdevices before the first Wine call to prevent a host-root Z: link.
mkdir "$WINEPREFIX" "$WINEPREFIX/drive_c" "$WINEPREFIX/dosdevices"
prefix_id=$(stat -f '%d:%i' "$WINEPREFIX")
ln -s ../drive_c "$WINEPREFIX/dosdevices/c:"
cd "$WINEPREFIX/drive_c"
check_prefix
run "$rt/bin/wine" wineboot --init
server -w
[ -f "$WINEPREFIX/.update-timestamp" ] || fail 'incomplete prefix'
check_prefix
cp "$work/OrchardMulti.dll" windows/system32/drivers/OrchardMulti.sys
cp "$work/OrchardConfig.dll" windows/system32/drivers/OrchardConfig.sys
cp "$work/multihost.exe" "$work/service-configuration.exe" .

# Preserve a probe failure while still checking the prefix after each run.
status=0
run "$rt/bin/wine" 'C:\multihost.exe' || status=$?
check_prefix
if [ "$trace_api" -eq 1 ]; then
    run WINEDEBUG=-all,+timestamp,+pid,trace+serviceapi FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" \
        "$rt/bin/wine" 'C:\service-configuration.exe' 2>"$work/service.log" || status=$?
    python3 -IB "$here/service-api-check.py" <"$work/service.log" || status=$?
else
    run FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" "$rt/bin/wine" 'C:\service-configuration.exe' || status=$?
fi
if [ "$lifecycle" -eq 1 ]; then
    check_prefix
    for suffix in A B; do
        cp "$work/OrchardNotify.dll" "windows/system32/drivers/OrchardNotify$suffix.sys"
    done
    cp "$work/Reentry.dll" windows/system32/drivers/driver-notify-reentry.sys
    cp "$work/notify-lifecycle.exe" "$work/driver-notify-reentry.exe" .
    run FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" "$rt/bin/wine" 'C:\notify-lifecycle.exe' || status=$?
    check_prefix
    run FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" "$rt/bin/wine" 'C:\driver-notify-reentry.exe' || status=$?
fi
if [ "$image" -eq 1 ]; then
    check_prefix
    cp "$work/OrchardImage.dll" windows/system32/drivers/OrchardImage.sys
    cp "$work/OrchardImageTest.dll" "$work/image-notify.exe" .
    run FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" "$rt/bin/wine" 'C:\image-notify.exe' || status=$?
fi
server -w
check_prefix
exit "$status"
