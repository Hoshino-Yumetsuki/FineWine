# SPDX-License-Identifier: LGPL-2.1-or-later
# Shared by the native and whole-Wine FEX builders. The native build consumes
# this order in full. Other targets select relevant patches from this order,
# never a second checkout of the patch files. The caller sets REPO, SRC and
# BUILD_DIR, the last two pointing to its private build tree.

# ARM-series patches that the runtime leaves out. The first two can't go into an ARM64X build:
# in ARM64EC code __x86_64__ is defined but x86 assembly does not assemble, and both add an x86
# `int3` stub to kernel32. The third is in Wine since 12.0-rc1 (48d67d33: NtDelayExecution's
# relative waits are a monotonic nanosleep); the series keeps it for the CrossOver ARM path
# (scripts/build-wine-arm.sh), which is still on Wine 11.21.
SKIP_ARM_PATCHES="
0009-HACK-kernel32-Spoof-GetProcAddress-of-KiUserApcDispa.patch
0010-HACK-kernel32-Lock-GetProcAddress-hack-to-when-neede.patch
0011-ntdll-Implement-NtDelayExecution-relative-wait-using.patch
"

patch_series(){
  local P="$REPO/patches/ARM" f LC_ALL=C
  for f in "$P"/stage2-dwproton/misc/*.patch \
           "$P"/stage2-dwproton/ace-core/*.patch \
           "$P"/stage1-macos/*.patch; do
    case "$SKIP_ARM_PATCHES" in *"$(basename "$f")"*) continue ;; esac
    printf '%s\n' "$f"
  done
  printf '%s\n' "$REPO"/patches/runtime/*.patch
}

# Wine's own logo, the wine glass (user32's IDI_WINLOGO, which Wine's dialogs, windows without
# an icon of their own and the Dock show), and winecfg's icon become FineWine's icon: Wine's own
# windows are FineWine's to the user (doc 55). Made from the app's icon exports, dark as the
# app's; with no exports (or no swift), Wine's logo stays.
place_finewine_icon(){
  local exports="$REPO/finewine-app/Resources/FW_Icon/Icon Exports" ico="$BUILD_DIR/finewine-logo.ico"
  if [ ! -s "$ico" ] || [ "$REPO/finewine-app/scripts/make-ico.swift" -nt "$ico" ]; then
    [ -d "$exports" ] && swift "$REPO/finewine-app/scripts/make-ico.swift" "$exports" Dark "$ico.tmp" >/dev/null 2>&1 &&
      mv "$ico.tmp" "$ico" || { rm -f "$ico.tmp"; echo "  ! no FineWine icon made; Wine's logo stays" >&2; return 0; }
  fi
  cp "$ico" "$SRC/dlls/user32/resources/oic_winlogo.ico"
  cp "$ico" "$SRC/programs/winecfg/winecfg.ico"
  echo "Wine's logo is FineWine's icon"
}

# Both native hosts compile the same Objective-C sources. This stage is
# deliberately separate from the AMD64 guest source export.
stage_mac_host(){
  local source="$REPO/runtime-extras/mac-host" dest="$1" name
  for name in FineWineMacHost.h FineWineMacHost.m FineWineMacKeys.h FineWineMacIdentity.h; do
    cp "$source/$name" "$dest/$name" || return 1
  done
}

finish_wine_sources(){
  # Generate protocol consumers from the exact series each target applied.
  ( cd "$SRC" && perl tools/make_requests )
  place_finewine_icon
}
