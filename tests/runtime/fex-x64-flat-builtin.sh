#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Offline: use a packaged --wow64 runner and a native Wine winebuild.
set -euo pipefail
umask 077
unset CDPATH
fail() { echo "fex-x64-flat-builtin: $*" >&2; exit 1; }
[[ $# = 2 && -n $1 && -n $2 ]] || fail 'usage: fex-x64-flat-builtin.sh ROOT WINEBUILD'
here=$(cd -P -- "$(dirname "$0")" && pwd)
root=$(cd -P -- "$1" && pwd)
winebuild=$2
[[ $winebuild = /* ]] || winebuild=$PWD/$winebuild
[[ -f $winebuild && -x $winebuild ]] || fail 'need a native winebuild executable'
[[ -x $root/bin/fexdarwin-run && -d $root/sysroot && -f $root/opt/wine-devel/lib/wine/i386-windows/ntdll.dll ]] ||
    fail 'need a packaged FEX runner with WoW64'
[[ $root != *';'* && ! -e $root/bin/fexdarwin.env ]] || fail 'invalid binding path or development overrides'

work=$(mktemp -d /private/tmp/fw-flat.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
cd "$work"
mkdir -p home tmp shm probes/fw-flat
export HOME="$work/home" TMPDIR="$work/tmp"
build_env=(env -i HOME="$HOME" TMPDIR="$TMPDIR" PATH="$PATH" LC_ALL=C)
build() {
    local bits=$1 dll="probes/flat$1/fw_flatprobe.dll"
    local cc=("${build_env[@]}" "$2" -O2 -Wall -Wextra -Werror -s "$here/fex-x64-flat-builtin.c")
    mkdir "probes/flat$bits" "probes/fw-flat/seed$bits"
    "${cc[@]}" -o "probes/fw-flat/consumer$bits.exe"
    "${cc[@]}" -shared -DFW_PLUGIN -DFW_NATIVE -o "probes/fw-flat/seed$bits/fw_flatprobe.dll"
    "${cc[@]}" -shared -DFW_PLUGIN -o "$dll"
    "${build_env[@]}" "$winebuild" --builtin "$dll"
}
build 32 i686-w64-mingw32-gcc
build 64 x86_64-w64-mingw32-gcc

# Only the guest writes the prefix. Keep the two flat directories off C: and
# use the same x64 Wine loader for both consumers in each search order.
run() {
    echo "WINEDLLPATH=$1"
    env -i HOME="$HOME" TMPDIR="$TMPDIR" PATH=/usr/bin:/bin \
        FEXDARWIN_LKD=1 FEXDARWIN_ROOT="$root/sysroot" FEXDARWIN_ROOT_RO=1 \
        FEXDARWIN_BIND="/home/user=$HOME;/opt/wine=$root/opt/wine-devel:ro;/opt/finewine=$work/probes:ro" \
        LKD_HOST_TMP="$TMPDIR" LKD_HOST_SHM="$work/shm" \
        /usr/bin/python3 -IB - "$root/bin/fexdarwin-run" --cwd /home/user \
        --env HOME=/home/user --env USER=user --env LOGNAME=user --env LANG=C.utf8 \
        --env PATH=/opt/wine/bin:/usr/bin:/bin --env WINEPREFIX=/home/user/prefix \
        --env WINEARCH=win64 --env WINEDEBUG=-all --env "WINEDLLPATH=$1" \
        --env 'WINEDLLOVERRIDES=winemenubuilder.exe=d;winedbg.exe=d;mscoree,mshtml=;fw_flatprobe=b' \
        /bin/sh -ec '
            umask 077
            if [ ! -f "$WINEPREFIX/system.reg" ]; then
                wine cmd.exe /d /c exit 0 >&2
                wineserver -w
                cp -R /opt/finewine/fw-flat "$WINEPREFIX/drive_c/"
            fi
            rc=0
            for bits in 32 64; do
                wine "C:\\fw-flat\\consumer$bits.exe" || { rc=$?; break; }
            done
            wineserver -w
            exit "$rc"
        ' <<'PY'
import os, signal, subprocess, sys

for sig in (signal.SIGHUP, signal.SIGTERM):
    signal.signal(sig, signal.default_int_handler)
os.environ['FEXDARWIN_SUPERVISOR_PID'] = str(os.getpid())
child = subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, start_new_session=True)
try:
    output, _ = child.communicate(timeout=180)
except (subprocess.TimeoutExpired, KeyboardInterrupt):
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    child.wait()
    sys.exit('fex-x64-flat-builtin: timed out or interrupted')
sys.stdout.buffer.write(output)
if child.returncode or output.splitlines() != [b'FW_FLAT PE32 PASS FwFlat32=32', b'FW_FLAT PE64 PASS FwFlat64=64']:
    sys.exit(f'fex-x64-flat-builtin: unexpected result (exit {child.returncode})')
PY
}
run /opt/finewine/flat32:/opt/finewine/flat64
run /opt/finewine/flat64:/opt/finewine/flat32
