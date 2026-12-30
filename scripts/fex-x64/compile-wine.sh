#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Offline Wine 12 cross build. OUTPUT is a new DESTDIR, not a Wine prefix.
#   compile-wine.sh --source SRC --runtime RUNTIME --dev DEV --output OUTPUT
set -euo pipefail
[[ $(/usr/bin/uname -sm) == 'Darwin arm64' && $(/usr/sbin/sysctl -in sysctl.proc_translated) != 1 ]] ||
    { echo 'compile-wine: native Apple Silicon macOS required' >&2; exit 1; }
script=$(/usr/bin/readlink -f "$0")
exec /usr/bin/arch -arm64 /usr/bin/python3 -IB "${script%/*}/toolchain/compile.py" "$@"
