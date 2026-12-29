#!/usr/bin/env bash
# Usage: bash tests/runtime/service-notification-checks.sh RT SRC OBJ
set +x
set -euo pipefail
unset CDPATH
[ "$#" -eq 3 ] || { echo 'usage: service-notification-checks.sh RT SRC OBJ' >&2; exit 2; }
rt=$(cd "$1" && pwd -P)
src=$(cd "$2" && pwd -P)
obj=$(cd "$3" && pwd -P)
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$here/../.." && pwd -P)
umask 077
mkdir -p "$repo/build"
work=$(mktemp -d "$repo/build/service-notification.XXXXXXXX")
export HOME="$work/home" TMPDIR="$work/tmp" WINEPREFIX="$work/pfx"

fail() { printf 'service-notification: %s\n' "$*" >&2; exit 1; }
run() {
    local debug=$1; shift
    # env -i drops caller overrides, including WINELOADER and FINEWINE_LOADER.
    /usr/bin/perl -e 'alarm 45; exec @ARGV or die $!' /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$HOME" CFFIXED_USER_HOME="$HOME" TMPDIR="$TMPDIR/" DYLD_FALLBACK_LIBRARY_PATH="$rt/lib" \
        WINEPREFIX="$WINEPREFIX" WINESERVER="$rt/bin/wineserver" WINEDEBUG="$debug" MVK_CONFIG_LOG_LEVEL=1 \
        FINEWINE_DOCK_NAMES=0 FINEWINE_GAME_PRESENCE=0 \
        WINEDLLOVERRIDES='winedbg.exe=d;winemenubuilder.exe=d;mscoree=d;mshtml=d' "$@" </dev/null
}
server() { run -all "$rt/bin/wineserver" "$@"; }
cleanup() {
    # Drop any failed probe's capture even if server shutdown fails.
    rm -f "$work"/probe-*.log
    if [ -d "$WINEPREFIX" ]; then
        if ! server -k 2>/dev/null || ! server -w; then
            server -k9 2>/dev/null || :
            server -w || return 1
        fi
    fi
    rm -rf "$work"
}
trap cleanup EXIT
chmod 700 "$work"
mkdir "$HOME" "$TMPDIR"
cd "$work"

flags=(-std=c11 -O2 -Wall -Wextra -Werror -mconsole)
"$rt/bin/winegcc" -b aarch64-windows --cc-cmd=clang -isystem "$src/include/msvcrt" \
    -isystem "$src/include" -isystem "$obj/include" -L"$rt/lib/wine/aarch64-windows" \
    "${flags[@]}" -o probe-arm64.exe "$here/service-notification.c"
archs=(arm64)
x64="$repo/build/llvm-mingw/bin/x86_64-w64-mingw32-clang"
[ -x "$x64" ] || x64=$(command -v x86_64-w64-mingw32-gcc || command -v x86_64-w64-mingw32-clang || :)
if [ -n "$x64" ]; then
    "$x64" "${flags[@]}" -o probe-x64.exe "$here/service-notification.c"
    archs+=(x64)
else
    echo 'service-notification: skipping x64 (no MinGW compiler)'
fi

# Pre-create dosdevices so Wine never creates the default host-root Z: link.
check_prefix() {
    set -- "$WINEPREFIX"/dosdevices/[a-zA-Z]:
    [ "$#" -eq 1 ] && [ "$1" = "$WINEPREFIX/dosdevices/c:" ] && [ "$(readlink "$1")" = ../drive_c ] ||
        fail 'expected only the private C: drive'
    [ ! -e "$WINEPREFIX/.finewine-apps" ] && [ ! -L "$WINEPREFIX/.finewine-apps" ] ||
        fail 'unexpected .finewine-apps entry in the private prefix'
}
mkdir -p "$WINEPREFIX/drive_c" "$WINEPREFIX/dosdevices"
ln -s ../drive_c "$WINEPREFIX/dosdevices/c:"
cd "$WINEPREFIX/drive_c"
check_prefix
run -all "$rt/bin/wine" wineboot --init >/dev/null 2>&1 || fail 'wineboot failed'
server -w
[ -f "$WINEPREFIX/.update-timestamp" ] || fail 'incomplete prefix'
check_prefix
cp "$work"/probe-*.exe .
# Keep the private server alive across probes.
server -p90

# Check the private capture, including silent cases, without echoing raw output.
# The probe flushes each marker before entering NtRaiseHardError on the same stderr.
check_output() {
    /usr/bin/perl -we '
        use strict;
        my $mode = shift;
        my $layout = $mode eq "layout";
        my $enabled = $layout || $mode =~ /\A(?:match|different|layout-off|layout-invalid)\z/;
        my $code = $mode eq "different" ? "different" : "match";
        # Independent UTF-16 byte counts, not character counts or inferred terminators.
        sub header {
            my ($length, $maximum, $buffer) = @_;
            $maximum //= $length;
            $buffer //= "non-null";
            return "slot0=non-null length=$length maximum=$maximum buffer=$buffer";
        }
        my $english = header(122);
        my @cases = (
            ["english", $code, $english], ["unreadable-caption", $code, $english],
            ["spare-capacity", $code, header(122, 124)], ["chinese", $code, header(64)],
            ["wrong-status"], ["wrong-mask"],
            ["null-array", "unreadable", "array=null"],
            ["unreadable-array", "unreadable", "array=unreadable"],
            ["partial-array", "unreadable", "array=unreadable"],
            ["null-header", "unreadable", "slot0=null"],
            ["unreadable-header", "unreadable", "slot0=non-null header=unreadable"],
            ["partial-header", "unreadable", "slot0=non-null header=unreadable"],
            ["bounded-header", $code, $english],
            ["null-text", "unreadable", header(122, 122, "null")],
            ["unreadable-text", "unreadable", $english],
            ["unreadable-tail", "unreadable", header(124)],
            ["odd-length", "odd-length", header(121, 122)],
            ["length-over-max", "over-capacity", header(122, 120)],
            ["long-text", "oversized", header(65534)],
            ["no-code", "none", header(88)], ["ambiguous", "ambiguous", header(106)],
            ["no-capacity", "no-capacity", header(122, 0)],
            ["odd-capacity", "none", header(4, 5)], ["empty-header", "none", header(0, 0, "null")],
            ["short-count"], ["long-count"],
            ["digit-prefix", "different", header(54)], ["digit-suffix", "different", header(54)],
            ["embedded-nul", "none", header(94)], ["past-length", "none", header(40, 122)]
        );
        sub line {
            my $s = <STDIN> // "";
            $s =~ s/\r?\n\z//;
            return $s;
        }
        my $n = 0;
        for my $case (@cases) {
            my ($name, $want, $summary) = @$case;
            my $marker = sprintf "%02d %s", ++$n, $name;
            die "unexpected output or missing marker before $marker\n" unless line() eq $marker;
            next unless $enabled && defined $want;
            $want = $layout ? "layout: $summary" : "code: $want";
            my $msg = "trace:servicenotify:NtRaiseHardError Service notification $want.";
            die "$marker: expected $want\n" unless line() =~ /\A *[0-9]+\.[0-9]{3}:[0-9a-f]{4,}:[0-9a-f]{4,}:\Q$msg\E\z/;
        }
        die "unexpected output or missing summary\n" unless line() eq "$n calls, 0 failures" && !defined(<STDIN>);
    ' "$1"
}

probe() {
    local arch=$1 mode=$2 debug=$3; shift 3
    # Descendants can keep stderr open. Read a separate regular file per run
    # after the probe returns, without waiting for those handles to close.
    local output="$work/probe-$arch-$mode.log"
    run "$debug" "$@" "$rt/bin/wine" "C:\\probe-$arch.exe" >"$output" 2>&1 || fail "$arch / $mode: probe failed"
    check_output "$mode" <"$output" || fail "$arch / $mode: output mismatch"
    rm -f "$output"
    check_prefix
}
trace=-all,+timestamp,+pid,trace+servicenotify
for arch in "${archs[@]}"; do
    probe "$arch" match      "$trace" FINEWINE_SERVICE_CODE=12-345678-910
    probe "$arch" different  "$trace" FINEWINE_SERVICE_CODE=11-345678-911
    probe "$arch" unset      "$trace"
    probe "$arch" empty      "$trace" FINEWINE_SERVICE_CODE=
    probe "$arch" invalid    "$trace" FINEWINE_SERVICE_CODE=12-34567x-910
    probe "$arch" bad-prefix "$trace" FINEWINE_SERVICE_CODE=x12-345678-910
    probe "$arch" bad-suffix "$trace" FINEWINE_SERVICE_CODE=12-345678-910x
    probe "$arch" trace-off  -all    FINEWINE_SERVICE_CODE=12-345678-910
    # Only an exact 1 opts into header-only output, still behind both original gates.
    probe "$arch" layout         "$trace" FINEWINE_SERVICE_LAYOUT=1  FINEWINE_SERVICE_CODE=12-345678-910
    probe "$arch" layout-off     "$trace" FINEWINE_SERVICE_LAYOUT=0  FINEWINE_SERVICE_CODE=12-345678-910
    probe "$arch" layout-invalid "$trace" FINEWINE_SERVICE_LAYOUT=1x FINEWINE_SERVICE_CODE=12-345678-910
    probe "$arch" layout-alone   "$trace" FINEWINE_SERVICE_LAYOUT=1
    probe "$arch" layout-bad     "$trace" FINEWINE_SERVICE_LAYOUT=1  FINEWINE_SERVICE_CODE=12-34567x-910
    probe "$arch" layout-silent  -all    FINEWINE_SERVICE_LAYOUT=1  FINEWINE_SERVICE_CODE=12-345678-910
    printf 'service-notification: %s passed\n' "$arch"
done
