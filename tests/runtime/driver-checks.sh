#!/usr/bin/env bash
# Standalone Wine only: never register test services in the caller's prefix.
# Usage: bash tests/runtime/driver-checks.sh RUNTIME PATCHED_WINE_SOURCE WINE_BUILD [--trace-wdf] [--trace-driver-io]
# Leave stderr with the caller. For a full --trace-driver-io run, see driver-io-check.py.
set -euo pipefail
rt="${1:?missing runtime}"; src="${2:?missing Wine source}"; obj="${3:?missing Wine build}"
# Optionally build a client with the public KMDF 1.25 inline functions.
kmdf=${FINEWINE_TEST_KMDF_125:-}
if [ -n "$kmdf" ]; then
    for header in wdftypes wdfglobals wdffuncenum wdfdriver wdfminiport; do
        [ -f "$kmdf/$header.h" ] || { printf 'Missing KMDF 1.25 header: %s.h\n' "$header" >&2; exit 2; }
    done
    ddi_flags=(-DNTDDI_VERSION=0x0a000005 -DKMDF_VERSION_MINOR=25 -DKMDF_MINIMUM_VERSION_REQUIRED=25 -isystem "$kmdf")
fi
# The driver host inherits the SCM's debug channels, not the sc.exe client's.
export WINEDEBUG=-all
# A disposable prefix should not create a fresh macOS identity for each
# fixture. Keep both the loader and its children on the selected runtime.
unset WINELOADER FINEWINE_LOADER
export FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0
trace_wdf=0
trace_driver_io=0
for option in "${@:4}"; do
    case "$option" in
        --trace-wdf) trace_wdf=1 ;;
        --trace-driver-io) trace_driver_io=1 ;;
        *) printf 'Expected --trace-wdf or --trace-driver-io after WINE_BUILD\n' >&2; exit 2 ;;
    esac
done
if [ "$trace_wdf" = 1 ]; then
    export WINEDEBUG=-all,+timestamp,+pid,trace+wdfldr,trace+driverinit
elif [ "$trace_driver_io" = 1 ]; then
    export WINEDEBUG=-all,+timestamp,+pid
fi
if [ "$trace_driver_io" = 1 ]; then
    WINEDEBUG+=,trace+driverio
    export FINEWINE_DEVICE_OPEN=1
else
    unset FINEWINE_DEVICE_OPEN
fi
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
work="$(mktemp -d)"
export WINEPREFIX="$work/pfx" WINESERVER="$rt/bin/wineserver"
export WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d'
cleanup() {
    if [ -d "$WINEPREFIX" ]; then
        if ! server -k 2>/dev/null || ! server -w; then
            # Only our own disposable prefix: a stalled main loop may also
            # prevent a graceful shutdown after a client timeout.
            server -k9 2>/dev/null || :
            server -w || return 1
        fi
    fi
    rm -rf "$work"
}
server() { perl -e 'alarm 45; exec @ARGV or die $!' "$rt/bin/wineserver" "$@" </dev/null; }
trap cleanup EXIT
wine() { perl -e 'alarm 45; exec @ARGV or die $!' "$rt/bin/wine" "$@" </dev/null; }
winecc() {
    local arch=$1; shift
    "$rt/bin/winegcc" -b "$arch-windows" -I"$src/include" -I"$src/include/msvcrt" \
        -I"$obj/include" -L"$rt/lib/wine/$arch-windows" -O2 "$@"
}
driver() {
    local arch=$1 image=$2; shift 2
    winecc "$arch" -nodefaultlibs -nostartfiles -Wl,--subsystem,native -shared \
        -o "$work/$image.dll" "$@" -lntoskrnl -lwinecrt0
    mv "$work/$image.dll" "$work/$image.sys"
}
install_driver() {
    local service=$1 image=$2 dir=system32; shift 2
    case "$image" in OrchardI386|OrchardPointer32|OrchardExtension32|OrchardScheduler32|OrchardPartialMdl32|OrchardCompletion32|OrchardBuffered32|OrchardMetadata32|OrchardPushlock32|OrchardBugcheck32|OrchardAudit32|OrchardInterfaces32|OrchardStart32|OrchardRegister32|OrchardNested32|OrchardQuery32|OrchardProcess32|OrchardWdf*32) dir=syswow64 ;; esac
    cp "$work/$image.sys" "$WINEPREFIX/drive_c/windows/$dir/drivers/$image.sys"
    wine sc create "$service" type= kernel start= demand binPath= "C:\\windows\\$dir\\drivers\\$image.sys" "$@"
}
start_driver() { wine sc start "$1" >/dev/null || { printf 'Failed to start %s\n' "$1"; return 1; }; }
stop_driver() { wine sc stop "$1" >/dev/null; wine sc delete "$1"; }
check_clients() {
    local cpu
    for cpu in "${cpus[@]}"; do
        printf '%s / %s: ' "$1" "$cpu"
        wine "$work/modules-$cpu.exe" "+$1.sys"
        # The thread probe's IOCTL contains native pointer-sized fields.
        if [ "$cpu" != x86 ] && [ "$1" != OrchardI386 ]; then wine "$work/thread-$cpu.exe"; fi
    done
}

check_query_clients() {
    local probe=$1 base=$2 label=$3 image client started rc
    local -a clients=(aarch64) cmd
    if [ -f "$work/$probe-i386.exe" ]; then clients+=(i386); fi
    if [ -f "$work/$probe-x86_64.exe" ]; then clients+=(x86_64); fi
    # Each probe publishes one name. Verify unload before switching hosts.
    for image in "$base" "${base}32" "${base}64"; do
        if [ ! -f "$work/$image.sys" ]; then
            printf '%s skipped: %s (requires translator and matching driver toolchain)\n' "$label" "$image"
            continue
        fi
        install_driver "$image" "$image" group= "$base"
        start_driver "$image"
        wine "$work/modules-arm64.exe" "+$image.sys" 1
        for client in "${clients[@]}"; do
            printf '%s / %s: ' "$image" "$client"
            cmd=("$work/$probe-$client.exe")
            if [ "$probe" = process ] && [ "$client" = aarch64 ] && [ -f "$work/process-i386.exe" ]; then
                # Check the full WOW64 pointer from a native parent, not just the i386 view.
                cmd+=(--wow64-child)
            fi
            started=$SECONDS
            wine "${cmd[@]}" || {
                rc=$?
                printf '%s / %s: client failed (exit %d after %ds)\n' "$image" "$client" "$rc" "$((SECONDS - started))" >&2
                return "$rc"
            }
        done
        stop_driver "$image"
        wine "$work/modules-arm64.exe" "-$image.sys"
    done
}

# Mach ports arrive on one queue for the whole prefix. A client starting
# while the server is processing another client's request must not lose its
# ports. Exercise both the device and the independent module query path.
check_concurrent_clients() {
    local image=$1 round pid failed=0 client=arm64 modules=arm64
    local -a probes
    [ ! -f "$work/thread-x64.exe" ] || client=x64
    [ ! -f "$work/modules-x86.exe" ] || modules=x86
    for (( round=0; round<12; ++round )); do
        wine "$work/thread-arm64.exe" >"$work/first.log" & probes=($!)
        wine "$work/thread-$client.exe" >"$work/second.log" & probes+=($!)
        wine "$work/modules-$modules.exe" "+$image.sys" >"$work/list.log" & probes+=($!)
        for pid in "${probes[@]}"; do wait "$pid" || failed=1; done
        if [ "$failed" != 0 ] || ! grep -q '^PASS:' "$work/first.log" ||
           ! grep -q '^PASS:' "$work/second.log" || ! grep -q '^driver-modules: ok' "$work/list.log"; then
            printf 'Concurrent %s driver clients failed in round %s\n' "$image" "$round"
            tail -n 4 "$work/first.log" "$work/second.log" "$work/list.log"
            return 1
        fi
    done
    printf '%s: 12 concurrent client rounds passed\n' "$image"
}

x64="$repo/build/llvm-mingw/bin/x86_64-w64-mingw32-clang"
x86="$repo/build/llvm-mingw/bin/i686-w64-mingw32-clang"
[ -x "$x64" ] || x64="$(command -v x86_64-w64-mingw32-gcc || :)"
[ -x "$x86" ] || x86="$(command -v i686-w64-mingw32-gcc || :)"
cpus=(arm64)
wdf_archs=(aarch64)
ddk=
winecc aarch64 -mconsole -o "$work/modules-arm64.exe" "$here/driver-modules.c" -ladvapi32 & jobs=($!)
driver aarch64 OrchardQuery -DDRIVER_QUERY_KERNEL "$here/driver-query.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/query-aarch64.exe" "$here/driver-query.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/dos-aarch64.exe" "$here/dos-device-queries.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/root-aarch64.exe" "$here/driver-system-root.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/count-aarch64.exe" "$here/process-handle-count.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/locks-aarch64.exe" "$here/file-lock-completion.c" & jobs+=($!)
driver aarch64 OrchardProcess -DDRIVER_PROCESS_KERNEL "$here/driver-process.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/process-aarch64.exe" "$here/driver-process.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/thread-arm64.exe" "$here/driver-thread.c" & jobs+=($!)
driver aarch64 OrchardThread -DDRIVER_THREAD_KERNEL "$here/driver-thread.c" & jobs+=($!)
driver aarch64 OrchardShared "$src/dlls/ntoskrnl.exe/tests/driver2.c" & jobs+=($!)
driver aarch64 OrchardFail "$src/dlls/ntoskrnl.exe/tests/driver3.c" & jobs+=($!)
driver aarch64 OrchardMdl "$here/mdl-view-lifetime.c" & jobs+=($!)
driver aarch64 OrchardStack "$here/driver-stack.c" & jobs+=($!)
driver aarch64 OrchardFile "$here/driver-file.c" & jobs+=($!)
driver aarch64 OrchardAvl "$here/driver-avl.c" & jobs+=($!)
driver aarch64 OrchardRegister "$here/driver-register.c" & jobs+=($!)
driver aarch64 OrchardNested "$here/driver-nested.c" & jobs+=($!)
driver aarch64 OrchardGrove -DDRIVER_SHUTDOWN_KERNEL "$here/driver-shutdown.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/states.exe" "$here/driver-shutdown.c" -ladvapi32 & jobs+=($!)
winecc aarch64 -mconsole -o "$work/interface-nodes.exe" "$here/interface-nodes.c" -lsetupapi -lcfgmgr32 & jobs+=($!)
winecc aarch64 -mconsole -o "$work/start-nodes.exe" "$here/driver-pnp-start.c" -lsetupapi -lcfgmgr32 & jobs+=($!)
driver aarch64 OrchardPointer -DDRIVER_POINTER_KERNEL "$here/driver-pointer.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/pointer.exe" "$here/driver-pointer.c" & jobs+=($!)
driver aarch64 OrchardLifetime -DDRIVER_LIFETIME_KERNEL "$here/driver-lifetime.c" & jobs+=($!)
driver aarch64 OrchardOpenLifetime -DDRIVER_OPEN_LIFETIME_KERNEL "$here/driver-open-lifetime.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/open-lifetime.exe" "$here/driver-open-lifetime.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/lifetime.exe" "$here/driver-lifetime.c" & jobs+=($!)
driver aarch64 OrchardSecurity -DDRIVER_SECURITY_KERNEL "$here/driver-security.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/volume.exe" "$here/driver-volume.c" -lntdll & jobs+=($!)
winecc aarch64 -mconsole -o "$work/security.exe" "$here/driver-security.c" -ladvapi32 -lntdll & jobs+=($!)
driver aarch64 OrchardHid -DDRIVER_HID_KERNEL -I"$src/dlls/hidclass.sys" "$here/driver-hid.c" -lhidclass & jobs+=($!)
winecc aarch64 -mconsole -o "$work/hid.exe" "$here/driver-hid.c" -lhid & jobs+=($!)
winecc aarch64 -mconsole -o "$work/http.exe" "$here/driver-http.c" -lhttpapi & jobs+=($!)
driver aarch64 OrchardUnload -DDRIVER_UNLOAD_KERNEL "$here/driver-unload.c" & jobs+=($!)
winecc aarch64 -mconsole -o "$work/unload.exe" "$here/driver-unload.c" -ladvapi32 & jobs+=($!)
winecc aarch64 -mconsole -o "$work/avl-arm64.exe" "$here/ntdll-avl.c" -lntdll & jobs+=($!)
if [ -x "$x64" ] && [ -f "$rt/lib/wine/aarch64-windows/xtajit64.dll.winestub" ]; then
    cpus+=(x64)
    "$x64" -O2 -o "$work/query-x86_64.exe" "$here/driver-query.c" -lntdll & jobs+=($!)
    "$x64" -O2 -isystem "$src/include" -isystem "$src/include/msvcrt" -o "$work/dos-x86_64.exe" "$here/dos-device-queries.c" -lntdll & jobs+=($!)
    "$x64" -O2 -isystem "$src/include" -isystem "$src/include/msvcrt" -o "$work/root-x86_64.exe" "$here/driver-system-root.c" -lntdll & jobs+=($!)
    "$x64" -O2 -o "$work/count-x86_64.exe" "$here/process-handle-count.c" -lntdll & jobs+=($!)
    "$x64" -O2 -o "$work/locks-x86_64.exe" "$here/file-lock-completion.c" & jobs+=($!)
    "$x64" -O2 -o "$work/process-x86_64.exe" "$here/driver-process.c" -lntdll & jobs+=($!)
    "$x64" -O2 -o "$work/modules-x64.exe" "$here/driver-modules.c" -ladvapi32 & jobs+=($!)
    "$x64" -O2 -o "$work/thread-x64.exe" "$here/driver-thread.c" & jobs+=($!)
    lib="$("$x64" -print-file-name=libntoskrnl.a)"
    ddk="$(dirname "$lib")/../include/ddk"
    if [ -f "$lib" ] && [ -f "$ddk/ntifs.h" ]; then
        "$x64" -O2 -DDRIVER_QUERY_KERNEL -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardQuery64.sys" \
            "$here/driver-query.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -DDRIVER_PROCESS_KERNEL -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardProcess64.sys" \
            "$here/driver-process.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -DDRIVER_THREAD_KERNEL -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardX64.sys" \
            "$here/driver-thread.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -DDRIVER_POINTER_KERNEL -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardPointer64.sys" \
            "$here/driver-pointer.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardExtension64.sys" \
            "$here/driver-extension.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardScheduler64.sys" \
            "$here/driver-scheduler.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardPartialMdl64.sys" \
            "$here/driver-mdl.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardCompletion64.sys" \
            "$here/driver-completion.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardBuffered64.sys" \
            "$here/driver-buffered-ioctl.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardMetadata64.sys" \
            "$here/driver-metadata.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardPushlock64.sys" \
            "$here/driver-pushlock.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardBugcheck64.sys" \
            "$here/driver-bugcheck.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardAudit64.sys" \
            "$here/driver-audit.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardInterfaces64.sys" \
            "$here/driver-interfaces.c" -lntoskrnl & jobs+=($!)
        "$x64" -O2 -DDRIVER_PNP_START_KERNEL -isystem "$ddk" -nostdlib \
            -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardStart64.sys" \
            "$here/driver-pnp-start.c" -lntoskrnl & jobs+=($!)
    fi
fi
if [ -f "$rt/lib/wine/aarch64-windows/xtajit.dll" ] && [ -f "$rt/lib/wine/i386-windows/ntdll.dll" ]; then
    wdf_archs+=(i386)
    driver i386 OrchardQuery32 -DDRIVER_QUERY_KERNEL "$here/driver-query.c" & jobs+=($!)
    winecc i386 -mconsole -o "$work/query-i386.exe" "$here/driver-query.c" -lntdll & jobs+=($!)
    winecc i386 -mconsole -o "$work/dos-i386.exe" "$here/dos-device-queries.c" -lntdll & jobs+=($!)
    winecc i386 -mconsole -o "$work/root-i386.exe" "$here/driver-system-root.c" -lntdll & jobs+=($!)
    winecc i386 -mconsole -o "$work/count-i386.exe" "$here/process-handle-count.c" -lntdll & jobs+=($!)
    winecc i386 -mconsole -o "$work/locks-i386.exe" "$here/file-lock-completion.c" & jobs+=($!)
    driver i386 OrchardProcess32 -DDRIVER_PROCESS_KERNEL "$here/driver-process.c" & jobs+=($!)
    winecc i386 -mconsole -o "$work/process-i386.exe" "$here/driver-process.c" -lntdll & jobs+=($!)
    # Also exercise the 15-argument stdcall import in the 32-bit host.
    driver i386 OrchardI386 "$here/driver-file.c" & jobs+=($!)
    driver i386 OrchardFail32 "$src/dlls/ntoskrnl.exe/tests/driver3.c" & jobs+=($!)
    driver i386 OrchardRegister32 "$here/driver-register.c" & jobs+=($!)
    driver i386 OrchardNested32 "$here/driver-nested.c" & jobs+=($!)
    driver i386 OrchardPointer32 -DDRIVER_POINTER_KERNEL "$here/driver-pointer.c" -lhal & jobs+=($!)
    winecc i386 -mconsole -o "$work/avl-i386.exe" "$here/ntdll-avl.c" -lntdll & jobs+=($!)
    if [ -x "$x86" ]; then
        cpus+=(x86)
        "$x86" -O2 -o "$work/modules-x86.exe" "$here/driver-modules.c" -ladvapi32 & jobs+=($!)
    fi
fi

# Build both sides of the WDF import boundary as native driver images. Keep
# MinGW's DDK separate from Wine's headers except for the loader contract.
winecc aarch64 -mconsole -o "$work/wdf-host.exe" "$here/driver-wdf-host.c" -ladvapi32 & jobs+=($!)
for arch in "${wdf_archs[@]}"; do
    suffix=; [ "$arch" != i386 ] || suffix=32
    driver "$arch" "OrchardExtension$suffix" "$here/driver-extension.c" & jobs+=($!)
    driver "$arch" "OrchardScheduler$suffix" "$here/driver-scheduler.c" -lhal & jobs+=($!)
    driver "$arch" "OrchardPartialMdl$suffix" "$here/driver-mdl.c" & jobs+=($!)
    driver "$arch" "OrchardCompletion$suffix" "$here/driver-completion.c" & jobs+=($!)
    driver "$arch" "OrchardBuffered$suffix" "$here/driver-buffered-ioctl.c" & jobs+=($!)
    driver "$arch" "OrchardMetadata$suffix" "$here/driver-metadata.c" & jobs+=($!)
    driver "$arch" "OrchardPushlock$suffix" "$here/driver-pushlock.c" & jobs+=($!)
    driver "$arch" "OrchardBugcheck$suffix" "$here/driver-bugcheck.c" & jobs+=($!)
    driver "$arch" "OrchardAudit$suffix" "$here/driver-audit.c" & jobs+=($!)
    driver "$arch" "OrchardInterfaces$suffix" "$here/driver-interfaces.c" & jobs+=($!)
    driver "$arch" "OrchardStart$suffix" -DDRIVER_PNP_START_KERNEL "$here/driver-pnp-start.c" & jobs+=($!)
    driver "$arch" "OrchardWdfLookup$suffix" "$here/driver-wdf-lookup.c" -lwdfldr & jobs+=($!)
    driver "$arch" "OrchardWdfShared$suffix" "$here/driver-wdf.c" -lwdfldr & jobs+=($!)
    driver "$arch" "OrchardWdfProvider$suffix" -DPROVIDER "$here/driver-wdf-split.c" -lwdfldr & jobs+=($!)
    driver "$arch" "OrchardWdfClient$suffix" "$here/driver-wdf-split.c" -lwdfldr & jobs+=($!)
    if [ -n "$kmdf" ]; then
        driver "$arch" "OrchardWdfDdiProvider$suffix" "$here/driver-wdf-ddi-provider.c" -lwdfldr & jobs+=($!)
        driver "$arch" "OrchardWdfDdiClient$suffix" "${ddi_flags[@]}" "$here/driver-wdf-ddi.c" -lwdfldr & jobs+=($!)
    fi
done
if [ -n "${ddk:-}" ] && [ -f "$lib" ] && [ -f "$ddk/ntifs.h" ]; then
    dlltool="$(dirname "$x64")/x86_64-w64-mingw32-dlltool"
    [ -x "$dlltool" ] || dlltool="$(command -v llvm-dlltool || :)"
    if [ -x "$dlltool" ]; then
        mkdir "$work/wine"
        cp "$src/include/wine/wdf.h" "$work/wine/"
        printf '%s\n' 'LIBRARY wdfldr.sys' EXPORTS WdfRegisterLibrary WdfVersionBind WdfVersionUnbind \
            WdfLdrDiagnosticsValueByNameAsULONG WdfLdrQueryInterface >"$work/wdf.def"
        "$dlltool" -m i386:x86-64 -d "$work/wdf.def" -l "$work/libwdfldr.a"
        for role in Provider Client; do
            define=-DPROVIDER; [ "$role" = Provider ] || define=-DCLIENT
            "$x64" -O2 "$define" -I"$work" -isystem "$ddk" -nostdlib \
                -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardWdf${role}64.sys" \
                "$here/driver-wdf-split.c" -L"$work" -lwdfldr -lntoskrnl & jobs+=($!)
        done
        if [ -n "$kmdf" ]; then
            "$x64" -O2 -I"$work" -isystem "$ddk" -nostdlib \
                -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardWdfDdiProvider64.sys" \
                "$here/driver-wdf-ddi-provider.c" -L"$work" -lwdfldr -lntoskrnl & jobs+=($!)
            # Use Wine's kernel types for the public inline functions, then
            # link the native AMD64 object with the same MinGW import libs.
            (
                clang --target=x86_64-w64-windows-gnu -O2 -nostdinc -isystem "$(clang -print-resource-dir)/include" \
                    -I"$src/include" -I"$src/include/msvcrt" -I"$obj/include" "${ddi_flags[@]}" \
                    -c "$here/driver-wdf-ddi.c" -o "$work/ddi64.o"
                "$x64" -nostdlib -Wl,--subsystem,native,--entry,DriverEntry -o "$work/OrchardWdfDdiClient64.sys" \
                    "$work/ddi64.o" -L"$work" -lwdfldr -lntoskrnl
            ) & jobs+=($!)
        fi
    fi
fi
failed=0
for pid in "${jobs[@]}"; do wait "$pid" || failed=1; done
[ "$failed" = 0 ] || exit 1

# Let Wine create the prefix first. Keep the subsequent server alive across
# sc.exe and the individual clients, even when no application is active.
wine wineboot --init
server -w
server -p90
# Both probes cross driver-host and client bitness.
check_query_clients query OrchardQuery 'File/object name query'
check_query_clients process OrchardProcess 'Process state query'

# Populate the registry before restarting the SCM. A missing ImagePath is
# different from an empty string and must not be synthesized in the registry.
if [ -f "$work/OrchardX64.sys" ]; then
    cp "$work/OrchardX64.sys" "$WINEPREFIX/drive_c/windows/system32/drivers/OrchardDefault.sys"
    key='HKLM\System\CurrentControlSet\Services\OrchardDefault'
    wine reg add "$key" /v Type /t REG_DWORD /d 1 /f >/dev/null
    wine reg add "$key" /v Start /t REG_DWORD /d 3 /f >/dev/null
    wine reg add "$key" /v ErrorControl /t REG_DWORD /d 1 /f >/dev/null
    server -k
    server -w
    server -p90
    start_driver OrchardDefault
    check_clients OrchardDefault
    stop_driver OrchardDefault
    wine "$work/modules-arm64.exe" -OrchardDefault.sys
fi
wine "$work/modules-arm64.exe" -OrchardThread.sys
install_driver FineWineThreadProbe OrchardThread
start_driver FineWineThreadProbe
check_clients OrchardThread
check_concurrent_clients OrchardThread
# Check the error both at StartServiceW and in the stopped service record.
# This Wine maps driver3's STATUS_NOT_IMPLEMENTED to ERROR_INVALID_FUNCTION.
install_driver FineWineFailProbe OrchardFail
wine "$work/wdf-host.exe" plain
wine "$work/modules-arm64.exe" -OrchardFail.sys
wine sc delete FineWineFailProbe

# Two ARM64 services in the same group share an image. A different machine
# needs its own host even in this group. Keep the ungrouped thread probe
# running as a foreign-host target for IoGetDeviceObjectPointer.
install_driver FineWineFirst OrchardShared group= OrchardMixed
start_driver FineWineFirst
wine sc create FineWineSecond type= kernel start= demand group= OrchardMixed \
    binPath= 'C:\windows\system32\drivers\OrchardShared.sys'
start_driver FineWineSecond
wine "$work/modules-arm64.exe" +OrchardShared.sys 2

# The observer opens a second named device from its own IOCTL. Run one
# client per load: the final CREATE deliberately removes that device.
for image in OrchardPointer OrchardPointer64 OrchardPointer32; do
    [ -f "$work/$image.sys" ] || continue
    install_driver FineWinePointer "$image" group= OrchardMixed
    start_driver FineWinePointer
    printf '%s:\n' "$image"
    wine "$work/modules-arm64.exe" "+$image.sys" 1
    wine "$work/pointer.exe"
    stop_driver FineWinePointer
    wine "$work/modules-arm64.exe" "-$image.sys"
done
# The foreign host must still be usable. Release its device name before
# starting the AMD64 thread fixture, which uses the same name.
check_clients OrchardThread
stop_driver FineWineThreadProbe
wine "$work/modules-arm64.exe" -OrchardThread.sys
wine "$work/modules-arm64.exe" +OrchardShared.sys 2

# Register the two test nodes once. The interface drivers share their IDs,
# but must leave all links inactive before the next architecture starts.
wine "$work/interface-nodes.exe"

# Driver object extensions must survive name reuse, not migrate to the
# next driver with the same name. Each extension image races eight allocators.
for suffix in '' 32 64; do
    [ -f "$work/OrchardExtension$suffix.sys" ] || continue
    for fixture in Extension Scheduler PartialMdl Completion Buffered Metadata Pushlock Bugcheck Audit Interfaces; do
        image="Orchard$fixture$suffix"
        service="FineWine$fixture"
        install_driver "$service" "$image" group= OrchardMixed
        start_driver "$service"
        wine "$work/modules-arm64.exe" "+$image.sys" 1
        stop_driver "$service"
        wine "$work/modules-arm64.exe" "-$image.sys"
        printf '%s: passed (%s)\n' "$service" "$image"
    done
done

# A real root stack: one pending START fails, another succeeds. Removing
# both nodes must allow unload. Only a verified unload writes the marker.
for suffix in '' 32 64; do
    image="OrchardStart$suffix"
    [ -f "$work/$image.sys" ] || continue
    marker="$WINEPREFIX/drive_c/$image.done"
    [ ! -e "$marker" ] && [ ! -L "$marker" ] || exit 1
    wine "$work/start-nodes.exe" add
    install_driver OrchardStart "$image"
    start_driver OrchardStart
    wine "$work/start-nodes.exe" remove
    stop_driver OrchardStart
    [ -f "$marker" ] && [ ! -L "$marker" ] || { printf 'Missing %s START result\n' "$image"; exit 1; }
    printf 'Pending PnP START: passed (%s)\n' "$image"
    printf 'Target notification after CLOSE: passed (%s)\n' "$image"
done

# The controller loads a child on a system thread. They must use the same
# physical image to share the event gates. Only start the controller via SCM.
for suffix in '' 32; do
    [ -f "$work/OrchardRegister$suffix.sys" ] || continue
    dir=system32; [ -z "$suffix" ] || dir=syswow64
    for fixture in Register Nested; do
        service="FineWine$fixture"
        image="Orchard$fixture$suffix"
        install_driver "$service" "$image" group= OrchardMixed
        if [ "$fixture" = Nested ]; then
            wine sc create FineWineNestedChild type= kernel start= demand group= OrchardMixed \
                binPath= "C:\\windows\\$dir\\drivers\\$image.sys"
        fi
        start_driver "$service"
        wine "$work/modules-arm64.exe" "+$image.sys" 1
        if [ "$fixture" = Nested ]; then
            wine "$work/states.exe" nested
            wine sc delete FineWineNestedChild
        fi
        stop_driver "$service"
        wine "$work/modules-arm64.exe" "-$image.sys"
        printf '%s: passed (%s)\n' "$service" "$image"
    done
done
wine "$work/modules-arm64.exe" +OrchardShared.sys 2

# A separate group exits when its only SCM-started driver stops. Check that
# the other nine unload callbacks ran; process exit alone is not enough.
install_driver FineWineGrove OrchardGrove group= OrchardGrove
for i in {0..8}; do
    wine sc create "FineWineGrove$i" type= kernel start= demand group= OrchardGrove \
        binPath= 'C:\windows\system32\drivers\OrchardGrove.sys'
done
start_driver FineWineGrove
wine "$work/states.exe" running
wine "$work/modules-arm64.exe" +OrchardGrove.sys 10
wine sc stop FineWineGrove >/dev/null
wine "$work/states.exe" stopped
wine "$work/modules-arm64.exe" -OrchardGrove.sys
for i in '' {0..8}; do wine sc delete "FineWineGrove$i"; done
wine "$work/modules-arm64.exe" +OrchardShared.sys 2

# The older inline table uses the major fallback; the newer pointer slot
# must select the exact build even though the minor mapping is wrong.
key='HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\OrchardBinding\Versions'
wine reg add "$key" /v Service /t REG_SZ /d OrchardWrong /f >/dev/null
wine reg add "$key\\1" /v Service /t REG_SZ /d OrchardLibrary /f >/dev/null
wine reg add "$key\\1\\15" /v Service /t REG_SZ /d OrchardWrong /f >/dev/null
wine reg add "$key\\1\\15\\7" /v Service /t REG_SZ /d orchardlibrary /f >/dev/null
marker="$WINEPREFIX/drive_c/OrchardBinding.done"
for suffix in '' 32; do
    [ -f "$work/OrchardWdfShared$suffix.sys" ] || continue
    arch=aarch64; dir=system32
    if [ "$suffix" = 32 ]; then arch=i386; dir=syswow64; fi
    image=OrchardWdfLookup$suffix
    install_driver OrchardLookup "$image" group= OrchardMixed
    start_driver OrchardLookup
    wine "$work/modules-arm64.exe" "+$image.sys" 1
    stop_driver OrchardLookup
    wine "$work/modules-arm64.exe" "-$image.sys"

    # Start only one controller per host. Wait for its host to exit before
    # testing either kind of irreversible client failure.
    image=OrchardWdfShared$suffix
    install_driver OrchardFramework "$image" group= OrchardWdf
    for service in OrchardTerminal OrchardRollback OrchardLibrary OrchardUser1 OrchardUser2; do
        wine sc create "$service" type= kernel start= demand group= OrchardWdf \
            binPath= "C:\\windows\\$dir\\drivers\\$image.sys"
    done
    [ ! -e "$marker" ]
    start_driver OrchardFramework
    wine "$work/modules-arm64.exe" "+$image.sys" 4
    wine "$work/wdf-host.exe" normal
    wine "$work/modules-arm64.exe" "-$image.sys"
    # Only the provider's last unload callback can create this file.
    mv "$marker" "$work/binding-$arch.done"
    # Reject final cleanup after DriverUnload and after failed DriverEntry.
    for mode in terminal rollback; do
        service=OrchardTerminal; [ "$mode" != rollback ] || service=OrchardRollback
        start_driver "$service"
        wine "$work/modules-arm64.exe" "+$image.sys" 3
        wine "$work/wdf-host.exe" "$mode"
        wine "$work/modules-arm64.exe" "-$image.sys"
        [ ! -e "$marker" ]
    done
    for service in OrchardFramework OrchardTerminal OrchardRollback OrchardLibrary OrchardUser1 OrchardUser2; do
        wine sc delete "$service"
    done
    printf 'WDF lookup and lifecycle passed: %s\n' "$arch"
done

# The client loads and unloads its provider three times, including a newer
# target with an older supported minimum. The provider must already be gone
# while the client and its host are still alive.
diag='HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\Diagnostics'
wine reg add "$diag" /v OrchardNumber /t REG_DWORD /d 0x89abcdef /f >/dev/null
wine reg add "$diag" /v OrchardBytes /t REG_BINARY /d efcdab89 /f >/dev/null
key='HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\OrchardSplit\Versions'
wine reg add "$key" /f >/dev/null
for suffix in '' 32 64; do
    case "$suffix" in '') arch=aarch64 ;; 32) arch=i386 ;; 64) arch=x86_64 ;; esac
    if [ ! -f "$work/OrchardWdfClient$suffix.sys" ]; then
        printf 'WDF separate images skipped: %s (requires translator and matching driver toolchain)\n' "$arch"
        continue
    fi
    # Keep the client fixed. First omit the mapping, then add it without
    # the provider image. Read the complete Win32 error, not its low byte.
    dir=system32; [ "$suffix" != 32 ] || dir=syswow64
    provider="OrchardWdfProvider$suffix.sys"
    [ ! -e "$WINEPREFIX/drive_c/windows/$dir/drivers/$provider" ]
    wine sc create OrchardSplitProvider type= kernel start= demand group= OrchardSplit \
        binPath= "C:\\windows\\$dir\\drivers\\$provider"
    install_driver OrchardSplitClient "OrchardWdfClient$suffix" group= OrchardSplit
    for mode in unmapped missing-image; do
        if [ "$mode" = missing-image ]; then
            wine reg add "$key" /v Service /t REG_SZ /d OrchardSplitProvider /f >/dev/null
        fi
        wine "$work/wdf-host.exe" "$mode"
        wine "$work/modules-arm64.exe" "-OrchardWdfClient$suffix.sys"
        wine "$work/modules-arm64.exe" "-$provider"
    done
    cp "$work/$provider" "$WINEPREFIX/drive_c/windows/$dir/drivers/$provider"
    cmp "$work/OrchardWdfClient$suffix.sys" "$WINEPREFIX/drive_c/windows/$dir/drivers/OrchardWdfClient$suffix.sys"
    start_driver OrchardSplitClient
    wine "$work/wdf-host.exe" recovered
    wine "$work/modules-arm64.exe" "+OrchardWdfClient$suffix.sys" 1
    wine "$work/modules-arm64.exe" "-OrchardWdfProvider$suffix.sys"
    stop_driver OrchardSplitClient
    wine "$work/modules-arm64.exe" "-OrchardWdfClient$suffix.sys"
    wine sc delete OrchardSplitProvider
    wine reg delete "$key" /v Service /f >/dev/null
    printf 'WDF separate images passed: %s\n' "$arch"
    printf 'WDF loader interfaces, diagnostic DWORD and provider device lifetime passed: %s\n' "$arch"

    if [ -n "$kmdf" ]; then
        # Only our paired client knows the subset implemented by this test
        # library. Never direct the system's KmdfLibrary to a test provider.
        ddi_key='HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\OrchardDdi\Versions\1\25'
        wine reg add "$ddi_key" /v Service /t REG_SZ /d OrchardDdiProvider /f >/dev/null
        install_driver OrchardDdiProvider "OrchardWdfDdiProvider$suffix" group= OrchardDdi
        install_driver OrchardDdiClient "OrchardWdfDdiClient$suffix" group= OrchardDdi
        start_driver OrchardDdiClient
        wine "$work/modules-arm64.exe" "+OrchardWdfDdiClient$suffix.sys" 1
        wine "$work/modules-arm64.exe" "-OrchardWdfDdiProvider$suffix.sys"
        stop_driver OrchardDdiClient
        wine "$work/modules-arm64.exe" "-OrchardWdfDdiClient$suffix.sys"
        wine sc delete OrchardDdiProvider
        wine reg delete "$ddi_key" /v Service /f >/dev/null
        printf 'WDF public 1.25 header client passed: %s\n' "$arch"
    fi
done
wine "$work/modules-arm64.exe" +OrchardShared.sys 2

# A failed DriverEntry must release its loader reference too. A stale
# mapping retains static state and causes the next driver to reject startup.
install_driver FineWineUnloadFail OrchardUnload group= OrchardMixed
rc=0; wine sc start FineWineUnloadFail || rc=$?
case "$rc" in 1|120) ;; *) printf 'Unexpected unload fixture result: %s\n' "$rc"; exit 1 ;; esac
wine "$work/modules-arm64.exe" -OrchardUnload.sys
wine sc delete FineWineUnloadFail
# Refusing a forwarded stop must not detach the driver or its siblings.
wine sc create FineWineUnload type= kernel start= demand group= OrchardMixed \
    binPath= 'C:\windows\system32\drivers\OrchardUnload.sys'
start_driver FineWineUnload
wine "$work/unload.exe"
wine "$work/modules-arm64.exe" -OrchardUnload.sys
wine sc delete FineWineUnload

# Keep the host alive across unloads: process exit must not stand in for CLOSE.
# The query probe creates only temporary, uniquely named links in this prefix.
for arch in aarch64 i386 x86_64; do
    [ -f "$work/dos-$arch.exe" ] || continue
    FINEWINE_TEST_PRIVATE_PREFIX="$WINEPREFIX" wine "$work/dos-$arch.exe"
    wine "$work/count-$arch.exe"
    wine "$work/root-$arch.exe"
    wine "$work/locks-$arch.exe" sync
    wine "$work/locks-$arch.exe"
done
wine "$work/volume.exe"
wine "$work/security.exe" configure
for fixture in Lifetime OpenLifetime Security Hid; do
    service="FineWine$fixture"
    image="Orchard$fixture"
    install_driver "$service" "$image" group= OrchardMixed
    start_driver "$service"
    case "$fixture" in
        Lifetime) wine "$work/lifetime.exe" ;;
        OpenLifetime) wine "$work/open-lifetime.exe" ;;
        Security) wine "$work/security.exe" ;;
        Hid) wine "$work/hid.exe" ;;
    esac
    stop_driver "$service"
    wine "$work/modules-arm64.exe" "-$image.sys"
done
wine "$work/modules-arm64.exe" +OrchardShared.sys 2

# HttpInitialize starts the built-in service. Don't delete it or bind a URL.
wine "$work/http.exe"
wine sc stop http >/dev/null
if [ -f "$work/OrchardX64.sys" ]; then
    install_driver FineWineX64 OrchardX64 group= OrchardMixed
    start_driver FineWineX64
    check_clients OrchardX64
    check_concurrent_clients OrchardX64
    stop_driver FineWineX64
    wine "$work/modules-arm64.exe" -OrchardX64.sys
else
    printf 'x64 driver skipped (requires FEX and MinGW with DDK)\n'
fi
if [ -f "$work/OrchardI386.sys" ]; then
    install_driver FineWineI386 OrchardI386 group= OrchardMixed
    start_driver FineWineI386
    check_clients OrchardI386
    stop_driver FineWineI386
    wine "$work/modules-arm64.exe" -OrchardI386.sys
    # A 32-bit installer sees the SysWOW64 copy. The native copy deliberately
    # fails DriverEntry, so loading the wrong image cannot pass this test.
    cp "$work/OrchardFail.sys" "$WINEPREFIX/drive_c/windows/system32/drivers/OrchardI386.sys"
    wine 'C:\windows\syswow64\sc.exe' create FineWineDual type= kernel start= demand \
        group= OrchardMixed binPath= '\SystemRoot\system32\drivers\OrchardI386.sys'
    start_driver FineWineDual
    check_clients OrchardI386
    stop_driver FineWineDual
    wine "$work/modules-arm64.exe" -OrchardI386.sys
    # A WoW64 installer with two images must use native DriverStore, but
    # not a directory that merely starts with that name. Only the expected
    # image can complete DriverEntry in each of these private test folders.
    for store in DriverStore DriverStoreX; do
        native=OrchardFile; redirected=OrchardFail32
        if [ "$store" = DriverStoreX ]; then native=OrchardFail; redirected=OrchardI386; fi
        for dir in system32 syswow64; do
            target="$WINEPREFIX/drive_c/windows/$dir/$store/OrchardPrivate"
            mkdir -p "${target%/*}"
            mkdir "$target"
            image=$native; [ "$dir" = system32 ] || image=$redirected
            cp "$work/$image.sys" "$target/OrchardStore.sys"
        done
        wine 'C:\windows\syswow64\sc.exe' create "FineWine$store" type= kernel start= demand \
            binPath= "C:\\windows\\system32\\$store\\OrchardPrivate\\OrchardStore.sys"
        start_driver "FineWine$store"
        wine "$work/modules-arm64.exe" +OrchardStore.sys 1
        stop_driver "FineWine$store"
        wine "$work/modules-arm64.exe" -OrchardStore.sys
        printf 'Driver host selection: %s passed\n' "$store"
    done
fi
stop_driver FineWineFirst
wine "$work/modules-arm64.exe" +OrchardShared.sys 1
stop_driver FineWineSecond
wine "$work/modules-arm64.exe" -OrchardShared.sys

# Each fixture returns an error from DriverEntry if a check fails.
for fixture in Mdl Stack File Avl; do
    service="FineWine${fixture}Probe"
    install_driver "$service" "Orchard$fixture"
    start_driver "$service"
    stop_driver "$service"
    printf '%s: passed\n' "$service"
done

# The same AVL source is built into two modules. Exercise the ntdll imports
# as well as the driver exports, even without a separate MinGW compiler.
failed=0
jobs=()
for client in "$work"/avl-*.exe; do
    wine "$client" & jobs+=($!)
done
for pid in "${jobs[@]}"; do wait "$pid" || failed=1; done
if [ -e "$WINEPREFIX/.finewine-apps" ] || [ -L "$WINEPREFIX/.finewine-apps" ]; then
    echo 'Driver probes unexpectedly generated per-program bundles' >&2
    exit 1
fi
exit "$failed"
