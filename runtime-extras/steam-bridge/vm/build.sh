#!/usr/bin/env bash
# build.sh — builds FineWine's Steam bridge across a VM (README.md, "Steam games in a VM").
#
#   build.sh --lsteamclient-src <dir> --wine-src <dir> --wine-obj <dir> --llvm-mingw <dir> --out <dir>
#
#   --lsteamclient-src  lsteamclient as Wine builds it (Valve's tree with ours over it), whose
#                       lsteamclient.so goes with this bridge: the call table must be the same
#   --wine-src/--wine-obj  the runtime's Wine source and build trees (headers)
#   --llvm-mingw        an llvm-mingw toolchain (finewine-sources.lock pins it)
#
# Writes into <out>:
#   fwsteam-proxy, ntdll.so, fwsteam-send   Mac side (arm64)
#   fwsteam.exe                              guest helper (Windows on ARM)
#   guest/steamclient64.dll, guest/steamclient.dll   the stand-ins for x64 and 32-bit games
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MACOS_MIN="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
L= WSRC= WOBJ= T= OUT=
while [ $# -gt 0 ]; do
  case "$1" in
    --lsteamclient-src) L="$2"; shift 2 ;;
    --wine-src) WSRC="$2"; shift 2 ;;
    --wine-obj) WOBJ="$2"; shift 2 ;;
    --llvm-mingw) T="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
[ -n "$L" ] && [ -n "$WSRC" ] && [ -n "$WOBJ" ] && [ -n "$T" ] && [ -n "$OUT" ] || { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
die(){ echo "ERROR: $*" >&2; exit 1; }
[ -f "$L/unixlib_generated.h" ] || die "no lsteamclient tree at $L"
[ -x "$T/bin/x86_64-w64-mingw32-clang" ] || die "no llvm-mingw at $T"
[ -d "$WOBJ/include" ] || die "no Wine build tree at $WOBJ"

W="$OUT.work"
rm -rf "$W" "$OUT"; mkdir -p "$W/gen" "$W/mac" "$OUT/guest"

echo "call tables"
python3 -I "$HERE/gen_tables.py" "$L" "$W/gen"
BUILD_ID="$( { cat "$HERE"/protocol.h "$HERE"/*/*.c "$HERE"/standin/main.patch; grep FWS_TABLE_HASH "$W/gen/fws_tables.h"; } | shasum -a 256 | cut -c1-16)"
echo "build $BUILD_ID"

echo "fwsteam-proxy, ntdll.so, fwsteam-send (Mac)"
MAC=(-arch arm64 -mmacosx-version-min="$MACOS_MIN" -O2)
/usr/bin/clang++ "${MAC[@]}" -std=c++17 -w -c -o "$W/mac/tables.o" "$W/gen/fws_tables_mac.cpp" -I"$W/gen" -I"$L" \
  -I"$WOBJ/include" -I"$WSRC/include" -D__WINESRC__ -DSTEAM_API_EXPORTS -Dprivate=public -Dprotected=public -DWINE_UNIX_LIB
/usr/bin/clang "${MAC[@]}" -Wall -Wextra -Wno-unused-parameter -Werror=implicit-function-declaration -c -o "$W/mac/proxy.o" \
  "$HERE/proxy/fwsteam_proxy.c" -I"$HERE" -I"$W/gen"
/usr/bin/clang++ "${MAC[@]}" -o "$OUT/fwsteam-proxy" "$W/mac/proxy.o" "$W/mac/tables.o" -Wl,-rpath,@executable_path
/usr/bin/clang "${MAC[@]}" -Wall -Wextra -dynamiclib -install_name @rpath/ntdll.so -o "$OUT/ntdll.so" "$HERE/proxy/ntdll_stub.c"
/usr/bin/clang "${MAC[@]}" -Wall -Wextra -o "$OUT/fwsteam-send" "$HERE/send/fwsteam_send.c" -I"$HERE"
/usr/bin/clang "${MAC[@]}" -g -Wall -c -o "$W/mac/fake_guest.o" "$HERE/test/fake_guest.c" -I"$HERE" -I"$W/gen"
/usr/bin/clang++ "${MAC[@]}" -o "$W/fake_guest" "$W/mac/fake_guest.o" "$W/mac/tables.o"
for f in fwsteam-proxy ntdll.so fwsteam-send; do
  /usr/bin/strip -S -x "$OUT/$f" 2>/dev/null || true
  codesign --force --sign - "$OUT/$f" 2>/dev/null
done

echo "fwsteam.exe (Windows on ARM)"
"$T/bin/aarch64-w64-mingw32-clang" -municode -O2 -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers \
  -I"$HERE" -I"$W/gen" -DFWSTEAM_BUILD_ID="\"$BUILD_ID\"" -o "$OUT/fwsteam.exe" "$HERE/helper/fwsteam.c" \
  -lbcrypt -luser32 -ladvapi32 -s -Wl,--no-insert-timestamp

# The stand-ins: lsteamclient's Windows half, with its unix calls sent to the proxy.
CLANGINC="$(echo "$T"/lib/clang/*/include)"
for arch in x86_64 i686; do
  name=steamclient64.dll; [ "$arch" = i686 ] && name=steamclient.dll
  echo "$name ($arch)"
  P="$W/pe-$arch"; mkdir -p "$P/src"
  cp "$L/steamclient_main.c" "$P/src/"
  (cd "$P/src" && patch -s -p1 <"$HERE/standin/main.patch") || die "standin/main.patch does not apply to $L/steamclient_main.c"
  CC="$T/bin/$arch-w64-mingw32-clang"
  FL=(-I"$L" -I"$W/gen" -I"$HERE" -I"$WSRC/include" -I"$WSRC/include/msvcrt" -D_UCRT -D__WINESRC__ -DSTEAM_API_EXPORTS
      -Dprivate=public -Dprotected=public -D__WINE_PE_BUILD -DNDEBUG -nostdinc -isystem "$CLANGINC" -fno-strict-aliasing -O2 -w)
  srcs=(steam_input_manual.c steam_networking_manual.c steam_matchmaking_manual.c steamclient_generated.c)
  for f in "$L"/winISteam*.c; do srcs+=("$(basename "$f")"); done
  pids=()
  for f in "${srcs[@]}"; do "$CC" -c -o "$P/${f%.c}.o" "$L/$f" "${FL[@]}" & pids+=($!); done
  "$CC" -c -o "$P/steamclient_main.o" "$P/src/steamclient_main.c" "${FL[@]}" & pids+=($!)
  "$CC" -c -o "$P/fws_tables_pe.o" "$W/gen/fws_tables_pe.c" "${FL[@]}" & pids+=($!)
  "$CC" -c -o "$P/fws_standin.o" "$HERE/standin/fws_standin.c" "${FL[@]}" & pids+=($!)
  for p in "${pids[@]}"; do wait "$p" || die "compiling $name failed"; done
  { echo "EXPORTS"; grep -E '^[0-9@]+ +cdecl' "$L/lsteamclient.spec" | sed -E 's/^[0-9@]+ +cdecl +(-[a-z]+ +)*([A-Za-z_0-9]+)\(.*/    \2/'; } >"$P/exports.def"
  "$CC" -shared -o "$OUT/guest/$name" "$P"/*.o "$P/exports.def" -Wl,--kill-at -lws2_32 -luser32 -lntdll -ladvapi32 \
    -static-libgcc -Wl,--no-insert-timestamp -s
  for e in CreateInterface Steam_BGetCallback Steam_FreeLastCallback Steam_GetAPICallResult; do
    "$T/bin/llvm-objdump" -p "$OUT/guest/$name" | grep -q " $e\$" || die "$name does not export $e"
  done
done

# Nothing but Windows' own libraries in what runs in the guest.
for f in "$OUT/fwsteam.exe" "$OUT/guest/steamclient64.dll" "$OUT/guest/steamclient.dll"; do
  bad="$("$T/bin/llvm-objdump" -p "$f" | awk '/DLL Name:/{print $3}' | grep -viE '^(kernel32|user32|advapi32|ntdll|ws2_32|bcrypt|api-ms-win-crt-[a-z0-9-]+)\.dll$' || true)"
  [ -z "$bad" ] || die "$(basename "$f") imports $bad"
done
echo "$BUILD_ID" >"$OUT/BUILD_ID"
cp "$HERE/NOTICE" "$OUT/NOTICE"
ls -l "$OUT" "$OUT/guest"
