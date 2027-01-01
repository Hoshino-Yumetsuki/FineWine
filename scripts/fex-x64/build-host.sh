#!/bin/bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# build-host.sh OUT -> bin/{fexdarwin-run,wsd}, lib/liblkd.a and licenses/fex-darwin/.
# FEX_DARWIN_SOURCE may point to a pinned voile-lkd checkout with fex and
# the four submodules below initialized. Only committed objects are read.
set -euo pipefail
export LC_ALL=C
unset CDPATH GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
export GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1

LKD_SHA=44a589cadcc783cbbeb66e929f9bbbad3ad3adf0  # Zagrios/voile-lkd
FEX_SHA=ea5cd565957966dd12e8404cd955861b459e332f  # Zagrios/FEX (Darwin port)
modules=(External/fmt External/unordered_dense External/xxhash External/range-v3)

die() { echo "build-host: $*" >&2; exit 1; }
[[ $# == 1 && -n $1 ]] || die 'usage: build-host.sh OUT'
[[ $(uname -s) == Darwin && $(uname -m) == arm64 && $(/usr/sbin/sysctl -in sysctl.proc_translated) != 1 ]] ||
    die 'requires native arm64 macOS, not Rosetta'

# OUT can already contain the guest payload and other packages' licenses.
# Reserve new subtrees only. Never follow an output symlink or replace a file.
parent=$(cd -P -- "$(dirname -- "$1")" && pwd)
out=$parent/$(basename -- "$1")
[[ ! -L $out ]] || die "output is a symlink: $out"
if [[ -d $out ]]; then out=$(cd -P -- "$out" && pwd); fi
licenses=$out/licenses/fex-darwin
for dir in "$out" "$out/licenses"; do
    [[ ! -L $dir && ( ! -e $dir || -d $dir ) ]] || die "not a plain directory: $dir"
done
for dest in "$out/bin" "$out/lib" "$licenses"; do
    [[ ! -e $dest && ! -L $dest ]] || die "refusing to replace $dest"
done
if [[ ${FEX_DARWIN_SOURCE+x} ]]; then
    [[ -n $FEX_DARWIN_SOURCE ]] || die 'empty FEX_DARWIN_SOURCE'
    checkout=$(cd -P -- "$FEX_DARWIN_SOURCE" && pwd)
    [[ $out != "$checkout" && $out != "$checkout/"* ]] || die 'output must be outside FEX_DARWIN_SOURCE'
    export GIT_ALLOW_PROTOCOL=  # A missing local object must fail, never fetch.
fi

for tool in cmake ninja python3 /usr/bin/{git,clang,clang++,ar,lipo,otool,tar,file,codesign,shasum,gzip}; do
    type -P "$tool" >/dev/null || die "missing build tool: $tool"
done
cmake=$(type -P cmake)
ninja=$(type -P ninja)
python=$(type -P python3)
for tool in "$cmake" "$ninja" "$python"; do
    # Python-installed Ninja can be a script rather than a Mach-O binary.
    if [[ $(/usr/bin/file -Lb "$tool") == Mach-O* ]]; then
        [[ " $(/usr/bin/lipo -archs "$tool") " == *' arm64'* ]] || die "not an arm64 tool: $tool"
    fi
done
"$python" -IB -c 'import platform, sys; sys.exit(platform.machine() != "arm64" or sys.version_info < (3, 9))' ||
    die 'requires native arm64 Python 3.9 or later'
"$cmake" --version
"$ninja" --version

work=$(/usr/bin/mktemp -d /tmp/finewine-fex-host.XXXXXXXX)
# The only deletion is this invocation's newly allocated scratch tree.
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
src=$work/src
core=$work/core
host=$work/host
archive=$work/lkd/lib/liblkd.a

# Never initialize, reset or run CMake in a supplied checkout. In fetch mode
# even the git working tree lives entirely inside our private scratch folder.
if [[ -z ${FEX_DARWIN_SOURCE:-} ]]; then
    checkout=$work/checkout
    /usr/bin/git init -q "$checkout"
    /usr/bin/git -C "$checkout" fetch --no-tags --depth 1 --no-recurse-submodules \
        https://github.com/Zagrios/voile-lkd.git "$LKD_SHA"
    /usr/bin/git -C "$checkout" checkout -q --detach --no-recurse-submodules "$LKD_SHA"
    /usr/bin/git -C "$checkout" submodule update --init --checkout --depth 1 -- fex
    /usr/bin/git -C "$checkout/fex" submodule update --init --checkout --depth 1 --jobs 4 -- "${modules[@]}"
fi

snapshot() {
    local repo=$1 pin=$2 dest=$3
    shift 3
    [[ -e $repo/.git && $(/usr/bin/git -C "$repo" rev-parse --verify HEAD) == "$pin" ]] ||
        die "expected checkout $repo at $pin"
    mkdir -p "$dest"
    /usr/bin/git -C "$repo" archive --format=tar "$pin" "$@" | /usr/bin/tar -xf - -C "$dest"
}
snapshot "$checkout" "$LKD_SHA" "$src" lkd fexdarwin wsd LICENSE NOTICE
[[ $(/usr/bin/git -C "$checkout" rev-parse "$LKD_SHA:fex") == "$FEX_SHA" ]] || die 'FEX gitlink mismatch'
snapshot "$checkout/fex" "$FEX_SHA" "$src/fex"
for module in "${modules[@]}"; do
    pin=$(/usr/bin/git -C "$checkout/fex" rev-parse --verify "$FEX_SHA:$module")
    snapshot "$checkout/fex/$module" "$pin" "$src/fex/$module"
done

# Reuse the per-page cache from the regular FineWine FEX build, but keep
# the Darwin fork's allocation and invalidation rules. Never patch the source checkout.
here=$(cd -P -- "$(dirname -- "$0")" && pwd)
"$python" -IB "$here/apply-finewine-cache.py" "$src/fex"
# Core changes must precede the compiler, not the later WSD-only patch pass.
for patch in "$here"/../../patches/fex-darwin/core/*.patch; do
    /usr/bin/git -C "$src/fex" apply -p1 "$patch"
done
# Apply the kernel series to the exported LKD before building liblkd.a.
for patch in "$here"/../../patches/fex-darwin/kernel/*.patch; do
    echo "Applying kernel/${patch##*/}"
    /usr/bin/git -C "$src" apply -p1 "$patch"
done

unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS CMAKE_TOOLCHAIN_FILE CMAKE_PREFIX_PATH
export CMAKE_BUILD_PARALLEL_LEVEL=4
common=(-G Ninja "-DCMAKE_MAKE_PROGRAM=$ninja" -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
        -DCMAKE_C_COMPILER=/usr/bin/clang)
"$cmake" -S "$src/lkd" -B "$work/lkd" "${common[@]}"
"$cmake" --build "$work/lkd" --parallel 4 --target lkd
[[ -s $archive && $(/usr/bin/lipo -archs "$archive") == arm64 && -n $(/usr/bin/ar -t "$archive") ]] ||
    die 'expected a nonempty arm64 liblkd.a'

# Match fexdarwin/scripts/build.sh. Stage 2 links the bundled static archives
# by path; finding Homebrew's fmt, for example, removes the Ninja fmt target.
common+=(-DCMAKE_CXX_COMPILER=/usr/bin/clang++)
"$cmake" -S "$src/fex" -B "$core" "${common[@]}" \
    -DCMAKE_DISABLE_FIND_PACKAGE_fmt=ON -DCMAKE_DISABLE_FIND_PACKAGE_unordered_dense=ON \
    -DCMAKE_DISABLE_FIND_PACKAGE_xxhash=ON -DCMAKE_DISABLE_FIND_PACKAGE_range-v3=ON \
    -DENABLE_LTO=OFF -DENABLE_FEX_ALLOCATOR=OFF -DENABLE_JEMALLOC_GLIBC_ALLOC=OFF \
    -DBUILD_TESTING=OFF -DBUILD_THUNKS=OFF -DBUILD_FEXCONFIG=OFF -DENABLE_CCACHE=OFF \
    -DENABLE_GDB_SYMBOLS=OFF -DENABLE_ASSERTIONS=OFF -DENABLE_OFFLINE_TELEMETRY=OFF \
    -DOVERRIDE_VERSION="FEX-${FEX_SHA:0:9}-darwin" -DOVERRIDE_HASH="$FEX_SHA" \
    -DPython_EXECUTABLE="$python"
grep -qx 'HAS_CLANG_PRESERVE_ALL:INTERNAL=1' "$core/CMakeCache.txt" || die 'FEX host requires clang preserve_all'
"$cmake" --build "$core" --parallel 4 --target FEXCore FEXCore_Base JemallocDummy cephes_128bit softfloat_3e fmt xxhash

# Configure the upstream host target directly to keep all build trees separate.
"$cmake" -S "$src/fexdarwin" -B "$host" "${common[@]}" -DFEX_ASSERTIONS=OFF \
    -DFEX_SOURCE_DIR="$src/fex" -DFEX_BUILD_DIR="$core" -DLKD_DIR="$src/lkd" -DLKD_LIB="$archive"
"$cmake" --build "$host" --parallel 4 --target fexdarwin-run

# Use the same child-surface protocol as the x64 Wine user driver. Apply to
# the exported copy, never to the upstream working tree or FineWine itself.
cp "$here/finewine-surface.h" "$here/finewine-menu.h" "$here/finewine-progress.h" "$src/wsd/"
REPO=$(cd -P -- "$here/../.." && pwd)
. "$here/../lib/wine-series.sh"
stage_mac_host "$src/wsd"
cp "$REPO/runtime-extras/mac-host/FineWineShaderIPC.h" "$src/wsd/"
/bin/bash "$here/stage-overlay.sh" "$src/wsd"
cp "$REPO/runtime-extras/mac-host/FineWineMenus.h" "$src/wsd/"
/bin/bash "$here/stage-menus.sh" "$src/wsd"
/bin/bash "$here/stage-progress.sh" "$src/wsd"
/bin/bash "$here/stage-alerts.sh" "$src/wsd"
/bin/bash "$here/stage-files.sh" "$src/wsd"
/bin/bash "$here/stage-pickers.sh" "$src/wsd"
/bin/bash "$here/stage-dock.sh" "$src/wsd"
/bin/bash "$here/stage-tray.sh" "$src/wsd"
/bin/bash "$here/stage-display-policy.sh" "$src/wsd"
/bin/bash "$here/stage-native-shell.sh" "$src/wsd"
# Extract only the shared header added to the standard Wine patch series.
/usr/bin/git -C "$src" apply --include='dlls/winemac.drv/finewine_display.h' \
    "$here/../../patches/runtime/0282-winemac-share-screen-geometry.patch"
cp "$src/dlls/winemac.drv/finewine_display.h" "$src/wsd/"
for patch in "$here"/../../patches/fex-darwin/host/*.patch; do
    /usr/bin/git -C "$src" apply -p1 "$patch"
done

if [[ -n ${WINE_SRC_DIR:-} ]]; then
    /bin/bash "$here/stage-controllers.sh" "$src/wsd"
fi

# Upstream wsd/build.sh writes bin/wsd beside its sources. Run it only on the
# private snapshot, with Apple's clang and codesign, not the caller's checkout.
PATH=/usr/bin:/bin:/usr/sbin:/sbin MACOSX_DEPLOYMENT_TARGET=15.0 /bin/sh "$src/wsd/build.sh"

# Inspect both executables without starting them. Reject universal binaries,
# translated execution support, virtualization frameworks and non-system paths.
for bin in "$host/fexdarwin-run" "$src/wsd/bin/wsd"; do
    [[ -f $bin && -x $bin && ! -L $bin && $(/usr/bin/lipo -archs "$bin") == arm64 &&
       $(/usr/bin/file -b "$bin") == 'Mach-O 64-bit executable arm64' ]] || die "not a thin arm64 executable: $bin"
    /usr/bin/otool -L "$bin" | awk '
        NR == 1 { next }
        tolower($1) ~ /rosetta|\/oah\/|\/(lib)?(virtualization|hypervisor)(\.|$)/ ||
        $1 !~ /^\/(usr\/lib|System\/Library\/Frameworks)\// || $1 ~ /\/\.\.\// {
            print "forbidden dependency: " $0 > "/dev/stderr"; bad = 1
        }
        END { exit (bad || NR < 2) }
    ' || die "invalid host dependencies: $bin"
done

# Claim each new subtree without -p, even if another build raced the preflight.
for dir in "$out" "$out/licenses"; do
    [[ ! -L $dir && -d $dir ]] || mkdir "$dir"
done
mkdir "$licenses"
(
    cd "$src"
    for file in LICENSE NOTICE lkd/NOTICE lkd/src/*/NOTICE; do
        mkdir -p "$licenses/voile-lkd/$(dirname "$file")"
        cp "$file" "$licenses/voile-lkd/$file"
    done
    cd fex
    for file in LICENSE External/{fmt,unordered_dense,xxhash,cephes,tiny-json}/LICENSE External/range-v3/LICENSE.txt; do
        mkdir -p "$licenses/FEX/$(dirname "$file")"
        cp "$file" "$licenses/FEX/$file"
    done
    mkdir "$licenses/FEX/External/SoftFloat-3e"
    sed -n '1,/^===.*\*\//p' External/SoftFloat-3e/src/extF80_add.c > "$licenses/FEX/External/SoftFloat-3e/LICENSE"
)
mkdir "$out/lib"
install -m 644 "$archive" "$out/lib/liblkd.a"
mkdir "$out/bin"
if [[ -n ${WINE_SRC_DIR:-} ]]; then
    cp "$src/wsd/dualsense-notices.txt" "$licenses/"
fi
install -m 755 "$host/fexdarwin-run" "$src/wsd/bin/wsd" "$out/bin/"
echo "Built $out/bin/fexdarwin-run, $out/bin/wsd and $out/lib/liblkd.a"
