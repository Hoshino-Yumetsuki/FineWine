#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# LLVM_MINGW=... bash tests/runtime/fex-x64-notify-build.sh WINE_SRC WINE_OBJ NEW_C_TREE
# Cross-compile only. The caller stages this tree in a fresh C:-only prefix
# with the private environment from multihost-checks.sh, not via run-file.
set -euo pipefail
umask 077
unset CDPATH
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
die() { echo "fex-x64-notify-build: $*" >&2; exit 1; }
[[ $# == 3 && -n $1 && -n $2 && -n $3 ]] || die 'usage: fex-x64-notify-build.sh WINE_SRC WINE_OBJ NEW_C_TREE'
[[ -n ${LLVM_MINGW:-} ]] || die 'set LLVM_MINGW to the llvm-mingw toolchain root'
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || die 'requires native arm64 macOS'
here=$(cd -P -- "$(dirname -- "$0")" && pwd)
src=$(cd -P -- "$1" && pwd)
obj=$(cd -P -- "$2" && pwd)
bin=$(cd -P -- "$LLVM_MINGW/bin" && pwd)
parent=$(cd -P -- "$(dirname -- "$3")" && pwd)
out=$parent/$(basename -- "$3")
[[ ! -e $out && ! -L $out ]] || die "output already exists: $out"
[[ $out != "$src/"* && $out != "$obj/"* && $out != "${bin%/bin}/"* ]] || die 'output must be outside the build inputs'
for tool in clang ld.lld llvm-readobj; do
    [[ -x $bin/$tool ]] && /usr/bin/lipo "$bin/$tool" -verify_arch arm64 || die "missing arm64 $tool"
done

# Don't source the build's Makefile or fall back to the toolchain's kernel imports.
version=$(sed -n 's/^Wine version \(12\.[0-9].*\)$/\1/p' "$src/VERSION")
[[ -n $version ]] && grep -Fxq "#define PACKAGE_VERSION \"$version\"" "$obj/include/config.h" || die 'expected matching Wine 12 trees'
srcdir=$(sed -n 's/^srcdir = //p' "$obj/Makefile")
[[ -n $srcdir ]] && (cd "$obj" && [[ $srcdir -ef $src ]]) || die 'Wine build uses a different source directory'
grep -Fxq 'HOST_ARCH = x86_64' "$obj/Makefile" && grep -Eq '^PE_ARCHS = +x86_64 *$' "$obj/Makefile" ||
    die 'expected an x86_64-only Wine build'
grep -q 'REQ_set_device_notifications,' "$src/include/wine/server_protocol.h" || die 'missing driver notification protocol'
libs=("$obj/dlls/ntoskrnl.exe/x86_64-windows/libntoskrnl.a" "$obj/libs/winecrt0/x86_64-windows/libwinecrt0.a")
for lib in "${libs[@]}"; do [[ -s $lib ]] || die "missing $lib"; done

work=$(mktemp -d "$parent/.fex-notify.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
cd "$work"
drivers=windows/system32/drivers
mkdir -p home tmp "tree/$drivers"
export HOME=$work/home TMPDIR=$work/tmp
cc=(/usr/bin/env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" LC_ALL=C /usr/bin/arch -arm64 "$bin/clang"
    --target=x86_64-w64-mingw32 -DFINEWINE_FEX_X64_TEST=1 -std=c11 -O2 -Wall -Wextra -Werror
    -fno-strict-aliasing -s -Wl,--no-insert-timestamp,--threads=1)
driver() {
    "${cc[@]}" -isystem "$src/include/msvcrt" -isystem "$src/include" -isystem "$obj/include" \
        -fno-stack-protector -nostdlib -shared -Wl,--subsystem,native,--entry,DriverEntry \
        -D"$2" "$here/$3.c" "${libs[@]}" -o "tree/$drivers/$1.sys"
}
driver OrchardNotifyA DRIVER_NOTIFY_LIFECYCLE_KERNEL driver-notify-lifecycle
cp "tree/$drivers/OrchardNotifyA.sys" "tree/$drivers/OrchardNotifyB.sys"
driver driver-notify-reentry DRIVER_NOTIFY_REENTRY_DRIVER driver-notify-reentry
driver OrchardImage DRIVER_IMAGE_NOTIFY_KERNEL driver-image-notify
"${cc[@]}" -mconsole "$here/driver-notify-lifecycle.c" -ladvapi32 -o tree/notify-lifecycle.exe
"${cc[@]}" -mconsole -DDRIVER_NOTIFY_REENTRY_CONTROLLER "$here/driver-notify-reentry.c" -ladvapi32 -o tree/driver-notify-reentry.exe
"${cc[@]}" -mconsole "$here/driver-image-notify.c" -ladvapi32 -o tree/image-notify.exe
"${cc[@]}" -shared "$here/driver-image-library.c" -o tree/OrchardImageTest.dll

# Validate PE32+ and hybrid metadata with the same checker as the packaged runner.
/usr/bin/python3 -IB - "$here/../../scripts/fex-x64/verify-images.py" "$bin/llvm-readobj" "$obj" <<'PY'
from pathlib import Path
import re, runpy, subprocess, sys

pe = runpy.run_path(sys.argv[1])['pe']
obj = Path(sys.argv[3])

def inspect(path, *flags):
    pe(path.read_bytes())
    return subprocess.check_output(['/usr/bin/arch', '-arm64', sys.argv[2], *flags, path], text=True)

ntdll = inspect(obj / 'dlls/ntdll/x86_64-windows/ntdll.dll', '--coff-exports')
if 'Name: wine_get_version\n' not in ntdll:
    sys.exit('Wine ntdll does not export wine_get_version')
kernel = inspect(obj / 'dlls/ntoskrnl.exe/x86_64-windows/ntoskrnl.exe', '--coff-exports')
exports = set(re.findall(r'^  Name: (\S+)', kernel, re.M))
files = sorted(p for p in Path('tree').rglob('*') if p.is_file())
if len(files) != 8:
    sys.exit('expected three controllers, four drivers and the image test DLL')
for path in files:
    report = inspect(path, '--file-headers', '--coff-imports', '--coff-exports')
    if path.suffix == '.sys':
        entry = re.search(r'AddressOfEntryPoint: (0x[0-9A-Fa-f]+)', report)
        driver = re.search(r'Name: DriverEntry\s+RVA: (0x[0-9A-Fa-f]+)', report)
        imports = set(re.findall(r'^  Symbol: (\S+)', report, re.M))
        if ('Subsystem: IMAGE_SUBSYSTEM_NATIVE' not in report or 'IMAGE_FILE_DLL (' not in report or
                not entry or not driver or not int(entry[1], 16) or entry[1] != driver[1] or
                re.findall(r'Import \{\s+Name: (\S+)', report) != ['ntoskrnl.exe'] or not imports or imports - exports):
            sys.exit(f'{path}: expected native DriverEntry and matching ntoskrnl imports; missing {sorted(imports - exports)}')
    elif path.suffix == '.dll':
        if 'Name: OrchardImageProbe\n' not in report:
            sys.exit(f'{path}: missing OrchardImageProbe')
    elif path.suffix != '.exe' or 'Subsystem: IMAGE_SUBSYSTEM_WINDOWS_CUI' not in report:
        sys.exit(f'{path}: expected a console executable')
PY

# Claim the destination only after all checks, including if two builds raced.
mkdir "$out"
mv tree/* "$out/"
echo "Built AMD64 notification fixtures for Wine $version: $out"
