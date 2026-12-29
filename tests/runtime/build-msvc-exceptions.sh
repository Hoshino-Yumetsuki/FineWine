#!/usr/bin/env bash
# Build x64 FH3 and FH4 probes without an installed Windows SDK or a MinGW C++ runtime.
set -euo pipefail
src=${1:?expected Wine source tree}
out=${2:?expected new output directory}
mkdir "$out"

# Wine supplies the type_info vtable in its import library, not as a DLL
# export. Build that object for x64; the packaged archive targets ARM64X.
flags=(--target=x86_64-pc-windows-msvc -ffreestanding -nostdinc -D__WINESRC__ -D__WINE_PE_BUILD
       -isystem "$src/include/msvcrt" -isystem "$src/include" -isystem "$(clang -print-resource-dir)/include")
clang "${flags[@]}" -c "$src/dlls/vcruntime140/typeinfo.c" -o "$out/typeinfo.obj"
clang "${flags[@]}" -std=c++17 -O2 -Wall -Wextra -Werror -fexceptions -fcxx-exceptions \
    -c "$(dirname "$0")/msvc-exceptions.cpp" -o "$out/throw.obj"
llvm-readobj --unwind "$out/throw.obj" >"$out/unwind.txt"
if ! grep -q 'Handler: __CxxFrameHandler3' "$out/unwind.txt"; then
    printf '%s\n' 'Missing x64 C++ FH3 unwind records' >&2
    exit 1
fi

implib() {
    local name=$1
    shift
    # Separate UCRT archives keep the FH4 provider independent of link order.
    printf '%s\n' "LIBRARY ${name%-fh4}.dll" EXPORTS "$@" >"$out/$name.def"
    llvm-dlltool -m i386:x86-64 -d "$out/$name.def" -l "$out/$name.lib"
}
implib kernel32 CreateThread GetExitCodeThread CloseHandle ExitProcess WaitForSingleObject GetStdHandle WriteFile lstrcmpA
implib vcruntime140 _CxxThrowException __CxxFrameHandler3
implib msvcp140 '?_Xout_of_range@std@@YAXPEBD@Z'
implib ucrtbase free
implib ucrtbase-fh4 free __CxxFrameHandler4
link=(lld-link /machine:x64 /subsystem:console /entry:start /nodefaultlib
      "$out/typeinfo.obj" "$out/kernel32.lib" "$out/vcruntime140.lib")
"${link[@]}" /out:"$out/msvc-exceptions.exe" "$out/throw.obj" "$out/msvcp140.lib" "$out/ucrtbase.lib"

# Exercise the two implementations separately. The compiler-generated throw
# and the outer FH3 fallback are identical in both programs.
clang "${flags[@]}" -std=c++17 -O2 -Wall -Wextra -Werror -fexceptions -fcxx-exceptions \
    -c "$(dirname "$0")/msvc-fh4.cpp" -o "$out/caller.obj"
clang --target=x86_64-pc-windows-msvc -c "$(dirname "$0")/msvc-fh4.S" -o "$out/frames.obj"
llvm-readobj --unwind "$out/frames.obj" >"$out/frames.txt"
if [ "$(grep -c 'Handler: __CxxFrameHandler4' "$out/frames.txt")" != 4 ]; then
    printf '%s\n' 'Missing x64 FH4 unwind records' >&2
    exit 1
fi
implib vcruntime140_1 __CxxFrameHandler4
"${link[@]}" /out:"$out/fh4-vcruntime.exe" "$out/caller.obj" "$out/frames.obj" \
    "$out/vcruntime140_1.lib" "$out/ucrtbase.lib"
"${link[@]}" /out:"$out/fh4-ucrtbase.exe" "$out/caller.obj" "$out/frames.obj" "$out/ucrtbase-fh4.lib"
