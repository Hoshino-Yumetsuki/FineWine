#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# This script, Wine, the server and the Windows process tree execute inside one
# FEX family. No command text comes from the prefix, argv or the selected EXE.
set -eu
umask 077
cd "$HOME"

# WineD3D can draw D3D9 without replacing Neptune for newer APIs.
# The signed split route is AMD64-only and requires both bundled stacks.
split9=${FINEWINE_FEX_D3D9_ONLY:-0}
case $split9 in
    0) ;;
    1) [ "${FINEWINE_FEX_SOFTWARE_GL:-}" = 1 ] && [ -n "${VTEST_SOCKET_NAME:-}" ] &&
       [ ! -d /opt/wine/lib/wine/i386-windows ] && [ -f /opt/neptune/d3d12.dll ] || exit 4 ;;
    *) exit 4 ;;
esac

# wineboot --init compares wine.inf's mtime in seconds, not the age of our
# marker. A replacement runtime can have an older inf. Wine owns the stamp.
ready=$WINEPREFIX/.finewine-ready
stamp=$WINEPREFIX/.update-timestamp
inf_time=$(stat -c %Y /opt/wine/share/wine/wine.inf)
case $inf_time in ''|*[!0-9]*) echo 'Invalid wine.inf timestamp' >&2; exit 4;; esac
cr=$(printf '\r')

read_stamp() {
    recorded=
    if [ -L "$stamp" ] || { [ -e "$stamp" ] && [ ! -f "$stamp" ]; }; then
        echo 'Expected a regular Wine update stamp' >&2
        exit 4
    fi
    if [ -f "$stamp" ]; then
        IFS= read -r recorded <"$stamp" || :  # also accept a final line without LF
        recorded=${recorded%"$cr"}
    fi
}

needs_update() {
    case $recorded in "$inf_time"|disable*) return 1;; esac
    return 0
}

bootstrap() {
    # Suppress addon installation only in the boot family. Drain it before
    # launching with the original overrides so .NET can load mscoree again.
    # A one-shot preparation has no client to reuse the idle server. Only
    # prestart it for an existing directory; Wine creates a fresh prefix itself.
    if [ -f /request/prepare ] && [ -d "$WINEPREFIX" ]; then wineserver -p0; fi
    boot_rc=0
    WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}mscoree,mshtml=" wine "$@" >&2 || boot_rc=$?
    wineserver -w
    if [ "$boot_rc" -ne 0 ]; then exit "$boot_rc"; fi
    read_stamp
    if needs_update; then
        echo 'Wine bootstrap did not complete the wine.inf update' >&2
        exit 4
    fi
    test -s "$WINEPREFIX/system.reg"
    test -f "$WINEPREFIX/drive_c/windows/system32/kernel32.dll"
}

import_registry() {
    # Preparation has no following client. Skip the idle timeout but still
    # drain the import family before publishing the registry receipt.
    if [ -f /request/prepare ]; then wineserver -p0; fi
    wine regedit.exe /S 'Z:\request\fonts.reg' >&2
    wineserver -w
}

# The optional runtime belongs to the launch only. Keep it out of both
# prefix setup families through their server waits.
run_prefix_setup() {
    if [ -n "${PROTON_EAC_RUNTIME:-}" ]; then
        (unset WINEDLLPATH PROTON_EAC_RUNTIME; "$@")
    else
        "$@"
    fi
}

invalid_proton_path() {
    echo "Missing or unsafe Proton runtime path: $1" >&2
    exit 4
}

# A read-only leaf bind must expose the request file itself, not a copy
# (even one with identical bytes) or a hard link in the writable prefix.
proton_file_id() {
    [ ! -L "$1" ] && [ -f "$1" ] && [ -s "$1" ] && stat -c '%h:%d:%i' "$1"
}

check_proton_dll() {
    source_id=$(proton_file_id "$1") || invalid_proton_path "$1"
    case $source_id in 1:*:*) ;; *) invalid_proton_path "$1";; esac
    mounted_id=$(proton_file_id "$2") || invalid_proton_path "$2"
    [ "$mounted_id" = "$source_id" ] || invalid_proton_path "$2"
}

check_proton_mounts() {
    runtime=/request/proton-eac
    [ "$PROTON_EAC_RUNTIME" = "$runtime" ] &&
        [ "${WINEDLLPATH:-}" = "$runtime/v2/lib32:$runtime/v2/lib64" ] ||
        invalid_proton_path "$runtime"
    windows=$WINEPREFIX/drive_c/windows
    for dir in /request "$runtime" "$runtime/v2" "$runtime/v2/lib32" "$runtime/v2/lib64" \
               "$HOME" "$WINEPREFIX" "$WINEPREFIX/drive_c" "$windows" "$windows/system32" "$windows/syswow64"; do
        [ ! -L "$dir" ] && [ -d "$dir" ] || invalid_proton_path "$dir"
    done
    check_proton_dll "$runtime/v2/lib64/easyanticheat.dll" "$windows/system32/easyanticheat.dll"
    check_proton_dll "$runtime/v2/lib64/easyanticheat_x64.dll" "$windows/system32/easyanticheat_x64.dll"
    check_proton_dll "$runtime/v2/lib32/easyanticheat_x86.dll" "$windows/syswow64/easyanticheat_x86.dll"
}

if [ -n "${PROTON_EAC_RUNTIME:-}" ]; then check_proton_mounts; fi
read_stamp
if [ ! -f "$ready" ] || needs_update; then
    if [ -f /request/prepare ] && { [ ! -d "$WINEPREFIX" ] || [ -f "$ready" ]; }; then
        # ntdll's --init installs the INF on first boot AND when the stamp
        # changes in a completed prefix. Don't force a second installation.
        set -- wineboot.exe --restart
    elif [ -f /request/prepare ] || [ "$recorded" = "$inf_time" ]; then
        # Interrupted setup may already have advanced the stamp. Force repair;
        # --restart avoids running startup programs under overrides.
        set -- wineboot.exe --update --restart
    else
        set -- cmd.exe /d /c exit 0
    fi
    # Invalidate the old marker before any server or Wine process starts.
    rm -f "$ready"
    run_prefix_setup bootstrap "$@"
    if [ -f /request/prepare ] && [ "$2" = --update ]; then
        # A forced repair can queue replacements for DLLs already in use.
        # Unlike a launch, preparation has no following client to finish those
        # pending renames. Drain a clean boot before reporting readiness.
        run_prefix_setup bootstrap wineboot.exe --restart
    fi
    # Readiness records Wine's successful update, independent of the mounts.
    touch "$ready"
    if [ -n "${PROTON_EAC_RUNTIME:-}" ]; then check_proton_mounts; fi
fi

cd "$WINEPREFIX/drive_c"
[ "$(readlink ../dosdevices/c:)" = '../drive_c' ] && [ "$(readlink ../dosdevices/z:)" = / ] || exit 4
# Make the same fonts available to file-based programs, GDI and DirectWrite.
# LKD binds /System/Library/Fonts read-only. The list and .reg are generated
# from system files, not from a scan of the Windows-controlled directory.
if [ -f /request/fonts.list ]; then
    [ ! -L windows/Fonts ] || exit 4
    mkdir -p windows/Fonts
    while IFS= read -r font; do
        entry=windows/Fonts/${font##*/}
        if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
            ln -s -- "$font" "$entry"
        fi
    done </request/fonts.list
    run_prefix_setup import_registry
    if [ -n "${PROTON_EAC_RUNTIME:-}" ]; then check_proton_mounts; fi
    if [ -f /request/registry-owner ]; then
        # Publish the managed names only AFTER the guest accepted the edits.
        # The stamp comes last; an interrupted import must be retried.
        cp --remove-destination /request/registry-owner ../.finewine-registry.tmp
        mv -fT ../.finewine-registry.tmp ../.finewine-registry
    fi
    cp --remove-destination /request/font-id ../.finewine-fonts
fi
# The same Wine setup and managed registry path serves advance preparation.
# Never copy launch inputs, share host folders or run the program in this mode.
if [ -f /request/prepare ]; then
    printf '0\n' > /result/exit-code
    exit 0
fi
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
if [ "${FINEWINE_FEX_SOFTWARE_GL:-}" = 1 ] && [ "$split9" = 0 ]; then
    # Builtins must also win after a previous Neptune session on the same drive.
    export WINEDLLOVERRIDES="$WINEDLLOVERRIDES;d3d9,d3d10,d3d10_1,d3d10core,d3d11,dxgi=b;d3d12,d3d12core=d"
elif [ -n "${VTEST_SOCKET_NAME:-}" ]; then
    cp /opt/neptune/d3d11.dll /opt/neptune/dxgi.dll windows/system32/
    graphics=d3d11,dxgi
    if [ -f /opt/neptune/d3d12.dll ]; then
        cp /opt/neptune/d3d12.dll windows/system32/
        graphics=$graphics,d3d12
    fi
    # The override also reaches WoW64 children. Neptune ships only AMD64
    # DLLs, so let helpers load Wine's 32-bit DLLs when there is no native one.
    order=n
    if [ -d /opt/wine/lib/wine/i386-windows ]; then
        order=n,b
    fi
    if [ "$split9" = 1 ]; then
        WINEDLLOVERRIDES="$WINEDLLOVERRIDES;d3d9,wined3d,opengl32=b"
    fi
    export WINEDLLOVERRIDES="$WINEDLLOVERRIDES;$graphics=$order"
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
set -- 'Z:\request\argv' 'Z:\request\cwd' 'Z:\result\exit-code'
if [ -f /request/windows.env ]; then set -- "$@" 'Z:\request\windows.env'; fi
# The checked application ID is not exported. Only the child launcher
# receives a typed argument, never the server or bootstrap commands.
if [ -f /request/steam-app-id ]; then
    IFS= read -r app_id </request/steam-app-id || exit 4
    case "$app_id" in ''|0*|*[!0-9]*|228980) exit 4;; esac
    [ "${#app_id}" -le 10 ] && [ "$app_id" -le 4294967295 ] || exit 4
    set -- "$@" --steam-app-id "$app_id"
fi
wine 'C:\windows\system32\fex-x64-launch.exe' "$@" &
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
