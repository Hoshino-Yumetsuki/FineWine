#!/usr/bin/env bash
# Standalone FineWine (FEX for AMD64); all service and registry changes are private.
# Usage: bash tests/runtime/kmdf-checks.sh RT SRC OBJ KMDF_115_PATH WDF01000_SYS [--inf-install|--fresh-install|--named-target|--request-timeout|--request-send|--soak|--queue-soak|--mixed-queue-soak|--amd64-queue-soak]
# --inf-install tests wineboot provisioning in a disposable copy instead of manual mapping.
# --fresh-install provisions a new workspace, then tests delivery across a forced update.
# --named-target also removes a real root node while a KMDF target is open by name.
# --request-timeout checks queued asynchronous sends in both cold cycles.
# --request-send also sends one request before stopping the target (0237+).
# Soak modes add a periodic timer via WDM preprocessing or a KMDF queue after two short cycles.
# Both explicit queue modes use AMD64 observers and verify the live host machine.
# --mixed-queue-soak needs an ARM64 provider; --amd64-queue-soak needs AMD64.
# FINEWINE_TEST_KMDF_APP=/path/to/FineWine runs the fresh-workspace probes via the app CLI.
# TMPDIR selects the sandbox; WINEDEBUG, CLANG, X64_CC and DLLTOOL are optional.
set -euo pipefail
fail() { printf 'kmdf-checks: %s\n' "$*" >&2; exit 1; }
mode=kmdf
queue_arch=
setup=manual
cold=0
named=0
requests=
case "$#:${6:-}" in
    5:) ;;
    6:--inf-install) setup=inf; cold=1 ;;
    6:--fresh-install) setup=fresh; requests='send timeout cancel'; cold=1 ;;
    6:--named-target) setup=fresh; requests='send timeout cancel'; cold=1; named=1 ;;
    6:--request-timeout) requests='timeout cancel'; cold=1 ;;
    6:--request-send) requests='send timeout cancel'; cold=1 ;;
    6:--soak) mode=kmdf-soak ;;
    6:--queue-soak) mode=kmdf-queue ;;
    6:--mixed-queue-soak) mode=kmdf-queue; queue_arch=ARM64; cold=1 ;;
    6:--amd64-queue-soak) mode=kmdf-queue; queue_arch=AMD64; cold=1 ;;
    *) fail 'usage: kmdf-checks.sh RT SRC OBJ KMDF_115_PATH WDF01000_SYS [--inf-install|--fresh-install|--named-target|--request-timeout|--request-send|--soak|--queue-soak|--mixed-queue-soak|--amd64-queue-soak]' ;;
esac
app=${FINEWINE_TEST_KMDF_APP:-}
if [ -n "$app" ]; then
    [ "$setup" = fresh ] || fail 'the app check needs --fresh-install or --named-target'
    [[ "$app" = /* && -x "$app" && -f "$app" ]] || fail 'expected an absolute path to the FineWine executable'
fi
rt="$(cd "$1" && pwd)"; src="$2"; obj="$3"; kmdf="$4"; framework="$5"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

[ -f "$src/include/wine/wdf.h" ] && [ -d "$obj/include" ] || fail 'need the patched Wine source and configured build'
headers=(wdftypes wdfglobals wdffuncenum wdfobject wdfdriver wdfmemory wdfcontrol wdftimer)
if [ "$mode" = kmdf-queue ]; then headers+=(wdfrequest wdfio); fi
if [ -n "$requests" ]; then headers+=(wdfrequest wdfiotarget); fi
for header in "${headers[@]}"; do
    [ -f "$kmdf/$header.h" ] || fail "missing public KMDF 1.15 header: $header.h"
done
# Match the client to the native framework: bindings cannot cross driver hosts.
pe_arch() {
    perl -Mstrict -we '
    open my $f, "<:raw", $ARGV[0] or die "$ARGV[0]: $!\n";
    my ($dos, $pe);
    read($f, $dos, 64) == 64 && substr($dos, 0, 2) eq "MZ" &&
    seek($f, unpack("V", substr($dos, 60, 4)), 0) && read($f, $pe, 94) == 94 &&
    substr($pe, 0, 4) eq "PE\0\0" &&
    unpack("v", substr($pe, 20, 2)) >= 70 && unpack("v", substr($pe, 24, 2)) == 0x20b &&
    unpack("v", substr($pe, 92, 2)) == $ARGV[1] or exit 1;
    my $machine = unpack("v", substr($pe, 4, 2));
    if ($machine == 0x8664) { print "AMD64" }
    elsif ($machine == 0xaa64) { print "ARM64" }
    else { exit 1 }
    ' -- "$1" "$2"
}
arch=$(pe_arch "$framework" 1) || fail 'WDF01000_SYS must be a native ARM64 or AMD64 image'
if [ -n "$queue_arch" ] && [ "$arch" != "$queue_arch" ]; then
    fail "$6 requires an $queue_arch framework"
fi
if [ "$arch" = AMD64 ] || [ -n "$queue_arch" ]; then
    [ -f "$rt/lib/wine/aarch64-windows/xtajit64.dll.winestub" ] || fail 'AMD64 requires FEX'
    x64="${X64_CC:-$repo/build/llvm-mingw/bin/x86_64-w64-mingw32-clang}"
    if [ -z "${X64_CC:-}" ] && [ ! -x "$x64" ]; then x64=x86_64-w64-mingw32-gcc; fi
    command -v "$x64" >/dev/null || fail "missing AMD64 build tool: $x64"
fi
if [ "$arch" = AMD64 ]; then
    clang="${CLANG:-clang}"
    dlltool="${DLLTOOL:-$(dirname "$x64")/x86_64-w64-mingw32-dlltool}"
    if [ -z "${DLLTOOL:-}" ] && [ ! -x "$dlltool" ]; then
        dlltool="$(command -v llvm-dlltool || command -v x86_64-w64-mingw32-dlltool || :)"
    fi
    for tool in "$clang" "$dlltool"; do
        command -v "$tool" >/dev/null || fail "missing AMD64 build tool: ${tool:-dlltool}"
    done
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/finewine-kmdf.XXXXXX")"
work="$(cd "$work" && pwd -P)"
export TMPDIR="$work" WINEPREFIX="$work/pfx"
# Use a stable loader for direct launches, setup and the forced update too.
unset WINEARCH WINELOADER FINEWINE_LOADER
export FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0
export WINESERVER="$rt/bin/wineserver"
export WINEDEBUG="${WINEDEBUG:--all}"
export WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d'
server() { perl -e 'alarm 45; exec @ARGV or die $!' "$rt/bin/wineserver" "$@" </dev/null; }
wine_timed() (
    if [ "$setup" = fresh ] || [ -n "$queue_arch" ]; then cd "$WINEPREFIX/drive_c" || exit 1; fi
    # Keep the forced update on the explicit maintenance path, with its
    # wineboot trace. Only application commands go through the app.
    if [ -n "$app" ] && [ "$2" != wineboot ]; then
        local seconds=$1 image=$2
        shift 2
        if [ "$image" = sc ]; then image='C:\windows\system32\sc.exe'; fi
        perl -e 'alarm shift; exec @ARGV or die $!' "$seconds" "$app" --kmdf-run --trace \
            "$rt" "$workspace" "$image" "$@" </dev/null
        exit $?
    fi
    perl -e 'alarm shift; exec @ARGV or die $!' "$1" "$rt/bin/wine" "${@:2}" </dev/null
)
wine() { wine_timed 45 "$@"; }
cleanup() {
    if [ "$setup" = fresh ]; then
        # A failed preparation can leave an incomplete workspace. Never try
        # to stop a different prefix or discard a setup failure's evidence.
        if [ ! -f "$work/Orchard Lab/kmdf.json" ]; then
            printf 'Retained incomplete KMDF check: %s\n' "$work" >&2
            return
        fi
        server -w || return 1
    elif [ -d "$WINEPREFIX" ]; then
        if ! server -k 2>/dev/null || ! server -w; then
            server -k9 2>/dev/null || :
            server -w || return 1
        fi
    fi
    rm -rf "$work"
}
trap cleanup EXIT

client=FineWineKmdfClient
pear=OrchardPear
provider=Wdf01000
inc=(-I"$src/include" -I"$src/include/msvcrt" -I"$obj/include")
ddi=(-DNTDDI_VERSION=0x0a000000 -isystem "$kmdf")
winecc=("$rt/bin/winegcc" -b aarch64-windows "${inc[@]}" -L"$rt/lib/wine/aarch64-windows" -O2)
if [ "$arch" = AMD64 ]; then
    printf '%s\n' 'LIBRARY wdfldr.sys' EXPORTS WdfVersionBind WdfVersionUnbind >"$work/wdfldr.def"
    "$dlltool" -m i386:x86-64 -d "$work/wdfldr.def" -l "$work/libwdfldr.a"
fi
build_driver() {
    local image=$1 source=$2; shift 2
    local libs=(-lntoskrnl)
    if [ "$image" != "$pear" ]; then libs=(-lwdfldr -lntoskrnl); fi
    if [ "$arch" = AMD64 ]; then
        "$clang" --target=x86_64-w64-windows-gnu -O2 -nostdinc -isystem "$("$clang" -print-resource-dir)/include" \
            "${inc[@]}" "${ddi[@]}" "$@" -c "$source" -o "$work/$image.o"
        "$x64" -nostdlib -Wl,--subsystem,native,--entry,DriverEntry -o "$work/$image.sys" "$work/$image.o" \
            -L"$work" "${libs[@]}"
    else
        "${winecc[@]}" -nodefaultlibs -nostartfiles -Wl,--subsystem,native -shared "${ddi[@]}" "$@" \
            -o "$work/$image.dll" "$source" "${libs[@]}" -lwinecrt0
        mv "$work/$image.dll" "$work/$image.sys"
    fi
}
build_client() {
    local image=$1; shift
    build_driver "$image" "$here/driver-kmdf-client.c" "$@"
}
if [ "$named" = 1 ]; then
    build_driver "$pear" "$here/driver-kmdf-pear.c" -DORCHARD_ROOT_DRIVER
    [ "$(pe_arch "$work/$pear.sys" 1)" = "$arch" ] || fail "expected $arch root driver"
    "${winecc[@]}" -mconsole -o "$work/pear-setup.exe" "$here/driver-kmdf-pear.c" -lsetupapi
    [ "$(pe_arch "$work/pear-setup.exe" 3)" = ARM64 ] || fail 'expected ARM64 node setup helper'
fi
if [ -n "$requests" ]; then
    request_flags=(-DKMDF_REQUEST_TIMEOUT)
    if [ "$requests" = 'send timeout cancel' ]; then request_flags+=(-DKMDF_REQUEST_SEND); fi
    if [ "$named" = 1 ]; then request_flags+=(-DKMDF_NAMED_TARGET); fi
    build_client "$client" "${request_flags[@]}"
    [ "$(pe_arch "$work/$client.sys" 1)" = "$arch" ] || fail "expected $arch client"
else
    build_client "$client"
fi
case $mode in
    kmdf-soak) build_client periodic -DKMDF_SOAK ;;
    kmdf-queue) build_client periodic -DKMDF_SOAK -DKMDF_QUEUE ;;
esac
if [ -n "$queue_arch" ]; then
    observercc=("$x64" -O2 -D_WIN32_WINNT=0x0a00 "-DKMDF_EXPECT_HOST=IMAGE_FILE_MACHINE_$queue_arch")
    observer_arch=AMD64
    for image in "$client" periodic; do
        [ "$(pe_arch "$work/$image.sys" 1)" = "$queue_arch" ] || fail "expected $queue_arch driver: $image"
    done
else
    observercc=("${winecc[@]}")
    observer_arch=ARM64
fi
for image in modules wdf-host; do
    "${observercc[@]}" -mconsole -o "$work/$image.exe" "$here/driver-$image.c" -ladvapi32
    [ "$(pe_arch "$work/$image.exe" 3)" = "$observer_arch" ] || fail "expected $observer_arch observer: $image"
done

# Exercise the normal first-install path without changing the input runtime.
# WineFakeDlls only installs Wine images. Keep this native PE in the data tree
# and use CopyFiles, not the builtin wildcard or an edit to the PE header.
if [ "$setup" = inf ]; then
    rt="$(cd "$rt" && pwd -P)"
    case "$work/" in "$rt"/*) fail 'TMPDIR must be outside the runtime' ;; esac
    /bin/cp -cR "$rt" "$work/Runtime"
    rt="$work/Runtime"
    export WINESERVER="$rt/bin/wineserver"
    data="$rt/share/wine"
    [ ! -L "$rt" ] && [ ! -L "$rt/share" ] && [ ! -L "$data" ] &&
        [ -f "$data/wine.inf" ] && [ ! -L "$data/wine.inf" ] || fail 'need a standalone runtime with a local wine.inf'
    # This fixture is for fresh prefixes only. Reject an already provisioned
    # runtime or a changed layout rather than adding a second set of entries.
    perl -0777 -we '
        my $s = <>;
        die "unexpected wine.inf\n" if !defined($s) || $s =~ /Wdf01000|Kmdf/i;
        die "expected native install section\n" unless
            ($s =~ s/^\[DefaultInstall\.ntarm64\]\nNeeds=BaseInstall$/$&,KmdfInstall/gm) == 1;
        die "expected native services section\n" unless
            ($s =~ s/^\[DefaultInstall\.ntarm64\.Services\]\n/$&AddService=Wdf01000,0,KmdfService\n/gm) == 1;
        die "expected source section\n" unless ($s =~ s/^\[WineSourceDirs\]\n/$&KmdfFiles = kmdf\n/gm) == 1;
        die "expected destination section\n" unless ($s =~ s/^\[DestinationDirs\]\n/$&KmdfFiles = 12\n/gm) == 1;
        print $s;
    ' "$data/wine.inf" > "$work/fixture.inf"
    cat >> "$work/fixture.inf" <<'EOF'

[KmdfInstall]
CopyFiles=KmdfFiles
AddReg=KmdfMapping

[KmdfFiles]
Wdf01000.sys

[KmdfMapping]
HKLM,System\CurrentControlSet\Control\Wdf\Kmdf\KmdfLibrary\Versions\1,"Service",,"Wdf01000"

[KmdfService]
ServiceBinary="%12%\Wdf01000.sys"
ServiceType=1
StartType=3
ErrorControl=1
EOF
    mkdir "$data/kmdf"
    cp "$framework" "$data/kmdf/$provider.sys"
    mv "$work/fixture.inf" "$data/wine.inf"
fi

if [ "$setup" = fresh ]; then
    # The developer tool takes a trusted local build. Pin its bytes before setup.
    workspace="$work/Orchard Lab"
    digest=$(shasum -a 256 < "$framework")
    driver_arch=$(printf '%s' "$arch" | tr '[:upper:]' '[:lower:]')
    python3 -I "$repo/scripts/prepare-finewine-kmdf.py" "$rt" "$framework" "$workspace" \
        --arch "$driver_arch" --sha256 "${digest%% *}"
    [ -f "$workspace/kmdf.json" ] || fail 'missing cold readback'
    export WINEPREFIX="$workspace/pfx" HOME="$workspace/home" CFFIXED_USER_HOME="$workspace/home"
    export TMPDIR="$workspace/tmp/" WINEMSYNC=1 FINEWINE_WINEBOOT_WAIT=0
else
    if [ -n "$queue_arch" ]; then
        # The two observer comparisons must use identical drive mappings.
        mkdir -p "$WINEPREFIX/drive_c" "$WINEPREFIX/dosdevices"
        ln -s ../drive_c "$WINEPREFIX/dosdevices/c:"
    fi
    wine wineboot --init
    server -w
fi
if [ "$setup" = fresh ] || [ -n "$queue_arch" ]; then
    # This workspace has C: only. Do not rely on Wine mapping the host root.
    set -- "$WINEPREFIX"/dosdevices/[a-zA-Z]:
    [ "$#" -eq 1 ] && [ "$1" = "$WINEPREFIX/dosdevices/c:" ] && [ "$(readlink "$1")" = ../drive_c ] ||
        fail 'expected only the private C: drive'
    for image in modules wdf-host; do
        (set -C; cat "$work/$image.exe" > "$WINEPREFIX/drive_c/$image.exe")
    done
    modules='C:\modules.exe'
    host='C:\wdf-host.exe'
else
    modules="$work/modules.exe"
    host="$work/wdf-host.exe"
fi
if [ "$cold" = 1 ]; then server -p4; else server -p90; fi
c="$WINEPREFIX/drive_c"
drivers="$c/windows/system32/drivers"
if [ "$setup" != manual ]; then
    cmp "$framework" "$drivers/$provider.sys" || fail 'native provider was not installed intact'
    [ ! -e "$c/windows/syswow64/drivers/$provider.sys" ] || fail 'unexpected WoW64 provider'
    wine "$host" kmdf-installed
else
    cp "$framework" "$drivers/$provider.sys"
fi
cp "$work/$client.sys" "$drivers/$client.sys"
install_driver() {
    wine sc create "$1" type= kernel start= demand group= FineWineKmdfProbe \
        binPath= "C:\\windows\\system32\\drivers\\$1.sys"
}
if [ "$setup" = manual ]; then install_driver "$provider"; fi
install_driver "$client"
if [ "$named" = 1 ]; then
    (set -C; cat "$work/$pear.sys" > "$drivers/$pear.sys")
    (set -C; cat "$work/pear-setup.exe" > "$c/pear-setup.exe")
    pear_setup='C:\pear-setup.exe'
    # The root and the client must share the same driver host and machine.
    install_driver "$pear"
fi

marker_is() {
    [ -f "$c/$client.$1" ] && printf '%s' "$2" | cmp -s - "$c/$client.$1" || fail "missing or incorrect $1 marker"
}
if [ "$setup" = manual ]; then
    # Having the service installed is not enough: the client must reach the
    # loader and receive a missing mapping, without entering the framework.
    if wine sc start "$client" >"$work/unmapped.log" 2>&1; then
        fail 'client started without a KmdfLibrary mapping'
    fi
    if [ ! -f "$c/$client.unmapped" ]; then cat "$work/unmapped.log" >&2; fi
    marker_is unmapped unmapped
    [ ! -e "$c/$client.memory" ] && [ ! -e "$c/$client.timer" ] && [ ! -e "$c/$client.requests" ] ||
        fail 'DDIs ran without a KmdfLibrary mapping'
    wine "$modules" "-$client.sys"
    wine "$modules" "-$provider.sys"

    wine reg add 'HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\KmdfLibrary\Versions\1\15\0' \
        /v Service /t REG_SZ /d "$provider" /f
fi
# Do not start the provider directly: WdfVersionBind must load it in the
# client's kernel host. Verify fresh DDI results and an explicit unbind twice.
check_cycle() {
    local cycle=$1 observer=kmdf limit=45
    if [ "$cycle" = soak ]; then observer=$mode; limit=100; fi
    if [ "$cold" = 1 ]; then
        # Do not reuse a live SCM or an in-memory framework registration.
        # Only the persisted service definitions, mapping and images survive.
        server -w
        server -p4
        if [ "$setup" != manual ]; then wine "$host" kmdf-installed; fi
        wine "$modules" "-$client.sys"
        wine "$modules" "-$provider.sys"
        printf 'KMDF cold start %s: %s observers, %s drivers\n' "$cycle" "$observer_arch" "$arch"
    fi
    if [ "$named" = 1 ]; then
        local marker
        for marker in "$c/$client."{memory,timer,requests,named,removed,unbound} "$c/$pear.done"; do
            [ ! -e "$marker" ] && [ ! -L "$marker" ] || fail "stale marker on cycle $cycle: $marker"
        done
        cmp "$work/$pear.sys" "$drivers/$pear.sys" || fail 'root driver changed'
        cmp "$work/pear-setup.exe" "$c/pear-setup.exe" || fail 'setup helper changed'
        wine "$modules" "-$pear.sys"
        wine "$pear_setup" add
        wine sc start "$pear" || fail "root start failed on cycle $cycle"
        wine "$modules" "+$pear.sys"
        wine "$modules" "-$provider.sys"
    fi
    wine sc start "$client" || fail "client start failed on cycle $cycle"
    marker_is memory 'KMDF 1.15 memory'
    if [ "$cycle" != soak ]; then marker_is timer timer; fi
    if [ -n "$requests" ]; then marker_is requests "$requests"; fi
    wine "$modules" "+$client.sys"
    wine "$modules" "+$provider.sys"
    if [ "$named" = 1 ]; then
        # A successful open alone does not prove that KMDF registered callbacks.
        marker_is named opened
        [ ! -L "$c/$client.named" ] && [ ! -e "$c/$client.removed" ] && [ ! -L "$c/$client.removed" ] ||
            fail "unexpected named target state before removal on cycle $cycle"
        wine "$pear_setup" remove
        marker_is removed closed
        [ ! -L "$c/$client.removed" ] && [ ! -e "$c/$pear.done" ] && [ ! -L "$c/$pear.done" ] ||
            fail "unexpected root state before STOP on cycle $cycle"
        # Release this service before the observer waits for the shared host to exit.
        wine sc stop "$pear" || fail "root STOP failed on cycle $cycle"
        [ -f "$c/$pear.done" ] && [ ! -L "$c/$pear.done" ] && [ ! -s "$c/$pear.done" ] ||
            fail "root did not verify both queries, removal and close on cycle $cycle"
        wine "$modules" "-$pear.sys"
    fi
    # Only the continuous observer needs more than the ordinary 45 seconds.
    wine_timed "$limit" "$host" "$observer" || fail "client/provider lifecycle failed on cycle $cycle"
    marker_is unbound unbound
    wine "$modules" "-$client.sys"
    wine "$modules" "-$provider.sys"
    if [ "$named" = 1 ]; then
        mv "$c/$client.named" "$work/named-$cycle.ok"
        mv "$c/$client.removed" "$work/removed-$cycle.ok"
        mv "$c/$pear.done" "$work/pear-$cycle.ok"
        printf 'KMDF named target: open, remove callback, close and unload passed (cycle %s)\n' "$cycle"
    fi
    rm "$c/$client.memory" "$c/$client.unbound"
    if [ "$cycle" != soak ]; then rm "$c/$client.timer"; fi
    if [ -n "$requests" ]; then rm "$c/$client.requests"; fi
}
check_cycle 1
if [ "$setup" = fresh ]; then
    server -w
    # wineboot can report success even when no INF section was run.
    WINEDEBUG="$WINEDEBUG,trace+wineboot" wine wineboot --update 2>"$work/update.log" || {
        cat "$work/update.log" >&2; fail 'wineboot update failed'
    }
    server -w
    grep -Fq 'trace:wineboot:update_wineprefix wine: configuration in ' "$work/update.log" ||
        fail 'no completed prefix update in trace'
    cmp "$framework" "$drivers/$provider.sys" || fail 'update changed the native provider'
    [ ! -e "$c/windows/syswow64/drivers/$provider.sys" ] || fail 'update added a WoW64 provider'
fi
check_cycle 2
if [ "$mode" != kmdf ]; then
    # Both short-lived images are gone and their original hosts have exited.
    cp "$work/periodic.sys" "$drivers/$client.sys"
    check_cycle soak
    printf 'KMDF 1.15 %s: periodic timer progress, drain and host exit passed (%s)\n' "$arch" "$mode"
fi
if [ "$named" = 1 ]; then wine sc delete "$pear"; fi
wine sc delete "$client"
[ ! -e "$WINEPREFIX/.finewine-apps" ] && [ ! -L "$WINEPREFIX/.finewine-apps" ] ||
    fail 'unexpected per-program bundles in the KMDF test prefix'
if [ "$setup" = fresh ]; then
    printf 'KMDF 1.15 %s: fresh install, delivery, timeout and cancellation before and after wineboot update passed\n' "$arch"
elif [ "$setup" = inf ]; then
    printf 'KMDF 1.15 %s: INF install, demand service, memory, timer and two cold load/unload cycles passed\n' "$arch"
elif [ "$requests" = 'send timeout cancel' ]; then
    printf 'KMDF 1.15 %s: unmapped bind rejected; running-target delivery, timeout, cancellation and two cold cycles passed\n' "$arch"
elif [ -n "$requests" ]; then
    printf 'KMDF 1.15 %s: unmapped bind rejected; stopped-target timeout, explicit cancellation and two cold cycles passed\n' "$arch"
else
    printf 'KMDF 1.15 %s: unmapped bind rejected; memory, control device, timer, unload and reload passed\n' "$arch"
fi
