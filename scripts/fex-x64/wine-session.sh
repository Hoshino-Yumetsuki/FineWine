#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# This script, Wine, the server and the Windows process tree execute inside one
# FEX family. No command text comes from the prefix, argv or the selected EXE.
set -eu
umask 077
cd "$HOME"
if [ ! -f "$WINEPREFIX/.finewine-ready" ]; then
    WINEDLLOVERRIDES='winemenubuilder.exe=d;mscoree,mshtml=;winedbg.exe=d' wine cmd.exe /d /c exit 0 >&2
    wineserver -w
    test -s "$WINEPREFIX/system.reg"
    test -f "$WINEPREFIX/drive_c/windows/system32/kernel32.dll"
    touch "$WINEPREFIX/.finewine-ready"
fi
cd "$WINEPREFIX/drive_c"
[ "$(readlink ../dosdevices/c:)" = '../drive_c' ] && [ "$(readlink ../dosdevices/z:)" = / ] || exit 4
# All writes go through the userspace filesystem, never through host-side
# traversal of a DOS symbolic link. Only our own files are installed here.
cp /opt/finewine/*.exe windows/system32/
if [ -f /request/driver ]; then
    cp /opt/finewine/orchardfex.sys windows/system32/drivers/
    export FINEWINE_FEX_TEST=1
fi
if [ -f /request/input.exe ]; then
    mkdir -p FineWineInput
    cp /request/input.exe FineWineInput/input.exe
    trap 'rm -f FineWineInput/input.exe' EXIT
fi
if [ -n "${VTEST_SOCKET_NAME:-}" ]; then
    cp /opt/neptune/d3d11.dll /opt/neptune/dxgi.dll windows/system32/
    export WINEDLLOVERRIDES="$WINEDLLOVERRIDES;d3d11,dxgi=n"
fi

# Inspect the actual executable maps of the isolated process family. A Wine
# service can exit while /proc is being scanned; a missing mapping is not a pass.
find_image() {
    for comm in /proc/[0-9]*/comm; do
        read -r proc_name 2>/dev/null <"$comm" || continue
        [ "$proc_name" = "$1" ] || continue
        dir=${comm%/comm}
        read -r macpid 2>/dev/null <"$dir/lkd_host_pid" || continue
        case $macpid in ''|*[!0-9]*) continue;; esac
        while read -r addr perms off device inode path; do
            if [ "$perms" = r-xp ] && [ "$path" = "/opt/wine/$2" ]; then
                echo "fex-darwin-x64: $1 pid=$macpid via FEX, mapped $2" >&3
                return 0
            fi
        done 3>&2 2>/dev/null <"$dir/maps" || :
    done
    return 1
}

wineserver -p0
wine 'C:\windows\system32\fex-x64-launch.exe' 'Z:\request\argv' 'Z:\request\cwd' 'Z:\result\exit-code' &
app=$!
if [ -f /request/architecture ]; then
    for name in wineserver services.exe winedevice.exe; do
        image=lib/wine/x86_64-unix/ntdll.so
        if [ "$name" = wineserver ]; then image=bin/wineserver; fi
        until find_image "$name" "$image"; do
            kill -0 "$app" 2>/dev/null || { echo "Missing live FEX mapping for $name" >&2; exit 5; }
            sleep 0.05
        done
    done
fi
rc=0
wait "$app" || rc=$?
wineserver -w
exit "$rc"
