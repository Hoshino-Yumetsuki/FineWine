#!/bin/sh
# SPDX-License-Identifier: LGPL-2.1-or-later
# Pass the prepared wsd/ source directory. No server or audio libraries run.
set -eu
umask 077
src=$(cd -P "${1:?expected prepared wsd/}" && pwd)
here=$(cd -P "$(dirname "$0")" && pwd)
case ${2:-} in '') optout=pin ;; --baseline) optout=follow ;; *) exit 2 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/audio-follow.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
export HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" CLANG_MODULE_CACHE_PATH="$work/modules"
/usr/bin/clang -arch arm64 -fobjc-arc -O2 -Wall -Werror -Wno-deprecated-declarations -fno-autolink \
    -I "$src" "$here/fex-audio-follow.m" "$src/FineWineMacHost.m" -o check \
    -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon \
    -framework IOKit -framework UserNotifications
/usr/bin/nm -u check > imports
/usr/bin/otool -L check > links
if grep -E '_(Audio|AUGraph|AUNode|MusicDevice)|AVAudio|/(CoreAudio|AudioToolbox|AudioUnit)\.framework/' imports links; then
    echo 'refusing real audio dependencies' >&2
    exit 1
fi
echo 'synthetic: no direct audio imports or libraries'
unset FINEWINE_AUDIO_FOLLOW_OUTPUT
for entry in "unset:follow" "1:follow" "0:$optout" "0legacy:$optout" "empty:follow"; do
    setting=${entry%:*}
    printf 'FINEWINE_AUDIO_FOLLOW_OUTPUT=%s ' "$setting"
    case $setting in
        unset) ./check follow ;;
        empty) FINEWINE_AUDIO_FOLLOW_OUTPUT='' ./check follow ;;
        *) FINEWINE_AUDIO_FOLLOW_OUTPUT="$setting" ./check "${entry#*:}" ;;
    esac
done
