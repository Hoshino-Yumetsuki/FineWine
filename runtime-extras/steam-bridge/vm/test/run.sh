#!/usr/bin/env bash
# run.sh — tests the Steam bridge across a VM on the Mac, without a VM.
#
#   test/run.sh <bridge out dir> <lsteamclient.so>
#
# fwsteam-send against a fake receiver; fwsteam-proxy against the Steam client that is running
# here (it must be), as a 64-bit and as a 32-bit game, app 480 (Spacewar). build.sh leaves the
# fake guest in <out>.work.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:?bridge out dir}"; SO="${2:?lsteamclient.so}"
FAKE="$OUT.work/fake_guest"
[ -x "$FAKE" ] || { echo "no $FAKE: run build.sh first" >&2; exit 1; }
STEAM_LIB="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS"
pgrep -qx steam_osx || { echo "Steam is not running" >&2; exit 1; }

echo "== fwsteam-send"
tree="$(mktemp -d)"; mkdir -p "$tree/sub"
cp "$OUT/guest/"*.dll "$tree/"; head -c 70000 /dev/urandom >"$tree/sub/random.bin"
python3 -I "$HERE/fake_receiver.py" "$OUT/fwsteam-send" "$tree"
rm -rf "$tree"

# The proxy finds ntdll.so beside itself.
for bits in 64 32; do
  echo "== fwsteam-proxy, a $bits-bit game"
  SteamAppId=480 SteamGameId=480 STEAM_COMPAT_CLIENT_INSTALL_PATH="$STEAM_LIB" \
    "$FAKE" --proxy "$OUT/fwsteam-proxy" --lsteamclient "$SO" --bits "$bits" --socket "/tmp/fwsb-test-$$.sock"
done
echo "all bridge tests passed"
