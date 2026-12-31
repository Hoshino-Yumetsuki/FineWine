# FineWine’s Mac hosts

Edit [FineWineMacHost.h](FineWineMacHost.h) and [FineWineMacHost.m](FineWineMacHost.m)
here, not in a build tree. `stage_mac_host` in [wine-series.sh](../../scripts/lib/wine-series.sh)
copies them into two native arm64 builds. The hosts share source, not a
library. Neither file goes into the AMD64 Wine guest.

- **Wine (MRC).** [build-finewine-runtime.sh](../../scripts/build-finewine-runtime.sh)
  stages the files in `dlls/winemac.drv` before configure. Runtime patch
  `0287` adds the source to `winemac.so` and uses it from `cocoa_window.m`
  and `cocoa_app.m`. Patch `0288` shares the menu commands.
- **Darwin FEX (ARC).** [build-host.sh](../../scripts/fex-x64/build-host.sh)
  stages the files in the exported `wsd/`. Host patches `0005` and `0006`
  build them into the window server and wire up its menus.
  [build.py](../../scripts/fex-x64/build.py) uses
  [menu-resources.py](../../scripts/fex-x64/menu-resources.py) to turn Wine’s
  `winemac.rc` and PO catalogs into bundle resources before signing.

Share the Metal layer’s opacity override and reset, magnification filter and
scale, rounded-corner rules, HUD switch and common menu commands. Keep the
choice of layer, window ownership, focus, input, menu targets and presentation
in each host. Camera geometry comes separately from `finewine_display.h`
(runtime `0282`). WSD’s full-screen backdrop is not a native Wine full-screen
Space. A shared menu command does not give WSD every Wine menu or shortcut.

## Checking a change

Refresh both staged copies first. From the repository root, use a patched
Wine source tree (`WINE_SRC`), its configured ARM build (`WINE_OBJ`) and a
patched WSD source directory (`WSD_SRC`, the directory containing `wsd.m`).

```sh
make -C "$WINE_OBJ" dlls/winemac.drv/winemac.so
nm -u "$WINE_OBJ/dlls/winemac.drv/winemac.so" | awk '/FWMac/ { print; bad=1 } END { exit bad }'
WINE_SRC_DIR="$WINE_SRC" python3 -IB tests/test-fex-x64-menus.py

# In a graphical macOS session, each test samples its own window.
tests/winemac/run-metal-alpha.sh "$WINE_SRC"       # MRC: alpha and reset
tests/winemac/run-fex-presentation.sh "$WSD_SRC"   # ARC: first frame, edges, scale and full-screen geometry
```

The menu test checks resources and packaging order, not live actions. Check
that commands reach the intended window and that a HUD change applies to
existing and newly created layers. Neither pixel test runs a Windows application.
