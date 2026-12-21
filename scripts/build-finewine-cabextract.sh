#!/usr/bin/env bash
# Install the Mac tool Winetricks uses for Microsoft cabinet files. The upstream archive
# includes libmspack; the result must not depend on a Homebrew installation.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:?usage: build-finewine-cabextract.sh <destination>}"
. "$REPO/scripts/lib/sources-lock.sh"; lock_load

CACHE="${BUILD_DIR:-$REPO/build}/cabextract"
NAME="cabextract-$CABEXTRACT_VERSION"
ARCHIVE="$CACHE/$NAME.tar.gz"
URL="https://www.cabextract.org.uk/$NAME.tar.gz"
mkdir -p "$CACHE"
WORK="$(mktemp -d "$CACHE/build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
if [ ! -f "$ARCHIVE" ]; then
  curl -fsSL "$URL" -o "$WORK/archive"
  mv "$WORK/archive" "$ARCHIVE"
fi
got="$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)"
[ "$got" = "$CABEXTRACT_SHA256" ] || { echo "cabextract: checksum mismatch for $ARCHIVE" >&2; exit 1; }
tar xzf "$ARCHIVE" -C "$WORK"
cmp "$WORK/$NAME/COPYING" "$REPO/LICENSE" || { echo 'Update the cabextract licence in collect-licenses.py' >&2; exit 1; }
(
  cd "$WORK/$NAME"
  export MACOSX_DEPLOYMENT_TARGET=26.0 CC='/usr/bin/clang -arch arm64' CFLAGS='-O2'
  ./configure --disable-dependency-tracking --without-external-libmspack
  make -j"${JOBS:-$(sysctl -n hw.ncpu)}" cabextract
) > "$CACHE/build.log" 2>&1 || { tail -n 50 "$CACHE/build.log" >&2; exit 1; }
DEST="$OUT/share/finewine/licenses/cabextract"
mkdir -p "$OUT/bin" "$DEST"
install -m 755 "$WORK/$NAME/cabextract" "$OUT/bin/cabextract"
codesign --force --sign - "$OUT/bin/cabextract"
cp "$WORK/$NAME/COPYING" "$WORK/$NAME/AUTHORS" "$ARCHIVE" "$0" "$DEST/"
echo "$NAME: $OUT/bin/cabextract"
