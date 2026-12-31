#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Cross-compile only. Publish a fresh two-file C: overlay for fex-x64-work-items.py.
set -euo pipefail
umask 077
unset CDPATH
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
die() { echo "driver-work-item-build: $*" >&2; exit 1; }
fixture=driver-work-item
if [[ ${1:-} == --token ]]; then fixture=driver-token; shift; fi
[[ $# == 3 && -n $1 && -n $2 && -n $3 ]] || die 'usage: LLVM_MINGW=... driver-work-item-build.sh [--token] WINE_SRC WINE_OBJ NEW_C_TREE'
: "${LLVM_MINGW:?set LLVM_MINGW to the native LLVM-MinGW root}"
[[ $(uname -sm) == 'Darwin arm64' ]] || die 'requires native Apple Silicon macOS'
here=$(cd -P -- "$(dirname -- "$0")" && pwd)
src=$(cd -P -- "$1" && pwd)
obj=$(cd -P -- "$2" && pwd)
bin=$(cd -P -- "$LLVM_MINGW/bin" && pwd)
parent=$(cd -P -- "$(dirname -- "$3")" && pwd)
out=$parent/$(basename -- "$3")
[[ ! -e $out && ! -L $out ]] || die "output already exists: $out"
for input in "$src" "$obj" "${bin%/bin}"; do [[ $out != "$input/"* ]] || die "output inside $input"; done
for tool in clang ld.lld llvm-readobj; do lipo "$bin/$tool" -verify_arch arm64 || die "missing arm64 $tool"; done

version=$(sed -n 's/^Wine version \(12\.[0-9].*\)$/\1/p' "$src/VERSION")
[[ -n $version ]] && grep -Fxq "#define PACKAGE_VERSION \"$version\"" "$obj/include/config.h" || die 'expected matching Wine 12 trees'
srcdir=$(sed -n 's/^srcdir = //p' "$obj/Makefile")
[[ -n $srcdir ]] && (cd "$obj" && [[ $srcdir -ef $src ]]) || die 'Wine source/object mismatch'
grep -Fxq 'HOST_ARCH = x86_64' "$obj/Makefile" && grep -Eq '^PE_ARCHS = +x86_64 *$' "$obj/Makefile" || die 'need x86_64-only Wine'
kernel=$obj/dlls/ntoskrnl.exe/x86_64-windows
work=$(mktemp -d "$parent/.work-item.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT TERM HUP
cd "$work"
export HOME=$work TMPDIR=$work
drivers=windows/system32/drivers
mkdir -p "c/$drivers"
cc=(/usr/bin/env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" LC_ALL=C /usr/bin/arch -arm64 "$bin/clang"
    --target=x86_64-w64-mingw32 -DFINEWINE_FEX_X64_TEST=1 -std=c11 -O2 -Wall -Wextra -Werror
    -fno-strict-aliasing -s -Wl,--no-insert-timestamp,--threads=1)
if [[ $fixture == driver-token ]]; then cc+=(-DDRIVER_TOKEN); fi
"${cc[@]}" -DDRIVER_WORK_ITEM_KERNEL -isystem "$src/include/msvcrt" -isystem "$src/include" -isystem "$obj/include" \
    -fno-stack-protector -nostdlib -shared -Wl,--subsystem,native,--entry,DriverEntry "$here/driver-work-item.c" \
    "$kernel/libntoskrnl.a" "$obj/libs/winecrt0/x86_64-windows/libwinecrt0.a" -o "c/$drivers/$fixture.sys"
"${cc[@]}" -mconsole "$here/driver-work-item.c" -ladvapi32 -o "c/$fixture.exe"

# Reuse the runner's PE32+, subsystem, entry point and exact tree checks.
/usr/bin/python3 -IB - "$here/fex-x64-drivers.py" "$bin/llvm-readobj" "$kernel/ntoskrnl.exe" "$fixture" <<'PY'
from pathlib import Path
import re, runpy, subprocess, sys

helpers = runpy.run_path(sys.argv[1])
fixture = sys.argv[4]
name = helpers['DRIVERS'] + fixture + '.sys'
helpers['fixtures'](Path('c'), (fixture + '.exe', name))
tool = ['/usr/bin/arch', '-arm64', sys.argv[2], '--coff-exports']
exports = set(re.findall(r'^  Name: (\S+)', subprocess.check_output([*tool, sys.argv[3]], text=True), re.M))
report = subprocess.check_output([*tool, '--file-headers', '--coff-imports', Path('c') / name], text=True)
entry = re.search(r'AddressOfEntryPoint: (0x[0-9A-Fa-f]+)', report)
driver = re.search(r'Name: DriverEntry\s+RVA: (0x[0-9A-Fa-f]+)', report)
imports = set(re.findall(r'^  Symbol: (\S+)', report, re.M))
if not entry or not driver or entry[1] != driver[1] or 'IMAGE_FILE_DLL (' not in report:
    sys.exit('expected a native driver DLL with DriverEntry as entry point')
if re.findall(r'Import \{\s+Name: (\S+)', report) != ['ntoskrnl.exe'] or imports - exports:
    sys.exit(f'expected Wine kernel imports only; missing {sorted(imports - exports)}')
if fixture == 'driver-token':
    if 'ZwQueryInformationToken' not in exports:
        sys.exit('missing Wine kernel export ZwQueryInformationToken')
    required = {'SeQueryInformationToken', 'ExFreePool', 'PsReferencePrimaryToken', 'PsDereferencePrimaryToken'}
else:
    required = {'ExQueueWorkItem'}
if required - imports:
    sys.exit(f'missing static Wine kernel imports: {sorted(required - imports)}')
PY
mkdir "$out"
mv c/* "$out/"
echo "Built AMD64 $fixture fixtures for Wine $version: $out"
