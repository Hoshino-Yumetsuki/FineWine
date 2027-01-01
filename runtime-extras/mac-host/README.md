# FineWine’s Mac hosts

Edit [FineWineMacHost.h](FineWineMacHost.h), [FineWineMacHost.m](FineWineMacHost.m),
[FineWineMacKeys.h](FineWineMacKeys.h) and [FineWineMacIdentity.h](FineWineMacIdentity.h)
here, not in a build tree. `stage_mac_host` in [wine-series.sh](../../scripts/lib/wine-series.sh)
copies them into two native arm64 builds. The hosts share source, not a
library. None of these files is linked into the AMD64 Wine guest.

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

### Adapter boundaries

| Shared source | Native Wine / WSD | What stays in the adapter |
| --- | --- | --- |
| `FineWineMacHost` | 0287–0288 / 0005–0006 | Selecting the Metal layer, supplying localized labels, event targets and IPC. |
| `FineWineMacKeys.h` | 0289 / 0007 | Wine keyboard queues or WSD key records and focus loss. Only the Mac editing chords share a policy. |
| `FineWineMacHost` | 0290 / 0008 | Owning the window, selecting one eligible Space root, asynchronous transitions and restoring the Win32 frame. |
| `FineWineMacIdentity.h` | 0291 / 0009 | Wine's bundle lifetime or WSD's `APP_ICON` decoding. Never rewrite the signed display template. |
| `cocoa_maclook.m` | 0103/0111 / 0032 | `stage-progress.sh` extracts the same AppKit part renderer. Wine caches the result; WSD draws offscreen and sends bounded BGRA replies. This is distinct from 0110 live controls. |
| `cocoa_shaderoverlay.m` | 0098/0117/0173/0293 / 0012 | Wine uses its in-process wake callback. WSD reads `FineWineShaderIPC.h` counters and selects its own eligible root in `FineWineShaderOverlay.h`. |

The screen geometry helper from `0282` is staged in both trees. The selected
mode must be available **before** the guest asks for its display. Only `space`
reserves the camera housing. In `exclusive` and `borderless` the client and
its presentation planes cover the full panel. The desktop work area can still
exclude the menu bar and Dock. Never fix a missing band by scaling only the
Metal layer: that leaves monitor metrics and pointer coordinates inconsistent.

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
tests/winemac/run-fex-presentation.sh "$WSD_SRC"   # ARC: first frame, edges, scale and top row
tests/winemac/run-command-keys.sh "$WINE_SRC" "$WSD_SRC"
# Optional: creates a real Space briefly and verifies restoration.
FINEWINE_TEST_SPACE=1 tests/winemac/run-fex-presentation.sh "$WSD_SRC"
```

`scripts/fex-x64/stage-overlay.sh` extracts the same Cocoa translation unit
from the runtime patch series for WSD. After staging all headers and host
patches, check the presenter without touching another application's window:

```sh
tests/winemac/fex-controls.sh "$WSD_SRC"           # Wine receiver + AppKit offscreen control parts
tests/winemac/run-fex-effects.sh "$WSD_SRC"        # session isolation, live MetalFX + HUD pixel capture
tests/winemac/run-fex-shader-overlay.sh "$WSD_SRC" --window
tests/winemac/run-fex-pacing.sh "$WSD_SRC" 23      # producer work (ms) after each release
tests/winemac/run-fex-pacing.sh "$WSD_SRC" 0       # fast-producer control
```

The menu test checks resources and packaging order, not live actions. Check
that commands reach the intended window and that a HUD change applies to
existing and newly created layers. Neither pixel test runs a Windows application.
