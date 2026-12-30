#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Build-time only: export FineWine's font replacements without building the app.
set -euo pipefail
if [[ $# != 1 || -z $1 ]]; then
    echo 'usage: export-fonts.sh OUTPUT.reg' >&2
    exit 2
fi
if [[ -e $1 || -L $1 ]]; then
    echo "export-fonts: output already exists: $1" >&2
    exit 1
fi

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
core="$here/../../finewine-app/Sources/FineWineCore"
work=$(mktemp -d "${TMPDIR:-/tmp}/finewine-fonts.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
/usr/bin/swiftc -parse-as-library -module-cache-path "$work/modules" \
    "$core/WindowsFormats/Registry.swift" "$core/Prefixes/CJKFonts.swift" \
    "$here/export-fonts.swift" -o "$work/export-fonts"
"$work/export-fonts" "$1"
